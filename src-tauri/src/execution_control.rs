use std::future::Future;

use anyhow::Result;

use crate::{
    approval::{
        approval_mode_for_risk, approval_policy_applies_to_host, check_approval_required,
        load_approval_policies, ApprovalMode,
    },
    core::{apply_risk_override, classify_risk},
    remote::{check_daemon_scope, DaemonScope},
    risk_config::{classify_effective_risk, load_risk_rules},
    store::{append_audit_with_decision, load_config, note_human_approval, note_human_rewrite},
    types::{AuditDecision, ExecResult, RiskLevel},
};

pub mod managed;

#[derive(Debug, Clone)]
pub struct CommandAuthorizationInput<'a> {
    pub auth_scope: &'a Option<DaemonScope>,
    pub source: &'a str,
    pub host: &'a str,
    pub tags: &'a [String],
    pub risk_override: Option<RiskLevel>,
    pub command: &'a str,
    pub force: bool,
    pub reason: Option<String>,
    pub change_id: Option<String>,
    pub side_effect: Option<String>,
    /// True when the request comes from the desktop UI, where a human is the
    /// one clicking. The click IS the approval: approval policies and the
    /// high-risk prompt target agent surfaces (MCP / CLI / daemon) — asking
    /// the human to approve their own action is friction with no security
    /// value. Risk classification, blocked rules, rate limits and the audit
    /// trail all still apply.
    pub human_approved: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommandAuthorization {
    pub risk: RiskLevel,
    pub approved: bool,
    pub approved_by_human: bool,
    /// The command to run instead of the requested one, when an approver
    /// rewrote it. `None` means run the command as requested.
    pub command: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommandAuthorizationTarget {
    pub host: String,
    pub tags: Vec<String>,
    pub risk_override: Option<RiskLevel>,
}

#[derive(Debug, Clone)]
pub struct ApprovalPrompt {
    pub host: String,
    pub command: String,
    pub risk: RiskLevel,
    pub matched_policy: Option<String>,
    pub ttl_secs: u64,
    pub reason: Option<String>,
    pub change_id: Option<String>,
    pub side_effect: Option<String>,
    pub source: String,
    /// True when `risk` is a bash verdict about a command the target runs in
    /// another language, so the approver should not read it as the whole story.
    ///
    /// This is the surface where it matters most: an approval card is the one
    /// place a person decides on a command, and a PowerShell
    /// `Remove-Item -Recurse -Force` shown as "low" with no caveat invites the
    /// person to wave through exactly what the classifier missed.
    pub risk_unclassified: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ApprovalOutcome {
    Approved,
    /// Approved, but the approver substituted this command for the requested
    /// one. Only produced for requests raised as rewritable.
    ApprovedRewritten(String),
    Rejected,
    TimedOut,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CommandAuthorizationError {
    ScopeDenied(String),
    Blocked { risk: RiskLevel, message: String },
    ApprovalRejected,
    ApprovalTimedOut,
    Internal(String),
}

/// Sources that stand for a person at the keyboard: the CLI. Everything else
/// (MCP, daemon, native clients, custom `AGENT2SSH_SOURCE` labels) counts
/// as AI/automation. An agent can still drive the CLI from a shell, so a
/// human-only host is a guard rail against agent clients, not a boundary
/// against a determined local process.
pub const HUMAN_SOURCES: &[&str] = &["cli"];

/// Whether `source` may operate `host`. Hosts default to AI-allowed, and an
/// unknown host is left to the later stages to reject.
///
/// ## Why a local target is always allowed
///
/// `local` and `local:<id>` are never in `hosts.json`, so the lookup below
/// misses and the `is_none_or` default allows them. That is the intended
/// answer, not an oversight, and it is worth stating because the code reads like
/// a gap:
///
/// A human-only SSH host gates a capability the agent would otherwise have to be
/// *given* — credentials, reachability, a bastion. A local target gates
/// nothing. The agent process already runs on that machine and can start a shell
/// — `sh -c`, `Command::new`, `subprocess` — without this service, so refusing
/// `local:gitbash` to an MCP client would not stop the command; it would only
/// make the agent take a different route, while adding a setting that looks like
/// protection and is not. What the local path gives the user is capture,
/// timeouts, process-tree reclamation and an audit entry, and those are worth
/// having regardless of who asked.
///
/// The two remaining differences are real but are not this flag's business: a
/// *container* target (`local:docker:<id>`) runs in a domain the agent would
/// otherwise have to reach with its own runtime credentials, and a `local:*`
/// request forwarded to a *remote* daemon runs on that daemon's machine, not the
/// caller's. See K13 in `docs/KNOWN-ISSUES.md`.
pub fn host_allows_source(host: &str, source: &str) -> bool {
    let human = HUMAN_SOURCES
        .iter()
        .any(|allowed| allowed.eq_ignore_ascii_case(source.trim()));
    human
        || load_config()
            .ok()
            .and_then(|config| {
                config
                    .hosts
                    .into_iter()
                    .find(|profile| profile.name == host)
            })
            .is_none_or(|profile| profile.ai_allowed)
}

/// What the authorization layer will do with commands on one host, for the
/// host card's policy summary. Computed from the live configuration, not from
/// a copy of the rules.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct HostPolicySummary {
    pub host: String,
    /// `false` when AI/automation sources are refused on this host.
    pub ai_allowed: bool,
    /// Host-level risk downgrade/upgrade, if any.
    pub risk_override: Option<RiskLevel>,
    /// Approval requirement per risk level. High always needs approval unless
    /// the caller passes `force`, even when no policy asks for it.
    pub low: ApprovalMode,
    pub medium: ApprovalMode,
    pub high: ApprovalMode,
    /// Names of the approval policies that apply to this host.
    pub policies: Vec<String>,
    /// User-defined patterns that classify a command as blocked. The built-in
    /// blocked rules (destructive commands) apply on top of these.
    pub blocked_patterns: Vec<String>,
}

pub async fn host_policy_summary(host: &str) -> Result<HostPolicySummary> {
    let profile = load_config()?
        .hosts
        .into_iter()
        .find(|profile| profile.name == host)
        .ok_or_else(|| anyhow::anyhow!("host '{host}' not found"))?;
    let policies = load_approval_policies()?;
    let mode = |risk| approval_mode_for_risk(&policies, &profile.name, &profile.tags, risk);
    let high = match mode(RiskLevel::High) {
        ApprovalMode::Auto => ApprovalMode::Required,
        other => other,
    };
    Ok(HostPolicySummary {
        host: profile.name.clone(),
        ai_allowed: profile.ai_allowed,
        risk_override: profile.risk_override,
        low: mode(RiskLevel::Low),
        medium: mode(RiskLevel::Medium),
        high,
        policies: policies
            .iter()
            .filter(|policy| approval_policy_applies_to_host(policy, &profile.name, &profile.tags))
            .map(|policy| policy.name.clone())
            .collect(),
        blocked_patterns: load_risk_rules().await?.blocked.patterns,
    })
}

pub async fn effective_command_risk(command: &str) -> RiskLevel {
    classify_effective_risk(command, classify_risk(command)).await
}

/// Built-in danger is reviewable. An explicit operator prohibition still wins,
/// even if the same command is also blocked by the built-in classifier.
pub async fn can_review_blocked_command(command: &str, risk_override: Option<RiskLevel>) -> bool {
    risk_override != Some(RiskLevel::Blocked)
        && classify_risk(command) == RiskLevel::Blocked
        && crate::risk_config::classify_with_user_rules(command).await != Some(RiskLevel::Blocked)
}

pub fn command_authorization_target(host: &str) -> CommandAuthorizationTarget {
    load_config()
        .ok()
        .and_then(|config| {
            config
                .hosts
                .into_iter()
                .find(|profile| profile.name == host)
        })
        .map(|profile| CommandAuthorizationTarget {
            host: profile.name,
            tags: profile.tags,
            risk_override: profile.risk_override,
        })
        .unwrap_or_else(|| CommandAuthorizationTarget {
            host: host.to_string(),
            tags: Vec::new(),
            risk_override: None,
        })
}

pub fn expand_exec_authorization_targets(
    hosts: &[String],
    tags: &Option<Vec<String>>,
) -> Result<Vec<CommandAuthorizationTarget>> {
    let config = load_config()?;
    let mut expanded: Vec<CommandAuthorizationTarget> = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for host in hosts {
        if !seen.insert(host) {
            continue;
        }
        if let Some(profile) = config.hosts.iter().find(|profile| profile.name == *host) {
            expanded.push(CommandAuthorizationTarget {
                host: profile.name.clone(),
                tags: profile.tags.clone(),
                risk_override: profile.risk_override,
            });
        } else {
            expanded.push(CommandAuthorizationTarget {
                host: host.clone(),
                tags: Vec::new(),
                risk_override: None,
            });
        }
    }

    if let Some(tag_list) = tags {
        if !tag_list.is_empty() {
            for profile in &config.hosts {
                if profile.tags.iter().any(|tag| tag_list.contains(tag))
                    && !expanded.iter().any(|target| target.host == profile.name)
                {
                    expanded.push(CommandAuthorizationTarget {
                        host: profile.name.clone(),
                        tags: profile.tags.clone(),
                        risk_override: profile.risk_override,
                    });
                }
            }
        }
    }

    Ok(expanded)
}

pub fn expand_exec_targets(
    hosts: &[String],
    tags: &Option<Vec<String>>,
) -> Result<Vec<(String, Vec<String>)>> {
    expand_exec_authorization_targets(hosts, tags).map(|targets| {
        targets
            .into_iter()
            .map(|target| (target.host, target.tags))
            .collect()
    })
}

pub fn append_rejected_exec_audit(
    source: &str,
    host: &str,
    command: &str,
    risk: RiskLevel,
    reason: &str,
    change_id: Option<&str>,
) {
    // Callers of this form stopped the command on policy alone, with no
    // approver involved; the approver paths record their own verdict.
    let decision = if risk == RiskLevel::Blocked {
        AuditDecision::Blocked
    } else {
        AuditDecision::Rejected
    };
    append_decided_exec_audit(
        source,
        host,
        command,
        risk,
        reason,
        change_id,
        Some((decision, "rule")),
    );
}

/// Audit a command that did not run, recording who or what stopped it.
fn append_decided_exec_audit(
    source: &str,
    host: &str,
    command: &str,
    risk: RiskLevel,
    reason: &str,
    change_id: Option<&str>,
    decision: Option<(AuditDecision, &str)>,
) {
    let result = ExecResult {
        host: host.to_string(),
        command: command.to_string(),
        exit_code: None,
        stdout: String::new(),
        stderr: reason.to_string(),
        duration_ms: 0,
        risk_level: risk,
        truncated: false,
        dropped_bytes: 0,
        side_effect: None,
        risk_unclassified: false,
    };
    let _ = append_audit_with_decision(
        &result,
        risk,
        Some(reason),
        change_id,
        Some(source),
        decision,
    );
}

/// Authorize a command for call sites that have no local approval UI.
///
/// Builds the [`CommandAuthorizationInput`] and supplies an approval handler
/// that records the rejection to the audit log and fails with a composed
/// message.
///
/// `rejection_message` is the clean, operator-facing reason recorded in the
/// audit log and used as the base of the returned error. `rejection_hint` is
/// appended *only* to the returned `Err` (the interactive user hint), so the
/// audit trail stays free of instruction text. Callers pass the exact
/// user-visible wording for each surface (CLI / MCP / desktop).
// The parameter list mirrors `CommandAuthorizationInput` plus the two rejection
// strings, and it deliberately defaults `auth_scope` for the non-daemon
// callers, so passing the struct in would push that default onto all 12 of them.
#[allow(clippy::too_many_arguments)]
pub async fn authorize_command_without_approval_handler(
    source: &str,
    host: &str,
    tags: &[String],
    risk_override: Option<RiskLevel>,
    command: &str,
    force: bool,
    reason: Option<String>,
    change_id: Option<String>,
    side_effect: Option<String>,
    human_approved: bool,
    rejection_message: &str,
    rejection_hint: &str,
) -> Result<CommandAuthorization, CommandAuthorizationError> {
    let auth_scope = None;
    authorize_command_with_approval(
        CommandAuthorizationInput {
            auth_scope: &auth_scope,
            source,
            host,
            tags,
            risk_override,
            command,
            force,
            reason,
            change_id,
            side_effect,
            human_approved,
        },
        |prompt| async move {
            append_rejected_exec_audit(
                &prompt.source,
                &prompt.host,
                &prompt.command,
                prompt.risk,
                rejection_message,
                prompt.change_id.as_deref(),
            );
            Err(format!("{rejection_message}{rejection_hint}"))
        },
    )
    .await
}

/// Authorize one command across every host an exec request expands to.
///
/// CLI, MCP and desktop all run the same loop: expand the host/tag selection,
/// authorize each target on its own, and keep the names of the high-risk hosts
/// that came back approved so the caller can flip `force` for exactly those.
/// The loop is where the multi-host authorization rule lives, so it is worth
/// having one copy — three copies meant three places to notice if the rule
/// changed.
///
/// The per-surface parts stay per-surface. `rejection_message` and
/// `rejection_hint` are forwarded verbatim to
/// [`authorize_command_without_approval_handler`], and rendering the returned
/// [`CommandAuthorizationError`] is left to the caller, which is also what lets
/// MCP keep its own `McpError` mapping.
///
/// A failure to expand the selection is folded into
/// [`CommandAuthorizationError::Internal`] with its original message. Every
/// surface already renders `Internal` as the bare message, so what the user
/// sees is unchanged.
// The parameter list mirrors `authorize_command_without_approval_handler` and
// has the same three callers, so passing a struct would only add a hop.
#[allow(clippy::too_many_arguments)]
pub async fn authorize_targets_without_approval_handler(
    source: &str,
    hosts: &[String],
    tags: &Option<Vec<String>>,
    command: &str,
    force: bool,
    reason: Option<String>,
    change_id: Option<String>,
    human_approved: bool,
    rejection_message: &str,
    rejection_hint: &str,
) -> Result<Vec<String>, CommandAuthorizationError> {
    let targets = expand_exec_authorization_targets(hosts, tags)
        .map_err(|error| CommandAuthorizationError::Internal(error.to_string()))?;
    let mut approved_hosts = Vec::new();
    for target in targets {
        let result = authorize_command_without_approval_handler(
            source,
            &target.host,
            &target.tags,
            target.risk_override,
            command,
            force,
            reason.clone(),
            change_id.clone(),
            None,
            human_approved,
            rejection_message,
            rejection_hint,
        )
        .await?;
        if result.approved && result.risk == RiskLevel::High {
            approved_hosts.push(target.host);
        }
    }
    Ok(approved_hosts)
}

pub async fn authorize_command_with_approval<F, Fut>(
    input: CommandAuthorizationInput<'_>,
    approval: F,
) -> Result<CommandAuthorization, CommandAuthorizationError>
where
    F: FnOnce(ApprovalPrompt) -> Fut,
    Fut: Future<Output = Result<ApprovalOutcome, String>>,
{
    authorize_with_approval(input, approval, AuthorizationTarget::Exec).await
}

/// Only a live daemon can wait for a decision. In-process callers and
/// non-command operations retain the unconditional block.
pub async fn authorize_daemon_command<F, Fut>(
    input: CommandAuthorizationInput<'_>,
    approval: F,
) -> Result<CommandAuthorization, CommandAuthorizationError>
where
    F: FnOnce(ApprovalPrompt) -> Fut,
    Fut: Future<Output = Result<ApprovalOutcome, String>>,
{
    authorize_with_approval(input, approval, AuthorizationTarget::DaemonCommand).await
}

/// A PTY frame can contain several commands and may be withheld as a unit.
/// Keep each decision with that frame, outside the legacy exec audit queue.
pub async fn authorize_terminal_command<F, Fut>(
    input: CommandAuthorizationInput<'_>,
    approval: F,
) -> Result<CommandAuthorization, CommandAuthorizationError>
where
    F: FnOnce(ApprovalPrompt) -> Fut,
    Fut: Future<Output = Result<ApprovalOutcome, String>>,
{
    authorize_with_approval(input, approval, AuthorizationTarget::Terminal).await
}

/// The daemon only calls this for an already resolved local PTY. Check its
/// namespace without consulting a registry that may have changed since open.
/// The classifier must describe the shell actually interpreting these bytes.
pub async fn authorize_local_terminal_command<F, Fut>(
    mut input: CommandAuthorizationInput<'_>,
    risk_unclassified: bool,
    approval: F,
) -> Result<CommandAuthorization, CommandAuthorizationError>
where
    F: FnOnce(ApprovalPrompt) -> Fut,
    Fut: Future<Output = Result<ApprovalOutcome, String>>,
{
    let named = cfg!(any(target_os = "macos", windows))
        && input
            .host
            .strip_prefix(crate::types::LOCAL_ENV_PREFIX)
            .is_some_and(|id| {
                #[cfg(windows)]
                if let Some(name) = id.strip_prefix("wsl:") {
                    // The distribution was verified at open. A catalog change
                    // must not rebind an already-running PTY.
                    return crate::local_exec::wsl_inventory::valid_name(name);
                }
                !id.is_empty()
                    && !id.contains(':')
                    && (crate::local_exec::LocalEnvironment::SELECTABLE_IDS.contains(&id)
                        || !crate::local_environments::is_reserved_id(id))
            });
    if input.host != crate::types::LOCAL_TARGET_ID && !named {
        return Err(CommandAuthorizationError::ScopeDenied(
            "Invalid local terminal target".into(),
        ));
    }
    input.tags = &[];
    input.risk_override = None;
    authorize_with_approval(
        input,
        approval,
        AuthorizationTarget::LocalTerminal { risk_unclassified },
    )
    .await
}

#[derive(PartialEq)]
enum AuthorizationTarget {
    Exec,
    DaemonCommand,
    Terminal,
    LocalTerminal { risk_unclassified: bool },
}

async fn authorize_with_approval<F, Fut>(
    input: CommandAuthorizationInput<'_>,
    approval: F,
    target: AuthorizationTarget,
) -> Result<CommandAuthorization, CommandAuthorizationError>
where
    F: FnOnce(ApprovalPrompt) -> Fut,
    Fut: Future<Output = Result<ApprovalOutcome, String>>,
{
    check_daemon_scope(input.auth_scope, input.host, input.tags, input.command)
        .map_err(CommandAuthorizationError::ScopeDenied)?;

    let risk = apply_risk_override(
        effective_command_risk(input.command).await,
        input.risk_override,
    );
    let remember_for_exec_audit = matches!(
        target,
        AuthorizationTarget::Exec | AuthorizationTarget::DaemonCommand
    );
    let interactive = matches!(
        target,
        AuthorizationTarget::Terminal | AuthorizationTarget::LocalTerminal { .. }
    );
    if !matches!(target, AuthorizationTarget::LocalTerminal { .. })
        && !host_allows_source(input.host, input.source)
    {
        let message = "host is restricted to human operators";
        append_decided_exec_audit(
            input.source,
            input.host,
            input.command,
            risk,
            message,
            input.change_id.as_deref(),
            Some((AuditDecision::Blocked, "rule")),
        );
        return Err(CommandAuthorizationError::Blocked {
            risk: RiskLevel::Blocked,
            message: format!("{message}: '{}'", input.host),
        });
    }
    if risk == RiskLevel::Blocked
        && (target == AuthorizationTarget::Exec
            || !can_review_blocked_command(input.command, input.risk_override).await)
    {
        let message = "command blocked by risk policy";
        append_decided_exec_audit(
            input.source,
            input.host,
            input.command,
            risk,
            message,
            input.change_id.as_deref(),
            Some((AuditDecision::Blocked, "rule")),
        );
        return Err(CommandAuthorizationError::Blocked {
            risk,
            message: format!("{message}: '{}'", input.command),
        });
    }

    let approval_policy = check_approval_required(input.host, input.tags, input.command, risk)
        .map_err(|e| CommandAuthorizationError::Internal(e.to_string()))?;
    // A caller's force flag is not a human decision. Retain the operator's
    // explicit Full setting for ordinary agent High commands. Interactive
    // terminals and reviewable Blocked commands always ask at these levels.
    let mode = crate::approval::load_approval_posture();
    let needs_approval = risk == RiskLevel::Blocked
        || (interactive && risk == RiskLevel::High)
        || (!input.human_approved
            && mode.requires_card(
                risk,
                approval_policy.is_some(),
                target == AuthorizationTarget::Exec && input.force,
            ));
    if !needs_approval {
        return Ok(CommandAuthorization {
            risk,
            // A mode-skip (auto/full) still counts as an approval downstream —
            // multi-host exec flips `force` for high-risk hosts exactly as if
            // a card had been waved through.
            approved: input.human_approved || mode != crate::approval::ApprovalPosture::Ask,
            approved_by_human: input.human_approved,
            command: None,
        });
    }

    let ttl_secs = approval_policy
        .as_ref()
        .and_then(|policy| policy.ttl_secs)
        .unwrap_or(300);
    let change_id = input.change_id.clone();
    let prompt = ApprovalPrompt {
        host: input.host.to_string(),
        command: input.command.to_string(),
        risk,
        matched_policy: approval_policy.as_ref().map(|policy| policy.name.clone()),
        ttl_secs,
        reason: input.reason,
        change_id: change_id.clone(),
        side_effect: input.side_effect.clone(),
        source: input.source.to_string(),
        risk_unclassified: match target {
            AuthorizationTarget::LocalTerminal { risk_unclassified } => risk_unclassified,
            _ => !crate::local_exec::host_risk_is_classifiable(input.host),
        },
    };
    match approval(prompt)
        .await
        .map_err(CommandAuthorizationError::Internal)?
    {
        ApprovalOutcome::Approved => {
            if target == AuthorizationTarget::DaemonCommand && risk == RiskLevel::Blocked {
                crate::store::grant_blocked_command(input.host, input.command);
            }
            if remember_for_exec_audit {
                note_human_approval(input.host, input.command);
            }
            Ok(CommandAuthorization {
                risk,
                approved: true,
                approved_by_human: true,
                command: None,
            })
        }
        ApprovalOutcome::ApprovedRewritten(rewritten) => {
            // The approver already re-assessed this text, but it is about to be
            // executed, so check once more rather than trust the handler.
            let rewritten_risk = apply_risk_override(
                effective_command_risk(&rewritten).await,
                input.risk_override,
            );
            if rewritten_risk == RiskLevel::Blocked || rewritten_risk.max_severity(risk) != risk {
                let message = "rewritten command is blocked or riskier than the request";
                append_decided_exec_audit(
                    input.source,
                    input.host,
                    &rewritten,
                    rewritten_risk,
                    message,
                    change_id.as_deref(),
                    Some((AuditDecision::Blocked, "rule")),
                );
                return Err(CommandAuthorizationError::Blocked {
                    risk: rewritten_risk,
                    message: format!("{message}: '{rewritten}'"),
                });
            }
            if let Err(message) =
                check_daemon_scope(input.auth_scope, input.host, input.tags, &rewritten)
            {
                append_decided_exec_audit(
                    input.source,
                    input.host,
                    &rewritten,
                    rewritten_risk,
                    &message,
                    change_id.as_deref(),
                    Some((AuditDecision::Rejected, "rule")),
                );
                return Err(CommandAuthorizationError::ScopeDenied(message));
            }
            if remember_for_exec_audit {
                note_human_rewrite(input.host, &rewritten, input.command);
            }
            Ok(CommandAuthorization {
                risk,
                approved: true,
                approved_by_human: true,
                command: Some(rewritten),
            })
        }
        ApprovalOutcome::Rejected => {
            append_decided_exec_audit(
                input.source,
                input.host,
                input.command,
                risk,
                "command rejected by approver",
                change_id.as_deref(),
                Some((AuditDecision::Rejected, "human")),
            );
            Err(CommandAuthorizationError::ApprovalRejected)
        }
        ApprovalOutcome::TimedOut => {
            append_decided_exec_audit(
                input.source,
                input.host,
                input.command,
                risk,
                "approval request timed out",
                change_id.as_deref(),
                Some((AuditDecision::TimedOut, "timeout")),
            );
            Err(CommandAuthorizationError::ApprovalTimedOut)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn host_json(value: serde_json::Value) -> crate::types::HostProfile {
        serde_json::from_value(value).expect("host profile")
    }

    fn input_for<'a>(
        scope: &'a Option<DaemonScope>,
        source: &'a str,
        host: &'a str,
    ) -> CommandAuthorizationInput<'a> {
        CommandAuthorizationInput {
            auth_scope: scope,
            source,
            host,
            tags: &[],
            risk_override: None,
            command: "uptime",
            force: false,
            reason: None,
            change_id: None,
            side_effect: None,
            human_approved: false,
        }
    }

    #[tokio::test]
    async fn human_only_host_refuses_non_cli_sources_and_audits_the_refusal() {
        let _dir = crate::store::TestConfigDir::new("humanonly");
        crate::store::save_config(&crate::types::AppConfig {
            secrets_generation: 0,
            hosts: vec![
                host_json(
                    serde_json::json!({"name": "vault", "host": "10.0.0.1", "ai_allowed": false}),
                ),
                host_json(serde_json::json!({"name": "web", "host": "10.0.0.2"})),
            ],
            ..Default::default()
        })
        .unwrap();
        let scope = None;

        for source in ["mcp", "daemon", "my-agent", "desktop", "native"] {
            let result =
                authorize_command_with_approval(input_for(&scope, source, "vault"), |_| async {
                    panic!("a refused host must not reach approval")
                })
                .await;
            assert!(
                matches!(result, Err(CommandAuthorizationError::Blocked { .. })),
                "{source} must be refused on a human-only host"
            );
        }
        for source in ["cli", "CLI"] {
            let result =
                authorize_command_with_approval(input_for(&scope, source, "vault"), |_| async {
                    panic!("uptime needs no approval")
                })
                .await;
            assert!(result.is_ok(), "{source} is a human source");
        }
        // The flag is per host: the default stays open to agents.
        let result = authorize_command_with_approval(input_for(&scope, "mcp", "web"), |_| async {
            panic!("uptime needs no approval")
        })
        .await;
        assert!(result.is_ok());

        let refused = crate::store::list_audit_raw(&crate::types::AuditFilter {
            decision: Some(AuditDecision::Blocked),
            limit: 10,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(refused.len(), 5);
        assert!(refused.iter().all(|entry| entry.host == "vault"));
    }
    /// A local target is not a host the flag can gate, and that is deliberate:
    /// the agent runs on the same machine and can start a shell without this
    /// service, so refusing it here would move the command rather than stop it.
    ///
    /// Pinned because the code reads like an omission — `local:gitbash` misses
    /// the `hosts.json` lookup and is allowed by the `is_none_or` default — and
    /// the next reader should not "fix" it into a gate that protects nothing.
    #[tokio::test]
    async fn a_local_target_is_not_gated_by_the_human_only_flag() {
        let _dir = crate::store::TestConfigDir::new("localhumanonly");
        crate::store::save_config(&crate::types::AppConfig {
            secrets_generation: 0,
            hosts: vec![host_json(
                serde_json::json!({"name": "vault", "host": "10.0.0.1", "ai_allowed": false}),
            )],
            ..Default::default()
        })
        .unwrap();
        let scope = None;

        for host in ["local", "local:gitbash", "local:cmd", "local:docker:abc123"] {
            for source in ["mcp", "daemon", "native"] {
                let result =
                    authorize_command_with_approval(input_for(&scope, source, host), |_| async {
                        panic!("uptime needs no approval")
                    })
                    .await;
                assert!(
                    result.is_ok(),
                    "{source} must not be blocked on {host}: a human-only SSH host does not make the local machine off-limits"
                );
            }
        }
    }

    #[tokio::test]
    async fn rewritten_approval_returns_the_new_command_and_audits_both() {
        let _dir = crate::store::TestConfigDir::new("rewriteaudit");
        crate::approval::save_approval_policies(&[crate::approval::ApprovalPolicy {
            name: "all".into(),
            hosts: vec![],
            tags: vec![],
            min_risk: Some(RiskLevel::Medium),
            command_pattern: None,
            requires_approval: true,
            ttl_secs: None,
        }])
        .unwrap();
        let scope = None;
        let mut input = input_for(&scope, "mcp", "web");
        input.command = "rm -rf /tmp/build";

        let authorization = authorize_command_with_approval(input, |_| async {
            Ok(ApprovalOutcome::ApprovedRewritten("ls /tmp/build".into()))
        })
        .await
        .unwrap();
        assert!(authorization.approved);
        assert_eq!(authorization.command.as_deref(), Some("ls /tmp/build"));

        // The caller runs the new command; its audit entry carries the verdict
        // and remembers what was originally asked for.
        let ran = ExecResult {
            host: "web".into(),
            command: "ls /tmp/build".into(),
            exit_code: Some(0),
            stdout: String::new(),
            stderr: String::new(),
            duration_ms: 1,
            risk_level: RiskLevel::Low,
            truncated: false,
            dropped_bytes: 0,
            side_effect: None,
            risk_unclassified: false,
        };
        append_audit_with_decision(&ran, RiskLevel::Low, None, None, Some("mcp"), None).unwrap();
        let entries = crate::store::list_audit_raw(&crate::types::AuditFilter {
            limit: 5,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(entries[0].command, "ls /tmp/build");
        // `ApprovedRewritten`, not `Approved`: a person replaced the command
        // rather than approving the one that was asked for, and the entry has to
        // say which — the rewrite check compares risk *levels*, so an edit can
        // change what the command does while ranking the same.
        assert_eq!(entries[0].decision, Some(AuditDecision::ApprovedRewritten));
        assert_eq!(
            entries[0].original_command.as_deref(),
            Some("rm -rf /tmp/build")
        );

        // An approval that kept the command is still plain `Approved`: the two
        // decisions have to stay distinguishable, or the new one says nothing.
        let unchanged = ExecResult {
            host: "web".into(),
            command: "uptime".into(),
            exit_code: Some(0),
            risk_level: RiskLevel::Low,
            ..ran.clone()
        };
        crate::store::note_human_approval("web", "uptime");
        append_audit_with_decision(&unchanged, RiskLevel::Low, None, None, Some("mcp"), None)
            .unwrap();
        let entries = crate::store::list_audit_raw(&crate::types::AuditFilter {
            limit: 5,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(entries[0].command, "uptime");
        assert_eq!(entries[0].decision, Some(AuditDecision::Approved));
        assert_eq!(entries[0].original_command, None);

        // A rewrite that is riskier than the request is refused here too, even
        // if a handler let it through.
        assert_eq!(classify_risk("systemctl restart nginx"), RiskLevel::Medium);
        let mut input = input_for(&scope, "mcp", "web");
        input.command = "systemctl restart nginx";
        let refused = authorize_command_with_approval(input, |_| async {
            Ok(ApprovalOutcome::ApprovedRewritten(
                "rm -rf /tmp/build".into(),
            ))
        })
        .await;
        assert!(matches!(
            refused,
            Err(CommandAuthorizationError::Blocked { .. })
        ));
    }

    #[tokio::test]
    async fn a_rewritten_task_command_still_obeys_the_bearers_scope() {
        let _dir = crate::store::TestConfigDir::new("rewrite-scope");
        crate::approval::save_approval_policies(&[crate::approval::ApprovalPolicy {
            name: "all".into(),
            hosts: vec![],
            tags: vec![],
            min_risk: Some(RiskLevel::Low),
            command_pattern: None,
            requires_approval: true,
            ttl_secs: None,
        }])
        .unwrap();
        let scope = Some(DaemonScope {
            allowed_hosts: vec![],
            allowed_tags: vec![],
            allowed_commands: vec!["uptime".into()],
            denied_commands: vec![],
        });
        let refused = authorize_command_with_approval(input_for(&scope, "mcp", "web"), |_| async {
            Ok(ApprovalOutcome::ApprovedRewritten("whoami".into()))
        })
        .await;
        assert!(
            matches!(refused, Err(CommandAuthorizationError::ScopeDenied(_))),
            "{refused:?}"
        );
    }

    #[tokio::test]
    async fn host_policy_summary_reflects_live_policies() {
        let _dir = crate::store::TestConfigDir::new("policysummary");
        crate::store::save_config(&crate::types::AppConfig {
            secrets_generation: 0,
            hosts: vec![host_json(
                serde_json::json!({"name": "db-1", "host": "10.0.0.3", "tags": ["prod"], "ai_allowed": false}),
            )],
            ..Default::default()
        })
        .unwrap();
        crate::approval::save_approval_policies(&[
            crate::approval::ApprovalPolicy {
                name: "prod-medium".into(),
                hosts: vec![],
                tags: vec!["prod".into()],
                min_risk: Some(RiskLevel::Medium),
                command_pattern: None,
                requires_approval: true,
                ttl_secs: None,
            },
            crate::approval::ApprovalPolicy {
                name: "staging-only".into(),
                hosts: vec![],
                tags: vec!["staging".into()],
                min_risk: None,
                command_pattern: None,
                requires_approval: true,
                ttl_secs: None,
            },
        ])
        .unwrap();

        let summary = host_policy_summary("db-1").await.unwrap();
        assert!(!summary.ai_allowed);
        assert_eq!(summary.low, ApprovalMode::Auto);
        assert_eq!(summary.medium, ApprovalMode::Required);
        assert_eq!(summary.high, ApprovalMode::Required);
        assert_eq!(summary.policies, vec!["prod-medium".to_string()]);
        assert!(host_policy_summary("missing").await.is_err());
    }

    #[tokio::test]
    async fn scope_denial_happens_before_approval() {
        let scope = Some(DaemonScope {
            allowed_hosts: vec!["prod".to_string()],
            ..DaemonScope::default()
        });
        let input = CommandAuthorizationInput {
            auth_scope: &scope,
            source: "test",
            host: "dev",
            tags: &[],
            risk_override: None,
            command: "uptime",
            force: false,
            reason: None,
            change_id: None,
            side_effect: None,
            human_approved: false,
        };
        let result = authorize_command_with_approval(input, |_| async {
            panic!("approval should not be requested when scope denies")
        })
        .await;
        assert!(matches!(
            result,
            Err(CommandAuthorizationError::ScopeDenied(_))
        ));
    }

    #[tokio::test]
    async fn risk_override_is_applied_before_approval() {
        // The posture is read from `approval_policies.toml`; without an isolated
        // directory this asserts about whatever mode the machine happens to be
        // in, and `full` turns the expected "not approved" into a failure.
        let _dir = crate::store::TestConfigDir::new("risk-override-approval");
        let auth_scope = None;
        let input = CommandAuthorizationInput {
            auth_scope: &auth_scope,
            source: "test",
            host: "prod",
            tags: &[],
            risk_override: Some(RiskLevel::Low),
            command: "sudo whoami",
            force: false,
            reason: None,
            change_id: None,
            side_effect: None,
            human_approved: false,
        };

        let result = authorize_command_with_approval(input, |_| async {
            panic!("approval should not be requested after trusted downgrade")
        })
        .await
        .unwrap();

        assert_eq!(result.risk, RiskLevel::Low);
        assert!(!result.approved);
    }

    #[tokio::test]
    async fn human_permission_is_bound_to_the_invocation_target_and_command() {
        let _dir = crate::store::TestConfigDir::new("permission-scope");
        use crate::store::{take_blocked_command, with_exec_audit_context, ExecAuditContext};
        let mut input = input_for(&None, "mcp", "fixture");
        input.command = "reboot";
        input.force = true;
        with_exec_audit_context(ExecAuditContext::new(None), async {
            let result = authorize_daemon_command(input.clone(), |prompt| async move {
                assert_eq!(prompt.risk, RiskLevel::Blocked);
                Ok(ApprovalOutcome::Approved)
            })
            .await
            .unwrap();
            assert!(result.approved_by_human);
            assert!(!take_blocked_command("another", "reboot"));
            assert!(!take_blocked_command("fixture", "shutdown"));
            with_exec_audit_context(ExecAuditContext::new(None), async {
                assert!(!take_blocked_command("fixture", "reboot"));
            })
            .await;
            assert!(take_blocked_command("fixture", "reboot"));
            assert!(!take_blocked_command("fixture", "reboot"));
        })
        .await;
        input.risk_override = Some(RiskLevel::Blocked);
        assert!(matches!(
            authorize_daemon_command(input, |_| async {
                panic!("explicit host block must not prompt")
            })
            .await,
            Err(CommandAuthorizationError::Blocked { .. })
        ));
    }

    #[tokio::test]
    async fn risk_override_cannot_unblock_blocked_command() {
        let auth_scope = None;
        let input = CommandAuthorizationInput {
            auth_scope: &auth_scope,
            source: "test",
            host: "prod",
            tags: &[],
            risk_override: Some(RiskLevel::Low),
            command: "rm -rf /",
            force: true,
            reason: None,
            change_id: None,
            side_effect: None,
            human_approved: false,
        };

        let result = authorize_command_with_approval(input, |_| async {
            panic!("approval should not be requested for blocked command")
        })
        .await;

        assert!(matches!(
            result,
            Err(CommandAuthorizationError::Blocked {
                risk: RiskLevel::Blocked,
                ..
            })
        ));
    }
}
