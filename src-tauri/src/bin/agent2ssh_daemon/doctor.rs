use std::io::{self, ErrorKind};
use std::path::Path;
use std::sync::atomic::Ordering;

use axum::{Extension, Json};
use serde::Serialize;

use super::{require_admin, run_management, uptime_secs, AuthContext, CredentialError};
use agent2ssh::store::{config_dir, validate_hosts_config_file};

#[derive(Clone, Copy, Ord, PartialOrd, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Status {
    Ok,
    Warning,
    Error,
}

#[derive(Serialize)]
struct Check {
    id: &'static str,
    status: Status,
    detail: &'static str,
}

impl Check {
    fn new(id: &'static str, status: Status, detail: &'static str) -> Self {
        Self { id, status, detail }
    }
}

#[derive(Serialize)]
pub(super) struct Report {
    version: &'static str,
    uptime_secs: u64,
    overall_status: Status,
    checks: Vec<Check>,
}

pub(super) async fn report(
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Report>, CredentialError> {
    super::REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    run_management(|| Ok(Json(collect()))).await
}

fn collect() -> Report {
    let directory = config_dir().ok().filter(|path| path.is_dir());
    let config_directory = if directory.is_some() {
        Check::new("config_directory", Status::Ok, "available")
    } else {
        Check::new("config_directory", Status::Error, "unavailable")
    };
    let hosts_config = match directory {
        Some(path) => check_hosts(&path),
        None => Check::new("hosts_config", Status::Error, "not_checked"),
    };
    // These dependencies are compiled into the running daemon. Availability
    // here describes the local build, without opening SSH or running a command.
    let checks = vec![
        Check::new("daemon", Status::Ok, "serving"),
        config_directory,
        hosts_config,
        Check::new("embedded_ssh", Status::Ok, "built_in"),
        Check::new("embedded_keygen", Status::Ok, "built_in"),
    ];
    let overall_status = checks
        .iter()
        .map(|check| check.status)
        .max()
        .unwrap_or(Status::Ok);
    Report {
        version: env!("CARGO_PKG_VERSION"),
        uptime_secs: uptime_secs(),
        overall_status,
        checks,
    }
}

fn check_hosts(directory: &Path) -> Check {
    let path = directory.join("hosts.json");
    let result = match path.metadata() {
        Ok(metadata) if metadata.is_file() => match validate_hosts_config_file(&path) {
            Ok(()) => (Status::Ok, "loaded"),
            Err(error) if error.downcast_ref::<io::Error>().is_some() => {
                (Status::Error, "unreadable")
            }
            Err(_) => (Status::Error, "invalid"),
        },
        Err(error) if error.kind() == ErrorKind::NotFound => (Status::Warning, "defaults"),
        _ => (Status::Error, "unreadable"),
    };
    Check::new("hosts_config", result.0, result.1)
}
