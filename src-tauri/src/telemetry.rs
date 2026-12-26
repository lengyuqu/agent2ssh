//! Opt-in, local-only telemetry (K10).
//!
//! Agent2SSH already has rich *local* diagnostics and metrics; what it lacked was
//! a developer-facing aggregation of crashes/usage. This module adds an
//! **opt-in** sink that is **off by default** and **never leaves the machine** —
//! when enabled, events are appended to `~/.agent2ssh/telemetry.jsonl` (a
//! size-capped local file) so a user can collect and share them deliberately.
//! There is intentionally no network exporter: enabling telemetry does not
//! exfiltrate anything; it only starts local aggregation the user can inspect,
//! attach to a bug report, or disable again.
//!
//! The toggle is surfaced in Settings; `record_event` is a no-op until the user
//! flips it on.

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::fs::OpenOptions;
use std::io::Write;

use crate::store::{config_dir, lock_config_file, restrict_file_to_owner};

const TELEMETRY_FILE: &str = "telemetry.jsonl";
const CONFIG_FILE: &str = "telemetry.toml";
const NATIVE_CONFIG_FILE: &str = "native-telemetry.toml";
/// Cap the local telemetry log so it can't grow without bound.
const MAX_TELEMETRY_BYTES: u64 = 2 * 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct TelemetryConfig {
    /// Off by default. When false, [`record_event`] does nothing.
    #[serde(default)]
    pub enabled: bool,
}

fn config_file_path() -> Result<std::path::PathBuf> {
    Ok(config_dir()?.join(CONFIG_FILE))
}

/// Load the telemetry config, defaulting to disabled when the file is absent.
pub fn load_telemetry_config() -> Result<TelemetryConfig> {
    let path = config_file_path()?;
    if !path.exists() {
        return Ok(TelemetryConfig::default());
    }
    let raw = std::fs::read_to_string(&path).context("failed to read telemetry config")?;
    Ok(toml::from_str(&raw).unwrap_or_default())
}

/// Persist the telemetry opt-in setting.
pub fn save_telemetry_config(enabled: bool) -> Result<()> {
    crate::store::ensure_config_dir()?;
    let _guard = lock_config_file(".telemetry.lock")?;
    let path = config_file_path()?;
    let native = config_dir()?.join(NATIVE_CONFIG_FILE);
    let has_native = std::fs::symlink_metadata(&native).is_ok();
    let mut legacy: toml::Table = match std::fs::read_to_string(&path) {
        Ok(text) => toml::from_str(&text).unwrap_or_default(),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => toml::Table::new(),
        Err(error) => return Err(error.into()),
    };
    legacy.insert("enabled".into(), toml::Value::Boolean(enabled));
    // Keep both controls effective. Disable the effective preference first
    // and enable it last if a native override already exists.
    let explicit = format!("enabled = {enabled}\n");
    if has_native && !enabled {
        write_config(&native, &explicit)?;
    }
    write_config(&path, &toml::to_string_pretty(&legacy)?)?;
    if has_native && enabled {
        write_config(&native, &explicit)?;
    }
    Ok(())
}

fn write_config(path: &std::path::Path, value: &str) -> Result<()> {
    let mut temp = tempfile::NamedTempFile::new_in(config_dir()?)?;
    temp.write_all(value.as_bytes())
        .context("failed to write telemetry config")?;
    temp.persist(path)
        .context("failed to replace telemetry config")?;
    Ok(())
}

/// The native client leaves the legacy setting byte-for-byte intact. Older
/// processes therefore retain the user's earlier choice.
pub fn telemetry_enabled() -> bool {
    if let Ok(path) = config_dir().map(|dir| dir.join(NATIVE_CONFIG_FILE)) {
        match std::fs::symlink_metadata(&path) {
            Ok(metadata) if metadata.is_file() && metadata.len() <= 4096 => {
                return std::fs::read_to_string(path).is_ok_and(|raw| {
                    toml::from_str::<TelemetryConfig>(&raw).is_ok_and(|item| item.enabled)
                });
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            _ => return false,
        }
    }
    load_telemetry_config().is_ok_and(|config| config.enabled)
}

/// Append a telemetry event when enabled; otherwise a no-op. Best-effort: a
/// telemetry write failure never propagates to the caller's operation.
pub fn record_event(kind: &str, data: serde_json::Value) {
    if !telemetry_enabled() {
        return;
    }
    if let Err(e) = record_event_inner(kind, data) {
        eprintln!("warning: telemetry record failed: {e}");
    }
}

/// Attribute a Rust panic to its product component. Panic messages and
/// source locations belong to the existing diagnostic log, not aggregation.
pub(crate) fn record_panic(component: &str) {
    let component = match component {
        "cli" => "cli",
        "daemon" => "daemon",
        "mcp" => "mcp",
        "tauri" => "tauri",
        _ => "other",
    };
    record_event("crash", serde_json::json!({ "component": component }));
}

fn record_event_inner(kind: &str, data: serde_json::Value) -> Result<()> {
    crate::store::ensure_config_dir()?;
    let _guard = lock_config_file(".telemetry.lock")?;
    // The fast path before the lock avoids any file creation while disabled.
    // Check again while holding the lock so a completed opt-out stops writes.
    if !telemetry_enabled() {
        return Ok(());
    }
    let path = config_dir()?.join(TELEMETRY_FILE);
    let entry = serde_json::json!({
        "ts": chrono::Utc::now().to_rfc3339(),
        "kind": kind,
        "data": data,
    });
    let line = serde_json::to_string(&entry)?;
    let bytes = line.len() as u64 + 1;
    if bytes > MAX_TELEMETRY_BYTES {
        return Ok(());
    }
    if let Ok(meta) = std::fs::symlink_metadata(&path) {
        anyhow::ensure!(meta.is_file(), "telemetry log must be a regular file");
        if meta.len().saturating_add(bytes) > MAX_TELEMETRY_BYTES {
            std::fs::remove_file(&path)?;
        }
    }
    let mut file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
        .context("failed to open telemetry log")?;
    writeln!(file, "{line}")?;
    restrict_file_to_owner(&path)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::CONFIG_DIR_ENV;

    #[test]
    #[serial_test::serial]
    fn disabled_by_default_and_toggleable() {
        let dir = std::env::temp_dir().join(format!("agent2ssh-tele-{}", uuid::Uuid::new_v4()));
        std::env::set_var(CONFIG_DIR_ENV, &dir);

        // Default: off, and recording is a no-op (no file created).
        assert!(!telemetry_enabled());
        record_event("test", serde_json::json!({"a": 1}));
        assert!(!dir.join(TELEMETRY_FILE).exists());

        // Opt in.
        save_telemetry_config(true).unwrap();
        assert!(telemetry_enabled());
        record_event("test", serde_json::json!({"a": 2}));
        let log = std::fs::read_to_string(dir.join(TELEMETRY_FILE)).unwrap();
        assert!(log.contains("\"kind\":\"test\""), "event written: {log}");

        // Opt back out: recording stops.
        save_telemetry_config(false).unwrap();
        assert!(!telemetry_enabled());

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&dir);
    }
    #[test]
    fn settings_between_native_and_tauri_preserve_legacy_fields_and_effective_consent() {
        let dir = tempfile::tempdir().unwrap();
        crate::store::set_test_config_dir(dir.path());
        let legacy = dir.path().join(CONFIG_FILE);
        let native = dir.path().join(NATIVE_CONFIG_FILE);
        let original_settings = "enabled = true\nother_field = 22\n[custom]\nmode = 'kept'\n";
        std::fs::write(&legacy, original_settings).unwrap();
        assert!(telemetry_enabled());
        std::fs::write(&native, "enabled = false\n").unwrap();
        assert!(!telemetry_enabled());
        record_panic("daemon");
        let log = dir.path().join(TELEMETRY_FILE);
        assert!(!log.exists());
        assert_eq!(std::fs::read_to_string(&legacy).unwrap(), original_settings);
        save_telemetry_config(true).unwrap();
        assert!(telemetry_enabled());
        record_panic("synthetic token and command");
        let original = std::fs::read_to_string(&log).unwrap();
        let row: serde_json::Value = serde_json::from_str(original.trim()).unwrap();
        assert_eq!(row["data"], serde_json::json!({"component":"other"}));
        assert!(!original.contains("synthetic"));
        let retained: toml::Table =
            toml::from_str(&std::fs::read_to_string(&legacy).unwrap()).unwrap();
        assert_eq!(retained["other_field"].as_integer(), Some(22));
        assert_eq!(retained["custom"]["mode"].as_str(), Some("kept"));
        save_telemetry_config(false).unwrap();
        record_panic("daemon");
        assert_eq!(std::fs::read_to_string(log).unwrap(), original);
        crate::store::clear_test_config_dir();
    }
}
