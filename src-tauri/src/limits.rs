use crate::store::config_dir;
use anyhow::Result;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::time::{Duration, Instant};
use uuid::Uuid;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExecutionLimitConfig {
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default = "default_window_secs")]
    pub window_secs: u64,
    #[serde(default = "default_source_per_minute")]
    pub default_source_per_minute: usize,
    #[serde(default = "default_host_per_minute")]
    pub default_host_per_minute: usize,
    #[serde(default = "default_tag_per_minute")]
    pub default_tag_per_minute: usize,
    #[serde(default = "default_source_max_sessions")]
    pub default_source_max_sessions: usize,
    #[serde(default = "default_host_max_sessions")]
    pub default_host_max_sessions: usize,
    #[serde(default = "default_tag_max_sessions")]
    pub default_tag_max_sessions: usize,
    #[serde(default)]
    pub source: HashMap<String, ExecutionLimitRule>,
    #[serde(default)]
    pub host: HashMap<String, ExecutionLimitRule>,
    #[serde(default)]
    pub tag: HashMap<String, ExecutionLimitRule>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExecutionLimitRule {
    #[serde(default)]
    pub per_minute: Option<usize>,
    #[serde(default)]
    pub max_sessions: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExecutionLimitRejection {
    pub scope: String,
    pub limit: usize,
    pub current: usize,
}

#[derive(Debug, Clone)]
struct ExecutionEvent {
    at: Instant,
    source: String,
    host: String,
    tags: Vec<String>,
}

#[derive(Debug, Clone)]
struct SessionLimitRecord {
    source: String,
    host: String,
    display_source: String,
    display_host: String,
    tags: Vec<String>,
    kind: String,
    pending: bool,
    owner: Option<[u8; 32]>,
    opened_at: Instant,
    last_activity: Instant,
}

#[derive(Debug, Clone, Serialize)]
pub struct SessionUsage {
    pub id: Uuid,
    pub source: String,
    pub host: String,
    pub tags: Vec<String>,
    pub kind: String,
    pub pending: bool,
    pub age_secs: u64,
    pub idle_secs: u64,
}

#[derive(Debug, Clone)]
pub struct ExecutionLimiter {
    config: ExecutionLimitConfig,
    events: Vec<ExecutionEvent>,
    sessions: HashMap<Uuid, SessionLimitRecord>,
}

impl ExecutionLimiter {
    /// Replace the limits in force, keeping the observation window.
    ///
    /// The daemon calls this before every check, because the config file is
    /// meant to be edited while it runs — `policy.toml` has always behaved that
    /// way, and a person who tightens a limit expects it to take effect rather
    /// than to discover at the next restart that it never did. Only the
    /// *configuration* is replaced: the recorded events and open sessions are
    /// what the limits are measured against, and discarding them would hand
    /// every caller a fresh allowance on every edit.
    ///
    /// Returns whether anything actually changed, so the daemon can log the
    /// reload instead of doing it silently.
    pub fn apply_config(&mut self, config: ExecutionLimitConfig) -> bool {
        if self.config == config {
            return false;
        }
        self.config = config;
        true
    }
}

impl ExecutionLimiter {
    pub fn new(config: ExecutionLimitConfig) -> Self {
        Self {
            config,
            events: Vec::new(),
            sessions: HashMap::new(),
        }
    }

    pub fn check_execution_batch(
        &mut self,
        source: &str,
        targets: &[(String, Vec<String>)],
    ) -> std::result::Result<(), ExecutionLimitRejection> {
        if !self.config.enabled || targets.is_empty() {
            return Ok(());
        }
        self.prune_old_events();
        let mut proposed = self.events.clone();
        let now = Instant::now();
        for (host, tags) in targets {
            proposed.push(ExecutionEvent {
                at: now,
                source: normalize_key(source),
                host: normalize_key(host),
                tags: normalize_keys(tags),
            });
        }
        self.check_event_limits(source, targets, &proposed)?;
        self.events = proposed;
        Ok(())
    }

    pub fn check_session_open(
        &self,
        source: &str,
        host: &str,
        tags: &[String],
    ) -> std::result::Result<(), ExecutionLimitRejection> {
        if !self.config.enabled {
            return Ok(());
        }
        let source_key = normalize_key(source);
        let host_key = normalize_key(host);
        let tag_keys = normalize_keys(tags);

        let source_limit = self
            .source_rule(&source_key)
            .max_sessions
            .unwrap_or(self.config.default_source_max_sessions);
        let source_current = self
            .sessions
            .values()
            .filter(|s| s.source == source_key)
            .count();
        if source_limit > 0 && source_current >= source_limit {
            return Err(ExecutionLimitRejection {
                scope: format!("source:{source} sessions"),
                limit: source_limit,
                current: source_current,
            });
        }

        let host_limit = self
            .host_rule(&host_key)
            .max_sessions
            .unwrap_or(self.config.default_host_max_sessions);
        let host_current = self
            .sessions
            .values()
            .filter(|s| s.host == host_key)
            .count();
        if host_limit > 0 && host_current >= host_limit {
            return Err(ExecutionLimitRejection {
                scope: format!("host:{host} sessions"),
                limit: host_limit,
                current: host_current,
            });
        }

        for tag in &tag_keys {
            let tag_limit = self
                .tag_rule(tag)
                .max_sessions
                .unwrap_or(self.config.default_tag_max_sessions);
            let tag_current = self
                .sessions
                .values()
                .filter(|s| s.tags.iter().any(|t| t == tag))
                .count();
            if tag_limit > 0 && tag_current >= tag_limit {
                return Err(ExecutionLimitRejection {
                    scope: format!("tag:{tag} sessions"),
                    limit: tag_limit,
                    current: tag_current,
                });
            }
        }

        Ok(())
    }

    pub fn try_register_session(
        &mut self,
        id: Uuid,
        source: &str,
        host: &str,
        tags: &[String],
    ) -> std::result::Result<(), ExecutionLimitRejection> {
        self.check_session_open(source, host, tags)?;
        self.register_session(id, source, host, tags);
        if let Some(session) = self.sessions.get_mut(&id) {
            session.pending = true;
        }
        Ok(())
    }

    pub fn register_session(&mut self, id: Uuid, source: &str, host: &str, tags: &[String]) {
        self.sessions.insert(
            id,
            SessionLimitRecord {
                source: normalize_key(source),
                host: normalize_key(host),
                display_source: source.to_owned(),
                display_host: host.to_owned(),
                tags: normalize_keys(tags),
                kind: "agent".into(),
                pending: false,
                owner: None,
                opened_at: Instant::now(),
                last_activity: Instant::now(),
            },
        );
    }

    pub fn mark_owner(&mut self, id: Uuid, owner: [u8; 32]) {
        if let Some(session) = self.sessions.get_mut(&id) {
            session.owner = Some(owner);
        }
    }

    pub fn session_owner(&self, id: Uuid) -> Option<[u8; 32]> {
        self.sessions.get(&id)?.owner
    }

    pub fn mark_ready(&mut self, id: Uuid) {
        if let Some(session) = self.sessions.get_mut(&id) {
            session.pending = false;
        }
    }

    pub fn mark_terminal(&mut self, id: Uuid) {
        if let Some(session) = self.sessions.get_mut(&id) {
            session.kind = "terminal".into();
        }
    }

    pub fn touch_session(&mut self, id: Uuid) {
        if let Some(session) = self.sessions.get_mut(&id) {
            session.last_activity = Instant::now();
        }
    }

    pub fn session_usage(&self) -> Vec<SessionUsage> {
        let mut sessions: Vec<_> = self
            .sessions
            .iter()
            .map(|(id, session)| SessionUsage {
                id: *id,
                source: session.display_source.clone(),
                host: session.display_host.clone(),
                tags: session.tags.clone(),
                kind: session.kind.clone(),
                pending: session.pending,
                age_secs: session.opened_at.elapsed().as_secs(),
                idle_secs: session.last_activity.elapsed().as_secs(),
            })
            .collect();
        sessions.sort_by(|a, b| b.idle_secs.cmp(&a.idle_secs).then_with(|| a.id.cmp(&b.id)));
        sessions
    }

    pub fn config(&self) -> &ExecutionLimitConfig {
        &self.config
    }

    pub fn unregister_session(&mut self, id: &Uuid) {
        self.sessions.remove(id);
    }

    pub fn session_target(&self, id: &Uuid) -> Option<(String, Vec<String>)> {
        self.sessions
            .get(id)
            .map(|session| (session.display_host.clone(), session.tags.clone()))
    }

    fn check_event_limits(
        &self,
        source: &str,
        targets: &[(String, Vec<String>)],
        events: &[ExecutionEvent],
    ) -> std::result::Result<(), ExecutionLimitRejection> {
        let source_key = normalize_key(source);
        let source_limit = self
            .source_rule(&source_key)
            .per_minute
            .unwrap_or(self.config.default_source_per_minute);
        let source_count = events.iter().filter(|e| e.source == source_key).count();
        if source_limit > 0 && source_count > source_limit {
            return Err(ExecutionLimitRejection {
                scope: format!("source:{source} rate"),
                limit: source_limit,
                current: source_count - 1,
            });
        }

        for (host, tags) in targets {
            let host_key = normalize_key(host);
            let host_limit = self
                .host_rule(&host_key)
                .per_minute
                .unwrap_or(self.config.default_host_per_minute);
            let host_count = events.iter().filter(|e| e.host == host_key).count();
            if host_limit > 0 && host_count > host_limit {
                return Err(ExecutionLimitRejection {
                    scope: format!("host:{host} rate"),
                    limit: host_limit,
                    current: host_count - 1,
                });
            }

            for tag in normalize_keys(tags) {
                let tag_limit = self
                    .tag_rule(&tag)
                    .per_minute
                    .unwrap_or(self.config.default_tag_per_minute);
                let tag_count = events
                    .iter()
                    .filter(|e| e.tags.iter().any(|t| t == &tag))
                    .count();
                if tag_limit > 0 && tag_count > tag_limit {
                    return Err(ExecutionLimitRejection {
                        scope: format!("tag:{tag} rate"),
                        limit: tag_limit,
                        current: tag_count - 1,
                    });
                }
            }
        }

        Ok(())
    }

    fn prune_old_events(&mut self) {
        let window = Duration::from_secs(self.config.window_secs.max(1));
        let now = Instant::now();
        self.events
            .retain(|event| now.duration_since(event.at) <= window);
    }

    fn source_rule(&self, source: &str) -> ExecutionLimitRule {
        self.config.source.get(source).cloned().unwrap_or_default()
    }

    fn host_rule(&self, host: &str) -> ExecutionLimitRule {
        self.config.host.get(host).cloned().unwrap_or_default()
    }

    fn tag_rule(&self, tag: &str) -> ExecutionLimitRule {
        self.config.tag.get(tag).cloned().unwrap_or_default()
    }
}

impl Default for ExecutionLimitConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            window_secs: default_window_secs(),
            default_source_per_minute: default_source_per_minute(),
            default_host_per_minute: default_host_per_minute(),
            default_tag_per_minute: default_tag_per_minute(),
            default_source_max_sessions: default_source_max_sessions(),
            default_host_max_sessions: default_host_max_sessions(),
            default_tag_max_sessions: default_tag_max_sessions(),
            source: HashMap::new(),
            host: HashMap::new(),
            tag: HashMap::new(),
        }
    }
}

static LIMITS_CACHE: crate::config_cache::ConfigCache<ExecutionLimitConfig> =
    crate::config_cache::ConfigCache::new();

pub fn load_execution_limits() -> Result<ExecutionLimitConfig> {
    let path = config_dir()?.join("execution_limits.toml");
    LIMITS_CACHE.load_with(&path, || {
        if !path.exists() {
            return Ok(ExecutionLimitConfig::default());
        }
        let raw = fs::read_to_string(&path)?;
        let mut config: ExecutionLimitConfig = toml::from_str(&raw)?;
        normalize_config_keys(&mut config);
        Ok(config)
    })
}

fn normalize_config_keys(config: &mut ExecutionLimitConfig) {
    config.source = normalize_rule_map(std::mem::take(&mut config.source));
    config.host = normalize_rule_map(std::mem::take(&mut config.host));
    config.tag = normalize_rule_map(std::mem::take(&mut config.tag));
}

fn normalize_rule_map(
    rules: HashMap<String, ExecutionLimitRule>,
) -> HashMap<String, ExecutionLimitRule> {
    rules
        .into_iter()
        .filter_map(|(key, rule)| {
            let key = normalize_key(&key);
            (!key.is_empty()).then_some((key, rule))
        })
        .collect()
}

fn normalize_key(value: &str) -> String {
    value.trim().to_lowercase()
}

fn normalize_keys(values: &[String]) -> Vec<String> {
    values
        .iter()
        .map(|v| normalize_key(v))
        .filter(|v| !v.is_empty())
        .collect()
}

fn default_true() -> bool {
    true
}
fn default_window_secs() -> u64 {
    60
}
fn default_source_per_minute() -> usize {
    30
}
fn default_host_per_minute() -> usize {
    20
}
fn default_tag_per_minute() -> usize {
    60
}
fn default_source_max_sessions() -> usize {
    4
}
fn default_host_max_sessions() -> usize {
    4
}
fn default_tag_max_sessions() -> usize {
    8
}

#[cfg(test)]
mod tests {
    use super::*;

    fn limiter_with_config(config: ExecutionLimitConfig) -> ExecutionLimiter {
        ExecutionLimiter::new(config)
    }

    // V4-3: same rationale as the policy.rs template tests — parse the desktop's
    // built-in execution_limits.toml template content against the real schema.
    #[test]
    fn baseline_template_limits_parses() {
        let raw = "enabled = true\nwindow_secs = 60\ndefault_source_per_minute = 30\ndefault_host_per_minute = 20\ndefault_tag_per_minute = 20\ndefault_source_max_sessions = 5\ndefault_host_max_sessions = 3\ndefault_tag_max_sessions = 3\n";
        let config: ExecutionLimitConfig = toml::from_str(raw).unwrap();
        assert!(config.enabled);
        assert_eq!(config.default_source_per_minute, 30);
        assert_eq!(config.default_host_max_sessions, 3);
    }

    #[test]
    fn development_template_limits_parses() {
        let raw = "enabled = true\nwindow_secs = 60\ndefault_source_per_minute = 120\ndefault_host_per_minute = 60\ndefault_tag_per_minute = 60\ndefault_source_max_sessions = 10\ndefault_host_max_sessions = 6\ndefault_tag_max_sessions = 6\n";
        let config: ExecutionLimitConfig = toml::from_str(raw).unwrap();
        assert_eq!(config.default_source_per_minute, 120);
        assert_eq!(config.default_source_max_sessions, 10);
    }

    #[test]
    fn production_template_limits_parses() {
        let raw = "enabled = true\nwindow_secs = 60\ndefault_source_per_minute = 10\ndefault_host_per_minute = 8\ndefault_tag_per_minute = 8\ndefault_source_max_sessions = 2\ndefault_host_max_sessions = 2\ndefault_tag_max_sessions = 2\n";
        let config: ExecutionLimitConfig = toml::from_str(raw).unwrap();
        assert_eq!(config.default_source_per_minute, 10);
        assert_eq!(config.default_tag_max_sessions, 2);
    }

    #[test]
    fn config_rule_keys_are_normalized() {
        let mut config = ExecutionLimitConfig::default();
        config.source.insert(
            " MCP ".into(),
            ExecutionLimitRule {
                per_minute: Some(1),
                max_sessions: None,
            },
        );
        config.host.insert(
            "Web".into(),
            ExecutionLimitRule {
                per_minute: None,
                max_sessions: Some(2),
            },
        );
        config.tag.insert(
            "Prod".into(),
            ExecutionLimitRule {
                per_minute: Some(3),
                max_sessions: Some(4),
            },
        );

        normalize_config_keys(&mut config);

        assert!(config.source.contains_key("mcp"));
        assert!(config.host.contains_key("web"));
        assert!(config.tag.contains_key("prod"));
    }

    /// A tightened limit takes effect on the next check, without a restart.
    #[test]
    fn applying_a_new_config_changes_the_limit_in_force() {
        let mut limiter = limiter_with_config(ExecutionLimitConfig {
            default_source_per_minute: 5,
            default_host_per_minute: 0,
            default_tag_per_minute: 0,
            ..Default::default()
        });
        let targets = vec![("web".to_string(), vec![])];
        assert!(limiter.check_execution_batch("mcp", &targets).is_ok());
        assert!(limiter.check_execution_batch("mcp", &targets).is_ok());

        let tightened = ExecutionLimitConfig {
            default_source_per_minute: 1,
            default_host_per_minute: 0,
            default_tag_per_minute: 0,
            ..Default::default()
        };
        assert!(
            limiter.apply_config(tightened.clone()),
            "a change is reported"
        );
        assert!(
            !limiter.apply_config(tightened),
            "an identical config is not"
        );

        // The third call now exceeds the new limit of one.
        let err = limiter.check_execution_batch("mcp", &targets).unwrap_err();
        assert_eq!(err.scope, "source:mcp rate");
        assert_eq!(err.limit, 1);
    }

    /// Reloading must not hand out a fresh allowance. The recorded events are what
    /// the limit is measured against; if `apply_config` discarded them, every edit
    /// to the file would reset the window and let a burst through.
    #[test]
    fn applying_a_config_keeps_the_observation_window() {
        let config = ExecutionLimitConfig {
            default_source_per_minute: 1,
            default_host_per_minute: 0,
            default_tag_per_minute: 0,
            ..Default::default()
        };
        let mut limiter = limiter_with_config(config.clone());
        let targets = vec![("web".to_string(), vec![])];
        assert!(limiter.check_execution_batch("mcp", &targets).is_ok());

        // Same limits, re-applied: the previous event still counts.
        limiter.apply_config(config);
        assert!(
            limiter.check_execution_batch("mcp", &targets).is_err(),
            "a reload must not refill the allowance"
        );
    }

    #[test]
    fn execution_rate_limit_blocks_source_overage() {
        let mut limiter = limiter_with_config(ExecutionLimitConfig {
            default_source_per_minute: 1,
            default_host_per_minute: 0,
            default_tag_per_minute: 0,
            ..Default::default()
        });
        let targets = vec![("web".to_string(), vec![])];
        assert!(limiter.check_execution_batch("mcp", &targets).is_ok());
        let err = limiter.check_execution_batch("mcp", &targets).unwrap_err();
        assert_eq!(err.scope, "source:mcp rate");
        assert_eq!(err.limit, 1);
    }

    #[test]
    fn host_rule_overrides_default_rate_limit() {
        let mut host = HashMap::new();
        host.insert(
            "web".into(),
            ExecutionLimitRule {
                per_minute: Some(1),
                max_sessions: None,
            },
        );
        let mut limiter = limiter_with_config(ExecutionLimitConfig {
            default_source_per_minute: 0,
            default_host_per_minute: 10,
            default_tag_per_minute: 0,
            host,
            ..Default::default()
        });
        let targets = vec![("web".to_string(), vec![])];
        assert!(limiter.check_execution_batch("mcp", &targets).is_ok());
        let err = limiter.check_execution_batch("cli", &targets).unwrap_err();
        assert_eq!(err.scope, "host:web rate");
    }

    #[test]
    fn session_limit_blocks_host_overage() {
        let mut limiter = limiter_with_config(ExecutionLimitConfig {
            default_source_max_sessions: 0,
            default_host_max_sessions: 1,
            default_tag_max_sessions: 0,
            ..Default::default()
        });
        limiter.register_session(Uuid::new_v4(), "mcp", "web", &[]);
        let err = limiter.check_session_open("cli", "web", &[]).unwrap_err();
        assert_eq!(err.scope, "host:web sessions");
    }
}
