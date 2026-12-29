//! Advanced file operations bound to a live terminal. Approval only creates a
//! short-lived grant. The client must still explicitly commit that grant from
//! the pane and selection the user confirmed.
use super::{
    append_operation_audit, err, host_tags, preflight_guarded_request, reject_if_gate_paused,
    source_from_transport, terminal_sftp, AppState, AuthContext, ErrorBody, PreflightResult,
};
use agent2ssh::{
    core::{check_sftp_chmod_target, sftp_file_read_on, sftp_file_stat_on, SftpChmodTarget},
    route_binding::ExpectedRoute,
    types::{SftpFileAction, SftpFileRequest},
};
use anyhow::{anyhow, ensure, Result};
use axum::{http::StatusCode, Json};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    path::Path,
    time::{Duration, Instant},
};
use uuid::Uuid;

type Failure = (StatusCode, Json<ErrorBody>);
const SELECTION_LIMIT: usize = 20;
const GRANT_TTL: Duration = Duration::from_secs(30);

#[derive(Deserialize)]
#[serde(tag = "operation", rename_all = "snake_case")]
pub(super) enum AdvancedRequest {
    Stat {
        paths: Vec<String>,
    },
    Search {
        path: String,
        pattern: String,
    },
    Readlink {
        path: String,
    },
    Resolve {
        path: String,
    },
    PrepareChmod {
        targets: Vec<SftpChmodTarget>,
        mode: u32,
    },
    CommitChmod {
        grant: Uuid,
    },
}

#[derive(Deserialize)]
pub(super) struct AdvancedBody {
    expected_route: Option<ExpectedRoute>,
    #[serde(flatten)]
    request: AdvancedRequest,
}

pub(super) struct ChmodGrant {
    id: Uuid,
    expires: Instant,
    mode: u32,
    authorized: Vec<(SftpChmodTarget, String, PreflightResult)>,
}

pub(super) async fn handle(
    state: AppState,
    auth: AuthContext,
    terminal: Uuid,
    body: AdvancedBody,
    remote: bool,
) -> Result<Json<Value>, Failure> {
    let AdvancedBody {
        expected_route,
        request,
    } = body;
    let attachment = terminal_sftp::attachment(&state, &auth, terminal).await?;
    attachment.check().map_err(gone)?;
    let host = attachment.profile.name.clone();
    let source = if remote {
        "native-remote".into()
    } else {
        source_from_transport()
    };
    if remote && expected_route.is_none() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "The remote workflow requires expected_route.",
        ));
    }
    if let Some(expected) = &expected_route {
        terminal_sftp::client_stream::check_route(&attachment, expected)?;
    }

    if let AdvancedRequest::PrepareChmod { targets, mode } = request {
        validate_chmod(&targets, mode).map_err(bad_request)?;
        let mut authorized = Vec::with_capacity(targets.len());
        for target in targets {
            let command = format!("sftp chmod {} {:o}", target.path, mode);
            let authz = preflight_guarded_request(
                &state,
                super::ExecutionClass::SftpWrite,
                &auth,
                &host,
                host_tags(&host),
                source.clone(),
                &command,
                None,
                false,
                None,
                None,
            )
            .await?;
            attachment.check().map_err(gone)?;
            authorized.push((target, command, authz));
        }
        let id = Uuid::new_v4();
        *attachment.chmod_grant.lock().unwrap() = Some(ChmodGrant {
            id,
            expires: Instant::now() + GRANT_TTL,
            mode,
            authorized,
        });
        return Ok(Json(json!({"grant": id})));
    }

    if let AdvancedRequest::CommitChmod { grant } = request {
        let authorized = {
            let mut slot = attachment.chmod_grant.lock().unwrap();
            if !slot
                .as_ref()
                .is_some_and(|value| value.id == grant && value.expires > Instant::now())
            {
                return Err(err(
                    StatusCode::CONFLICT,
                    "the chmod authorization is unavailable or expired",
                ));
            }
            slot.take()
                .expect("grant was validated while holding the lock")
        };
        let drain = state.drain_registry.register().await;
        let outcome = tokio::task::spawn_blocking(move || {
            for (_, command, outcome) in &authorized.authorized {
                reject_if_gate_paused(&outcome.source, &host, command)?;
            }
            attachment.check().map_err(gone)?;
            let outcome = attachment.with_advanced_sftp(|sftp| {
                if Instant::now() >= authorized.expires {
                    return Ok(Err(err(StatusCode::CONFLICT, "the chmod authorization expired")));
                }
                for (target, _, _) in &authorized.authorized {
                    if let Err(error) = check_sftp_chmod_target(sftp, target) {
                        return Ok(Err(err(StatusCode::CONFLICT, error)));
                    }
                }
                let mut results = Vec::with_capacity(authorized.authorized.len());
                for (target, command, authz) in &authorized.authorized {
                    let started = Instant::now();
                    if let Err(refusal) = reject_if_gate_paused(&authz.source, &host, command) {
                        if results.is_empty() { return Ok(Err(refusal)); }
                        break;
                    }
                    if let Err(refusal) = attachment.check() {
                        if results.is_empty() { return Ok(Err(gone(refusal))); }
                        break;
                    }
                    let verified = (|| -> Result<_> {
                        check_sftp_chmod_target(sftp, target)?;
                        let path = Path::new(&target.canonical_path);
                        sftp.set_mode(path, authorized.mode)?;
                        let (metadata, actual) = sftp_file_stat_on(sftp, path)?;
                        ensure!(
                            actual.as_ref().is_some_and(|actual| actual.mode == authorized.mode
                                && actual.canonical_path == target.canonical_path
                                && actual.file_type == target.file_type),
                            "the server did not verify the requested mode"
                        );
                        Ok(metadata)
                    })();
                    let failure = verified.as_ref().err().map(|error| format!("{error:#}"));
                    append_operation_audit(
                        &authz.source, &host, command, authz.risk, verified.is_ok().then_some(0),
                        started.elapsed().as_millis(), failure.as_deref(),
                    );
                    match verified {
                        Ok(metadata) => results.push(json!({"path":target.path,"metadata":metadata,"verified":true})),
                        Err(error) => {
                            results.push(json!({"path":target.path,"verified":false,"problem":error.to_string()}));
                            break;
                        }
                    }
                }
                Ok(Ok(Json(json!({"items":results}))))
            });
            outcome.map_err(gone)?
        }).await;
        drain.unregister().await;
        return outcome.map_err(internal)?;
    }

    let commands = read_commands(&request).map_err(bad_request)?;
    let mut outcomes = Vec::with_capacity(commands.len());
    for command in &commands {
        let authz = preflight_guarded_request(
            &state,
            super::ExecutionClass::SftpRead,
            &auth,
            &host,
            host_tags(&host),
            source.clone(),
            command,
            None,
            false,
            None,
            None,
        )
        .await?;
        outcomes.push(authz);
    }
    let outcome = tokio::task::spawn_blocking(move || {
        let started = Instant::now();
        let result = attachment.with_advanced_sftp(|sftp| {
            let action = match request {
                AdvancedRequest::Stat { paths } => {
                    let mut entries = Vec::with_capacity(paths.len());
                    for path in paths {
                        let (metadata, target) = sftp_file_stat_on(sftp, Path::new(&path))?;
                        entries.push(json!({"metadata":metadata,"target":target}));
                    }
                    return Ok(json!({"entries":entries}));
                }
                AdvancedRequest::Search { path, pattern } => {
                    (SftpFileAction::Search, path, Some(pattern))
                }
                AdvancedRequest::Readlink { path } => (SftpFileAction::Readlink, path, None),
                AdvancedRequest::Resolve { path } => (SftpFileAction::Resolve, path, None),
                _ => return Err(anyhow!("expected a read-only SFTP request")),
            };
            sftp_file_read_on(
                sftp,
                &SftpFileRequest {
                    host: host.clone(),
                    action: action.0,
                    path: action.1,
                    pattern: action.2,
                    limit: Some(200),
                    timeout_secs: Some(30),
                    mode: None,
                    target_path: None,
                },
                30,
            )
        });
        let failure = result.as_ref().err().map(|error| format!("{error:#}"));
        for (command, authz) in commands.iter().zip(outcomes) {
            append_operation_audit(
                &authz.source,
                &host,
                command,
                authz.risk,
                result.is_ok().then_some(0),
                started.elapsed().as_millis(),
                failure.as_deref(),
            );
        }
        result.map(Json).map_err(bad_request)
    })
    .await;
    outcome.map_err(internal)?
}

fn read_commands(request: &AdvancedRequest) -> Result<Vec<String>> {
    match request {
        AdvancedRequest::Stat { paths } => {
            ensure!(
                (1..=SELECTION_LIMIT).contains(&paths.len()),
                "select 1–20 SFTP entries"
            );
            paths
                .iter()
                .map(|path| {
                    validate_path(path)?;
                    Ok(format!("sftp stat {path}"))
                })
                .collect()
        }
        AdvancedRequest::Search { path, pattern } => {
            validate_path(path)?;
            ensure!(
                !pattern.trim().is_empty() && pattern.len() <= 255 && !pattern.contains('/'),
                "enter a filename glob from 1 to 255 bytes"
            );
            Ok(vec![format!("sftp search {path}")])
        }
        AdvancedRequest::Readlink { path } => {
            validate_path(path)?;
            Ok(vec![format!("sftp readlink {path}")])
        }
        AdvancedRequest::Resolve { path } => {
            validate_path(path)?;
            Ok(vec![format!("sftp resolve {path}")])
        }
        _ => Err(anyhow!("expected a read-only SFTP operation")),
    }
}

fn validate_chmod(targets: &[SftpChmodTarget], mode: u32) -> Result<()> {
    ensure!(
        (1..=SELECTION_LIMIT).contains(&targets.len()),
        "select 1–20 SFTP entries"
    );
    ensure!(mode <= 0o7777, "mode must be octal 0000–7777");
    let mut seen = HashSet::new();
    for target in targets {
        validate_path(&target.path)?;
        validate_path(&target.canonical_path)?;
        ensure!(
            target.canonical_path != "/",
            "the root directory cannot be a chmod target"
        );
        ensure!(
            seen.insert(&target.canonical_path),
            "duplicate chmod target"
        );
        ensure!(
            matches!(target.file_type.as_str(), "file" | "directory") && target.mode <= 0o7777,
            "invalid chmod metadata"
        );
    }
    Ok(())
}

fn validate_path(path: &str) -> Result<()> {
    ensure!(
        path.starts_with('/') && !path.contains('\0'),
        "expected an absolute remote path"
    );
    Ok(())
}

fn gone(error: anyhow::Error) -> Failure {
    err(StatusCode::GONE, error)
}
fn bad_request(error: anyhow::Error) -> Failure {
    err(StatusCode::BAD_REQUEST, error)
}
fn internal(error: tokio::task::JoinError) -> Failure {
    err(
        StatusCode::INTERNAL_SERVER_ERROR,
        anyhow::Error::new(error).context("advanced SFTP worker failed"),
    )
}
