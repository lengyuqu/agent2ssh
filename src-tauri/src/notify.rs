use anyhow::Result;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct WebhookConfig {
    pub url: Option<String>,
    #[serde(default = "default_events")]
    pub events: Vec<String>,
    pub secret: Option<String>,
}

fn default_events() -> Vec<String> {
    vec!["approval_required".to_string()]
}

/// HTTP timeout used for every outbound webhook delivery (business and test).
pub const WEBHOOK_DELIVERY_TIMEOUT_SECS: u64 = 10;

/// Outcome of one outbound webhook attempt, as observed by the sender.
///
/// `Delivered` means the receiver answered 2xx. `HttpError` means it answered
/// another HTTP status (`http_status` carries it). `ConnectFailed` means no
/// response was received because the connection could not be established.
/// `Timeout` means the request exceeded the 10-second client timeout. `Unknown`
/// covers a transport failure after the request may already have been sent, so
/// the receiver may or may not have processed it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum WebhookDeliveryResult {
    Delivered,
    HttpError,
    ConnectFailed,
    Timeout,
    Unknown,
}

impl WebhookDeliveryResult {
    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::Delivered => "delivered",
            Self::HttpError => "http_error",
            Self::ConnectFailed => "connect_failed",
            Self::Timeout => "timeout",
            Self::Unknown => "unknown",
        }
    }
}

/// One recorded webhook delivery result. Contains only controlled fields: no
/// target URL, signing secret, command or receiver body.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WebhookDeliveryRecord {
    /// `"test"` for `POST /webhook/test` or `"business"` for a real event.
    pub kind: String,
    /// `"webhook_test"` for a test delivery; the event name otherwise.
    pub event: String,
    /// RFC 3339 UTC completion time (millisecond precision).
    pub at: String,
    pub result: WebhookDeliveryResult,
    pub http_status: Option<u16>,
    pub reason: Option<String>,
}

/// Response shape of `GET/PUT /webhook/config`: the saved config plus a stable
/// revision digest of its exact contents. The revision changes whenever the
/// URL, events or secret change and is never derived from file metadata.
#[derive(Debug, Clone, Serialize)]
pub struct WebhookConfigView {
    #[serde(flatten)]
    pub config: WebhookConfig,
    pub revision: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub secret_configured: Option<bool>,
}

/// In-memory latest-result view returned by `GET /webhook/status`.
#[derive(Debug, Clone, Serialize)]
pub struct WebhookStatus {
    pub revision: String,
    pub configured: bool,
    pub last_test: Option<WebhookDeliveryRecord>,
    pub last_business: Option<WebhookDeliveryRecord>,
}

/// Response of `POST /webhook/test`. HTTP 200 only means the test request
/// executed once; receiver success is `delivery.result == "delivered"`.
#[derive(Debug, Clone, Serialize)]
pub struct WebhookTestResponse {
    pub revision: String,
    pub delivery: WebhookDeliveryRecord,
}

#[cfg(feature = "daemon")]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WebhookTestError {
    ConfigChanged { current_revision: String },
    NotConfigured,
    InvalidTarget,
    Encoding(String),
}

/// Stable 128-bit revision digest of a webhook config's exact contents.
pub fn webhook_config_revision(config: &WebhookConfig) -> String {
    use sha2::{Digest, Sha256};

    fn feed(hasher: &mut Sha256, tag: u8, value: Option<&str>) {
        hasher.update([tag]);
        match value {
            Some(text) => {
                hasher.update([1]);
                hasher.update((text.len() as u64).to_le_bytes());
                hasher.update(text.as_bytes());
            }
            None => hasher.update([0]),
        }
    }

    let mut hasher = Sha256::new();
    hasher.update(b"agent2ssh-webhook-config-v1");
    feed(&mut hasher, b'u', config.url.as_deref());
    hasher.update(b"e");
    hasher.update((config.events.len() as u64).to_le_bytes());
    for event in &config.events {
        hasher.update((event.len() as u64).to_le_bytes());
        hasher.update(event.as_bytes());
    }
    feed(&mut hasher, b's', config.secret.as_deref());
    hex::encode(&hasher.finalize()[..16])
}

pub fn webhook_config_view(config: &WebhookConfig) -> WebhookConfigView {
    WebhookConfigView {
        revision: webhook_config_revision(config),
        config: config.clone(),
        secret_configured: None,
    }
}

#[cfg(feature = "daemon")]
fn effective_webhook_url(config: &WebhookConfig) -> Option<&str> {
    config.url.as_deref().filter(|url| !url.trim().is_empty())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WebhookEvent {
    pub event: String,
    pub host: String,
    pub command: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub approval_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub risk_level: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
    /// Present for shutdown-interrupted SSH requests; true means remote outcome is unknown.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_outcome_unknown: Option<bool>,
}

fn webhook_config_path() -> Result<PathBuf> {
    Ok(crate::store::config_dir()?.join("webhook.toml"))
}

static WEBHOOK_CACHE: crate::config_cache::ConfigCache<Option<WebhookConfig>> =
    crate::config_cache::ConfigCache::new();

/// Load webhook config from ~/.agent2ssh/webhook.toml.
/// Returns None if the file does not exist or cannot be parsed.
pub fn load_webhook_config() -> Option<WebhookConfig> {
    let path = webhook_config_path().ok()?;
    WEBHOOK_CACHE
        .load_with(&path, || {
            if !path.exists() {
                return Ok(None);
            }
            let raw = std::fs::read_to_string(&path)?;
            // Preserve prior behavior: a parse error degrades to None, not an error.
            Ok(toml::from_str(&raw).ok())
        })
        .unwrap_or(None)
}

/// Save webhook config to ~/.agent2ssh/webhook.toml.
pub fn save_webhook_config(config: &WebhookConfig) -> Result<()> {
    let path = webhook_config_path()?;
    crate::store::ensure_config_dir()?;
    let raw = toml::to_string_pretty(config)?;
    crate::store::write_private_text(&path, &raw)?;
    // Drop the cached value so this process reads the new config immediately,
    // independent of filesystem mtime granularity.
    WEBHOOK_CACHE.invalidate();
    #[cfg(feature = "daemon")]
    {
        // Results produced under an older revision are meaningless for the new
        // target/subscription; drop them eagerly. Other processes' writes are
        // filtered on read by the same revision comparison.
        let revision = webhook_config_revision(config);
        let mut state = webhook_status_lock();
        if state
            .last_test
            .as_ref()
            .is_some_and(|stored| stored.revision != revision)
        {
            state.last_test = None;
        }
        if state
            .last_business
            .as_ref()
            .is_some_and(|stored| stored.revision != revision)
        {
            state.last_business = None;
        }
    }
    Ok(())
}

#[cfg(feature = "daemon")]
#[derive(Debug, Clone)]
struct StoredWebhookDelivery {
    revision: String,
    record: WebhookDeliveryRecord,
}

#[cfg(feature = "daemon")]
#[derive(Default)]
struct WebhookStatusState {
    last_test: Option<StoredWebhookDelivery>,
    last_business: Option<StoredWebhookDelivery>,
}

#[cfg(feature = "daemon")]
fn webhook_status_state() -> &'static std::sync::Mutex<WebhookStatusState> {
    static STATE: std::sync::OnceLock<std::sync::Mutex<WebhookStatusState>> =
        std::sync::OnceLock::new();
    STATE.get_or_init(|| std::sync::Mutex::new(WebhookStatusState::default()))
}

#[cfg(feature = "daemon")]
fn webhook_status_lock() -> std::sync::MutexGuard<'static, WebhookStatusState> {
    webhook_status_state()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Read the latest test and business delivery results without making any
/// outbound request. Results live in this daemon process's memory only: after
/// a restart both slots are `None`. Records written under an older config
/// revision are hidden here, so a late result can never surface for the
/// current configuration.
#[cfg(feature = "daemon")]
pub fn webhook_status() -> WebhookStatus {
    let config = load_webhook_config().unwrap_or_default();
    let revision = webhook_config_revision(&config);
    let configured = effective_webhook_url(&config).is_some();
    let state = webhook_status_lock();
    let last_test = state
        .last_test
        .as_ref()
        .filter(|stored| stored.revision == revision)
        .map(|stored| stored.record.clone());
    let last_business = state
        .last_business
        .as_ref()
        .filter(|stored| stored.revision == revision)
        .map(|stored| stored.record.clone());
    WebhookStatus {
        revision,
        configured,
        last_test,
        last_business,
    }
}

#[cfg(feature = "daemon")]
#[derive(Debug, Clone)]
struct WebhookDeliveryOutcome {
    result: WebhookDeliveryResult,
    http_status: Option<u16>,
    reason: Option<String>,
}

#[cfg(feature = "daemon")]
const WEBHOOK_TEST_EVENT: &str = "webhook_test";
#[cfg(feature = "daemon")]
const WEBHOOK_TEST_COMMAND: &str =
    "Agent2SSH webhook delivery test (synthetic; no command was executed)";

#[cfg(feature = "daemon")]
async fn post_webhook_payload(
    url: &str,
    secret: Option<&str>,
    body: Vec<u8>,
    timeout: std::time::Duration,
) -> WebhookDeliveryOutcome {
    let signature = secret
        .filter(|value| !value.is_empty())
        .map(|value| compute_signature(&body, value));
    let client = match reqwest::Client::builder().timeout(timeout).build() {
        Ok(client) => client,
        Err(_) => {
            return WebhookDeliveryOutcome {
                result: WebhookDeliveryResult::Unknown,
                http_status: None,
                reason: Some("could not build the HTTP client; outcome unknown".into()),
            }
        }
    };
    let mut request = client.post(url).header("Content-Type", "application/json");
    if let Some(signature) = signature {
        request = request.header("X-Agent2SSH-Signature", format!("sha256={signature}"));
    }
    match request.body(body).send().await {
        Ok(response) => {
            let status = response.status();
            if status.is_success() {
                WebhookDeliveryOutcome {
                    result: WebhookDeliveryResult::Delivered,
                    http_status: Some(status.as_u16()),
                    reason: None,
                }
            } else {
                WebhookDeliveryOutcome {
                    result: WebhookDeliveryResult::HttpError,
                    http_status: Some(status.as_u16()),
                    reason: Some(format!("receiver returned HTTP {}", status.as_u16())),
                }
            }
        }
        Err(error) => {
            if error.is_timeout() {
                WebhookDeliveryOutcome {
                    result: WebhookDeliveryResult::Timeout,
                    http_status: None,
                    reason: Some(format!(
                        "request timed out after {} ms",
                        timeout.as_millis()
                    )),
                }
            } else if error.is_connect() {
                WebhookDeliveryOutcome {
                    result: WebhookDeliveryResult::ConnectFailed,
                    http_status: None,
                    reason: Some("connection failed before a response was received".into()),
                }
            } else {
                WebhookDeliveryOutcome {
                    result: WebhookDeliveryResult::Unknown,
                    http_status: None,
                    reason: Some(
                        "request failed after it may have been sent; delivery outcome unknown"
                            .into(),
                    ),
                }
            }
        }
    }
}

#[cfg(feature = "daemon")]
fn log_webhook_delivery_outcome(kind: &str, event: &str, outcome: &WebhookDeliveryOutcome) {
    if outcome.result == WebhookDeliveryResult::Delivered {
        return;
    }
    let status = outcome
        .http_status
        .map(|code| code.to_string())
        .unwrap_or_else(|| "-".to_string());
    let reason = outcome.reason.as_deref().unwrap_or("-");
    // Deliberately no URL, secret, command or receiver body.
    eprintln!(
        "[webhook] {kind} {event} delivery failed: result={} http_status={status} reason={reason}",
        outcome.result.as_str()
    );
}

#[cfg(feature = "daemon")]
fn build_webhook_body(url: &str, event: &WebhookEvent, test: bool) -> serde_json::Result<Vec<u8>> {
    let payload = if url.contains("hooks.slack.com") {
        format_slack_message(event)
    } else {
        let mut value = serde_json::to_value(event)?;
        if test {
            if let Some(object) = value.as_object_mut() {
                object.insert("test".to_string(), serde_json::Value::Bool(true));
            }
        }
        value
    };
    serde_json::to_vec(&payload)
}

#[cfg(feature = "daemon")]
fn webhook_test_event() -> WebhookEvent {
    WebhookEvent {
        event: WEBHOOK_TEST_EVENT.to_string(),
        host: "agent2ssh".to_string(),
        command: WEBHOOK_TEST_COMMAND.to_string(),
        approval_id: None,
        risk_level: None,
        exit_code: None,
        remote_outcome_unknown: None,
    }
}

#[cfg(feature = "daemon")]
fn record_webhook_delivery(
    kind: &str,
    event: &str,
    revision: &str,
    outcome: &WebhookDeliveryOutcome,
) -> WebhookDeliveryRecord {
    let record = WebhookDeliveryRecord {
        kind: kind.to_string(),
        event: event.to_string(),
        at: chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
        result: outcome.result.clone(),
        http_status: outcome.http_status,
        reason: outcome.reason.clone(),
    };
    let mut state = webhook_status_lock();
    let current = load_webhook_config().unwrap_or_default();
    if webhook_config_revision(&current) == revision {
        let stored = StoredWebhookDelivery {
            revision: revision.to_string(),
            record: record.clone(),
        };
        if kind == "test" {
            state.last_test = Some(stored);
        } else {
            state.last_business = Some(stored);
        }
    }
    record
}

/// Execute one explicitly confirmed test delivery against the saved webhook
/// target. The config is read once; `expected_revision` must match that exact
/// snapshot or nothing is sent. The test event is synthetic (`webhook_test`,
/// plus `"test": true` in generic JSON) and never represents a real approval,
/// command or audit record.
#[cfg(feature = "daemon")]
pub async fn send_webhook_test(
    expected_revision: &str,
) -> Result<WebhookTestResponse, WebhookTestError> {
    let config = load_webhook_config().unwrap_or_default();
    let revision = webhook_config_revision(&config);
    if revision != expected_revision {
        return Err(WebhookTestError::ConfigChanged {
            current_revision: revision,
        });
    }
    let url = effective_webhook_url(&config)
        .ok_or(WebhookTestError::NotConfigured)?
        .to_string();
    let parsed = reqwest::Url::parse(&url).map_err(|_| WebhookTestError::InvalidTarget)?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(WebhookTestError::InvalidTarget);
    }
    let event = webhook_test_event();
    let body = build_webhook_body(&url, &event, true)
        .map_err(|error| WebhookTestError::Encoding(error.to_string()))?;
    let outcome = post_webhook_payload(
        &url,
        config.secret.as_deref(),
        body,
        std::time::Duration::from_secs(WEBHOOK_DELIVERY_TIMEOUT_SECS),
    )
    .await;
    log_webhook_delivery_outcome("test", &event.event, &outcome);
    let delivery = record_webhook_delivery("test", &event.event, &revision, &outcome);
    Ok(WebhookTestResponse { revision, delivery })
}

/// Send a notification about a pending approval request.
///
/// Fires a webhook with approval-specific payload. If the webhook URL is a
/// Slack URL, formats with Slack Block Kit including Approve/Reject action
/// buttons.
#[cfg(feature = "daemon")]
pub async fn notify_approval_pending(
    approval_id: &str,
    host: &str,
    command: &str,
    risk_level: &str,
    approval_url: Option<&str>,
) -> Result<()> {
    let config = match load_webhook_config() {
        Some(c) => c,
        None => return Ok(()),
    };

    let url = match effective_webhook_url(&config) {
        Some(u) => u.to_string(),
        None => return Ok(()),
    };

    // Check if event type is in the subscribed events list
    if !config.events.iter().any(|e| e == "approval_required") {
        return Ok(());
    }

    let revision = webhook_config_revision(&config);
    let redacted_command = crate::store::redact_sensitive_text(command);

    // Format payload: Slack Block Kit for Slack URLs, plain JSON otherwise
    let payload = if url.contains("hooks.slack.com") {
        format_slack_approval_notification(
            approval_id,
            host,
            &redacted_command,
            risk_level,
            approval_url,
        )
    } else {
        serde_json::json!({
            "event": "approval_required",
            "approval_id": approval_id,
            "host": host,
            "command": redacted_command,
            "risk_level": risk_level,
            "approval_url": approval_url,
        })
    };

    let body = serde_json::to_vec(&payload)?;
    let timeout = std::time::Duration::from_secs(WEBHOOK_DELIVERY_TIMEOUT_SECS);
    let outcome = post_webhook_payload(&url, config.secret.as_deref(), body, timeout).await;
    log_webhook_delivery_outcome("business", "approval_required", &outcome);
    let _ = record_webhook_delivery("business", "approval_required", &revision, &outcome);

    Ok(())
}

/// Format an approval notification for Slack Block Kit.
///
/// Builds a Slack Block Kit message with:
/// - Header: "Approval Required"
/// - Fields: host, command, risk level
/// - Action buttons: Approve (green), Reject (red) linking to approval_url
pub fn format_slack_approval_notification(
    approval_id: &str,
    host: &str,
    command: &str,
    risk_level: &str,
    approval_url: Option<&str>,
) -> serde_json::Value {
    let fields = vec![
        serde_json::json!({
            "type": "mrkdwn",
            "text": format!("*Host:*\n{}", host),
        }),
        serde_json::json!({
            "type": "mrkdwn",
            "text": format!("*Command:*\n```{}```", command),
        }),
        serde_json::json!({
            "type": "mrkdwn",
            "text": format!("*Risk Level:*\n{}", risk_level),
        }),
        serde_json::json!({
            "type": "mrkdwn",
            "text": format!("*Approval ID:*\n`{}`", approval_id),
        }),
    ];

    let mut blocks = vec![
        serde_json::json!({
            "type": "header",
            "text": {
                "type": "plain_text",
                "text": "Agent2SSH: Approval Required",
            }
        }),
        serde_json::json!({
            "type": "section",
            "fields": fields,
        }),
    ];

    // Add action buttons if approval_url is provided
    if let Some(url) = approval_url {
        blocks.push(serde_json::json!({
            "type": "actions",
            "elements": [
                {
                    "type": "button",
                    "text": { "type": "plain_text", "text": "Approve" },
                    "style": "primary",
                    "url": format!("{}/approve", url),
                },
                {
                    "type": "button",
                    "text": { "type": "plain_text", "text": "Reject" },
                    "style": "danger",
                    "url": format!("{}/reject", url),
                }
            ]
        }));
    }

    serde_json::json!({ "blocks": blocks })
}

/// Fire a webhook event if configured.
/// Non-blocking: errors are logged to stderr but don't fail the main flow.
#[cfg(feature = "daemon")]
pub async fn fire_webhook(event: WebhookEvent) -> Result<()> {
    let config = match load_webhook_config() {
        Some(c) => c,
        None => return Ok(()),
    };

    let url = match effective_webhook_url(&config) {
        Some(u) => u.to_string(),
        None => return Ok(()),
    };

    // Check if event type is in the subscribed events list
    if !config.events.iter().any(|e| e == &event.event) {
        return Ok(());
    }

    let revision = webhook_config_revision(&config);
    let mut event = event;
    event.command = crate::store::redact_sensitive_text(&event.command);
    let body = build_webhook_body(&url, &event, false)?;
    let timeout = std::time::Duration::from_secs(WEBHOOK_DELIVERY_TIMEOUT_SECS);
    let outcome = post_webhook_payload(&url, config.secret.as_deref(), body, timeout).await;
    log_webhook_delivery_outcome("business", &event.event, &outcome);
    let _ = record_webhook_delivery("business", &event.event, &revision, &outcome);
    Ok(())
}

/// Format event as Slack Block Kit message.
///
/// The production callers are [`fire_webhook`] and [`send_webhook_test`], both
/// `#[cfg(feature = "daemon")]`. In a `--no-default-features` build there is
/// therefore no caller at all, and the `#[allow(dead_code)]` below is
/// load-bearing rather than a leftover: dropping it brings back
/// `warning: function format_slack_message is never used`. The tests further down
/// are `cfg(test)` and do not count as callers for a plain build. `compute_signature`
/// carries the same attribute for the same reason.
#[allow(dead_code)]
fn format_slack_message(event: &WebhookEvent) -> serde_json::Value {
    let event_name = match (event.event.as_str(), event.remote_outcome_unknown) {
        ("webhook_test", _) => "Webhook Test",
        ("approval_required", _) => "Approval Required",
        ("exec_blocked", _) => "Command Blocked",
        ("exec_completed", Some(true)) => "SSH Outcome Unknown",
        ("exec_completed", Some(false)) => "SSH Command Not Sent",
        ("exec_completed", None) => "Command Completed",
        ("anomaly_detected", _) => "Anomaly Detected",
        ("diagnostic_error", _) => "Diagnostic Error",
        (other, _) => other,
    };

    let mut fields = vec![
        serde_json::json!({
            "type": "mrkdwn",
            "text": format!("*Host:*\n{}", event.host),
        }),
        serde_json::json!({
            "type": "mrkdwn",
            "text": format!("*Command:*\n```{}```", event.command),
        }),
    ];

    if let Some(ref risk) = event.risk_level {
        fields.push(serde_json::json!({
            "type": "mrkdwn",
            "text": format!("*Risk Level:*\n{}", risk),
        }));
    }

    if let Some(code) = event.exit_code {
        fields.push(serde_json::json!({
            "type": "mrkdwn",
            "text": format!("*Exit Code:*\n{}", code),
        }));
    }

    let mut blocks = vec![
        serde_json::json!({
            "type": "header",
            "text": {
                "type": "plain_text",
                "text": format!("Agent2SSH: {}", event_name),
            }
        }),
        serde_json::json!({
            "type": "section",
            "fields": fields,
        }),
    ];

    if event.event == "approval_required" {
        if let Some(ref approval_id) = event.approval_id {
            blocks.push(serde_json::json!({
                "type": "actions",
                "elements": [
                    {
                        "type": "button",
                        "text": { "type": "plain_text", "text": "Open Approvals" },
                        "style": "primary",
                        "url": format!(
                            "{}/console#approvals-{}",
                            crate::local_daemon_url(),
                            approval_id
                        ),
                    }
                ]
            }));
        }
    }

    serde_json::json!({ "blocks": blocks })
}

/// Compute HMAC-SHA256 signature and return hex-encoded lowercase string.
#[allow(dead_code)]
fn compute_signature(payload: &[u8], secret: &str) -> String {
    use hmac::{Hmac, KeyInit, Mac};
    use sha2::Sha256;

    type HmacSha256 = Hmac<Sha256>;

    let mut mac =
        HmacSha256::new_from_slice(secret.as_bytes()).expect("HMAC can take key of any size");
    mac.update(payload);
    let result = mac.finalize();
    hex::encode(result.into_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_default_events() {
        let defaults = default_events();
        assert_eq!(defaults, vec!["approval_required"]);
    }

    #[test]
    fn test_webhook_config_serialize_roundtrip() {
        let config = WebhookConfig {
            url: Some("https://example.com/hook".into()),
            events: vec!["approval_required".into(), "exec_completed".into()],
            secret: Some("mysecret".into()),
        };
        let toml_str = toml::to_string_pretty(&config).unwrap();
        let parsed: WebhookConfig = toml::from_str(&toml_str).unwrap();
        assert_eq!(parsed.url, config.url);
        assert_eq!(parsed.events, config.events);
        assert_eq!(parsed.secret, config.secret);
    }

    #[test]
    fn test_webhook_config_default() {
        let config = WebhookConfig::default();
        assert!(config.url.is_none());
        assert!(config.secret.is_none());
    }

    #[test]
    fn test_compute_signature() {
        let sig = compute_signature(b"hello", "secret");
        // HMAC-SHA256("hello", "secret") — just verify it's a 64-char hex string
        assert_eq!(sig.len(), 64);
        assert!(sig.chars().all(|c| c.is_ascii_hexdigit()));
    }

    #[test]
    fn test_format_slack_message_approval() {
        let event = WebhookEvent {
            event: "approval_required".into(),
            host: "myserver".into(),
            command: "sudo rm -rf /tmp".into(),
            approval_id: Some("abc-123".into()),
            risk_level: Some("high".into()),
            exit_code: None,
            remote_outcome_unknown: None,
        };
        let msg = format_slack_message(&event);
        let blocks = msg["blocks"].as_array().unwrap();
        // Should have header, section, and actions blocks
        assert_eq!(blocks.len(), 3);
        assert_eq!(blocks[0]["type"], "header");
        assert_eq!(blocks[2]["type"], "actions");
    }

    #[test]
    fn test_format_slack_message_completed() {
        let event = WebhookEvent {
            event: "exec_completed".into(),
            host: "myserver".into(),
            command: "ls -la".into(),
            approval_id: None,
            risk_level: Some("low".into()),
            exit_code: Some(0),
            remote_outcome_unknown: None,
        };
        let msg = format_slack_message(&event);
        let blocks = msg["blocks"].as_array().unwrap();
        // Should have header and section (no actions)
        assert_eq!(blocks.len(), 2);
    }

    #[test]
    fn test_webhook_event_skip_serializing_none() {
        let event = WebhookEvent {
            event: "exec_completed".into(),
            host: "h".into(),
            command: "c".into(),
            approval_id: None,
            risk_level: None,
            exit_code: None,
            remote_outcome_unknown: None,
        };
        let json = serde_json::to_string(&event).unwrap();
        assert!(!json.contains("approval_id"));
        assert!(!json.contains("risk_level"));
        assert!(!json.contains("exit_code"));
        assert!(!json.contains("remote_outcome_unknown"));
        let mut interrupted = event;
        interrupted.remote_outcome_unknown = Some(true);
        assert_eq!(
            serde_json::to_value(&interrupted).unwrap()["remote_outcome_unknown"],
            true
        );
        assert!(format_slack_message(&interrupted)
            .to_string()
            .contains("SSH Outcome Unknown"));
    }

    #[test]
    fn test_format_slack_approval_notification_with_url() {
        let msg = format_slack_approval_notification(
            "test-uuid-123",
            "prod-server",
            "sudo rm -rf /tmp",
            "high",
            Some("http://127.0.0.1:7722/approval/test-uuid-123/respond"),
        );

        let blocks = msg["blocks"].as_array().unwrap();
        // Should have: header, section, actions
        assert_eq!(blocks.len(), 3);
        assert_eq!(blocks[0]["type"], "header");
        assert_eq!(blocks[0]["text"]["text"], "Agent2SSH: Approval Required");
        assert_eq!(blocks[1]["type"], "section");
        assert_eq!(blocks[2]["type"], "actions");

        // Verify action buttons
        let elements = blocks[2]["elements"].as_array().unwrap();
        assert_eq!(elements.len(), 2);
        assert_eq!(elements[0]["text"]["text"], "Approve");
        assert_eq!(elements[0]["style"], "primary");
        assert!(elements[0]["url"].as_str().unwrap().contains("/approve"));
        assert_eq!(elements[1]["text"]["text"], "Reject");
        assert_eq!(elements[1]["style"], "danger");
        assert!(elements[1]["url"].as_str().unwrap().contains("/reject"));
    }

    #[test]
    fn test_format_slack_approval_notification_without_url() {
        let msg = format_slack_approval_notification(
            "test-uuid-456",
            "staging-server",
            "apt update",
            "medium",
            None,
        );

        let blocks = msg["blocks"].as_array().unwrap();
        // Should have: header, section (no actions since no URL)
        assert_eq!(blocks.len(), 2);
        assert_eq!(blocks[0]["type"], "header");
        assert_eq!(blocks[1]["type"], "section");
    }

    // ── Outbound protection tests ───────────────────────────────────────────

    /// Helper: set up a temporary config directory with a webhook.toml so that
    /// `fire_webhook` picks up the config. Returns the path to the temp dir
    /// (caller must keep it alive for the duration of the test).
    #[cfg(feature = "daemon")]
    fn setup_webhook_config(
        url: &str,
        events: &[&str],
        secret: Option<&str>,
    ) -> std::path::PathBuf {
        let dir =
            std::env::temp_dir().join(format!("agent2ssh-notify-test-{}", uuid::Uuid::new_v4()));
        let agent_dir = dir.join(".agent2ssh");
        std::fs::create_dir_all(&agent_dir).unwrap();

        let config = WebhookConfig {
            url: Some(url.to_string()),
            events: events.iter().map(|s| s.to_string()).collect(),
            secret: secret.map(|s| s.to_string()),
        };
        let raw = toml::to_string_pretty(&config).unwrap();
        std::fs::write(agent_dir.join("webhook.toml"), raw).unwrap();
        dir
    }

    #[cfg(feature = "daemon")]
    fn test_event() -> WebhookEvent {
        WebhookEvent {
            event: "approval_required".into(),
            host: "testhost".into(),
            command: "echo hello".into(),
            approval_id: Some("test-id".into()),
            risk_level: Some("high".into()),
            exit_code: None,
            remote_outcome_unknown: None,
        }
    }

    /// Webhook fire with timeout: mock a slow server and verify fire_webhook
    /// does not hang (the 10-second client timeout should kick in, but we
    /// use a 15-second test timeout to be safe).
    #[cfg(feature = "daemon")]
    #[tokio::test]
    async fn test_fire_webhook_timeout_does_not_hang() {
        // Start a local axum server that delays response for 30 seconds
        let app = axum::Router::new().route(
            "/slow",
            axum::routing::post(|| async {
                tokio::time::sleep(std::time::Duration::from_secs(30)).await;
                "ok"
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        // Point webhook config at the slow server
        let home_dir = setup_webhook_config(
            &format!("http://{}/slow", addr),
            &["approval_required"],
            None,
        );
        let original_home = std::env::var("HOME").ok();
        std::env::set_var("HOME", &home_dir);

        // fire_webhook has a 10-second client timeout; should complete well
        // under 15 seconds even with the slow server.
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(15),
            fire_webhook(test_event()),
        )
        .await;

        // Restore HOME
        match original_home {
            Some(h) => std::env::set_var("HOME", h),
            None => std::env::remove_var("HOME"),
        }
        let _ = std::fs::remove_dir_all(&home_dir);

        // The outer timeout should NOT have fired
        assert!(result.is_ok(), "fire_webhook hung beyond 15-second timeout");
        // And the inner result should be Ok (fire_webhook always returns Ok)
        assert!(result.unwrap().is_ok(), "fire_webhook returned Err");
    }

    /// Webhook fire failure doesn't propagate: verify fire_webhook returns Ok
    /// even when the target server is unreachable.
    #[cfg(feature = "daemon")]
    #[tokio::test]
    async fn test_fire_webhook_failure_does_not_propagate() {
        // Use a port that nothing is listening on
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let closed_port = listener.local_addr().unwrap().port();
        drop(listener); // close it immediately so the port is unreachable

        let home_dir = setup_webhook_config(
            &format!("http://127.0.0.1:{}/webhook", closed_port),
            &["approval_required"],
            None,
        );
        let original_home = std::env::var("HOME").ok();
        std::env::set_var("HOME", &home_dir);

        let result = fire_webhook(test_event()).await;

        match original_home {
            Some(h) => std::env::set_var("HOME", h),
            None => std::env::remove_var("HOME"),
        }
        let _ = std::fs::remove_dir_all(&home_dir);

        // fire_webhook should return Ok even on network failure
        assert!(
            result.is_ok(),
            "fire_webhook should return Ok on network error, got: {:?}",
            result.err()
        );
    }

    /// Config validation: empty URL is handled gracefully (returns Ok without
    /// attempting any HTTP request).
    #[cfg(feature = "daemon")]
    #[tokio::test]
    async fn test_fire_webhook_empty_url_returns_ok() {
        let home_dir = setup_webhook_config("", &["approval_required"], None);
        let original_home = std::env::var("HOME").ok();
        std::env::set_var("HOME", &home_dir);

        let result = fire_webhook(test_event()).await;

        match original_home {
            Some(h) => std::env::set_var("HOME", h),
            None => std::env::remove_var("HOME"),
        }
        let _ = std::fs::remove_dir_all(&home_dir);

        assert!(
            result.is_ok(),
            "fire_webhook should return Ok for empty URL, got: {:?}",
            result.err()
        );
    }

    /// Config validation: no webhook.toml at all returns Ok silently.
    #[cfg(feature = "daemon")]
    #[tokio::test]
    async fn test_fire_webhook_no_config_returns_ok() {
        let dir = std::env::temp_dir().join(format!(
            "agent2ssh-notify-noconfig-{}",
            uuid::Uuid::new_v4()
        ));
        // Create .agent2ssh dir but no webhook.toml
        std::fs::create_dir_all(dir.join(".agent2ssh")).unwrap();

        let original_home = std::env::var("HOME").ok();
        std::env::set_var("HOME", &dir);

        let result = fire_webhook(test_event()).await;

        match original_home {
            Some(h) => std::env::set_var("HOME", h),
            None => std::env::remove_var("HOME"),
        }
        let _ = std::fs::remove_dir_all(&dir);

        assert!(
            result.is_ok(),
            "fire_webhook should return Ok when no config exists, got: {:?}",
            result.err()
        );
    }

    /// Config validation: event type not in subscribed list means no HTTP call.
    #[cfg(feature = "daemon")]
    #[tokio::test]
    async fn test_fire_webhook_unsubscribed_event_skips() {
        // Subscribe only to "exec_completed", but send "approval_required"
        let home_dir = setup_webhook_config(
            "http://127.0.0.1:1/should-not-be-called",
            &["exec_completed"],
            None,
        );
        let original_home = std::env::var("HOME").ok();
        std::env::set_var("HOME", &home_dir);

        let result = fire_webhook(test_event()).await;

        match original_home {
            Some(h) => std::env::set_var("HOME", h),
            None => std::env::remove_var("HOME"),
        }
        let _ = std::fs::remove_dir_all(&home_dir);

        // Should return Ok without attempting HTTP (URL is unreachable, so
        // if it tried, it would still return Ok but take longer)
        assert!(result.is_ok());
    }

    #[test]
    fn test_webhook_config_revision_tracks_exact_contents() {
        let base = WebhookConfig {
            url: Some("http://127.0.0.1:9/hook".into()),
            events: vec!["approval_required".into(), "exec_completed".into()],
            secret: Some("top-secret-value".into()),
        };
        let revision = webhook_config_revision(&base);
        assert_eq!(revision.len(), 32, "128-bit hex revision");
        assert_eq!(revision, webhook_config_revision(&base.clone()));
        assert!(!revision.contains("top-secret"));

        let mut changed_url = base.clone();
        changed_url.url = Some("http://127.0.0.1:10/hook".into());
        assert_ne!(revision, webhook_config_revision(&changed_url));

        let mut changed_events = base.clone();
        changed_events.events = vec!["exec_completed".into(), "approval_required".into()];
        assert_ne!(revision, webhook_config_revision(&changed_events));

        let mut changed_secret = base.clone();
        changed_secret.secret = Some("other-secret".into());
        assert_ne!(revision, webhook_config_revision(&changed_secret));

        let mut cleared_secret = base.clone();
        cleared_secret.secret = None;
        assert_ne!(revision, webhook_config_revision(&cleared_secret));

        // Empty and absent URLs are distinct revisions, though both are unconfigured.
        let mut none_url = base.clone();
        none_url.url = None;
        let mut empty_url = base;
        empty_url.url = Some(String::new());
        assert_ne!(
            webhook_config_revision(&none_url),
            webhook_config_revision(&empty_url)
        );
    }

    #[cfg(feature = "daemon")]
    #[test]
    fn test_webhook_test_payload_is_explicitly_synthetic() {
        let event = webhook_test_event();
        let generic = build_webhook_body("http://127.0.0.1:9/hook", &event, true).unwrap();
        let value: serde_json::Value = serde_json::from_slice(&generic).unwrap();
        assert_eq!(value["event"], "webhook_test");
        assert_eq!(value["test"], true);
        assert_eq!(value["host"], "agent2ssh");
        assert!(value["command"]
            .as_str()
            .unwrap()
            .contains("synthetic; no command was executed"));
        assert!(value.get("approval_id").is_none());
        assert!(value.get("risk_level").is_none());
        assert!(value.get("exit_code").is_none());
        assert!(value.get("remote_outcome_unknown").is_none());

        let slack =
            build_webhook_body("https://hooks.slack.com/services/T/B/x", &event, true).unwrap();
        let slack: serde_json::Value = serde_json::from_slice(&slack).unwrap();
        assert_eq!(
            slack["blocks"][0]["text"]["text"],
            "Agent2SSH: Webhook Test"
        );
        assert!(slack.get("blocks").is_some());

        let mut business_event = event;
        business_event.event = "exec_completed".into();
        let business =
            build_webhook_body("http://127.0.0.1:9/hook", &business_event, false).unwrap();
        let business: serde_json::Value = serde_json::from_slice(&business).unwrap();
        assert_eq!(business["event"], "exec_completed");
        assert!(business.get("test").is_none());
    }
}
