//! Allowlisted definitions and settings. Source files are read once by the
//! catalog, then projected without loading any execution or runtime state.

use super::contract::{BehaviorSettingKind, ContractError, ObjectRef};
use super::identity::Fields;
use crate::{
    anomaly::AnomalyConfig, limits::ExecutionLimitConfig, playbook::Playbook,
    policy::AgentPolicyFile,
};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PreferenceSupport {
    CloseWindowAction,
    LocalOnly,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum CloseWindowAction {
    MinimizeToTray,
    QuitApplication,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Preferences {
    close_window_action: Option<CloseWindowAction>,
}

#[derive(Deserialize)]
struct WebhookEvents {
    #[serde(default = "default_webhook_events")]
    events: Vec<String>,
}

fn default_webhook_events() -> Vec<String> {
    vec!["approval_required".to_owned()]
}

pub(super) struct Setting {
    pub name: &'static str,
    pub kind: BehaviorSettingKind,
    pub fields: Fields,
}

pub(super) fn preference(bytes: &[u8]) -> Result<Option<Fields>, ContractError> {
    let preferences: Preferences =
        serde_json::from_slice(bytes).map_err(|_| ContractError::InvalidPackage)?;
    Ok(preferences.close_window_action.map(|action| {
        let value = match action {
            CloseWindowAction::MinimizeToTray => "minimize_to_tray",
            CloseWindowAction::QuitApplication => "quit_application",
        };
        BTreeMap::from([("closeWindowAction".into(), json!(value))])
    }))
}

fn decode_toml<T: DeserializeOwned>(bytes: &[u8]) -> Result<T, ContractError> {
    let source = std::str::from_utf8(bytes).map_err(|_| ContractError::InvalidPackage)?;
    toml::from_str(source).map_err(|_| ContractError::InvalidPackage)
}

fn to_value(value: impl Serialize) -> Result<Value, ContractError> {
    serde_json::to_value(value).map_err(|_| ContractError::InvalidPackage)
}

pub(super) fn fields(value: Value) -> Result<Fields, ContractError> {
    serde_json::from_value(value).map_err(|_| ContractError::InvalidPackage)
}

/// Deserializers for legacy files permit unknown fields. Detect fields the
/// portable projection would silently erase, while allowing omitted defaults.
pub(super) fn known_shape(raw: &Value, projected: &Value) -> bool {
    match (raw, projected) {
        (Value::Object(raw), Value::Object(projected)) => raw.iter().all(|(key, value)| {
            projected
                .get(key)
                .is_some_and(|field| known_shape(value, field))
        }),
        (Value::Array(raw), Value::Array(projected)) => {
            raw.len() == projected.len()
                && raw
                    .iter()
                    .zip(projected)
                    .all(|(raw, field)| known_shape(raw, field))
        }
        (raw, projected) => raw == projected,
    }
}

fn known<T: Serialize + DeserializeOwned>(raw: Value) -> Result<Value, ContractError> {
    let projected = to_value(
        serde_json::from_value::<T>(raw.clone()).map_err(|_| ContractError::InvalidPackage)?,
    )?;
    if !known_shape(&raw, &projected) {
        return Err(ContractError::UnsupportedFeature);
    }
    Ok(projected)
}

fn selector(value: &str, hosts: &BTreeMap<String, ObjectRef>) -> Value {
    match hosts.get(value) {
        Some(target) => json!({"connection": target}),
        None => json!({"pattern": value}),
    }
}

pub(super) fn configuration_setting(
    name: &'static str,
    bytes: &[u8],
    hosts: &BTreeMap<String, ObjectRef>,
) -> Result<Setting, ContractError> {
    use BehaviorSettingKind::*;
    let raw = || -> Result<Value, ContractError> {
        if name.ends_with(".json") {
            serde_json::from_slice(bytes).map_err(|_| ContractError::InvalidPackage)
        } else {
            to_value(decode_toml::<toml::Value>(bytes)?)
        }
    };
    let (name, kind, value) =
        match name {
            "policy.toml" | "policy.json" => {
                let mut value = known::<AgentPolicyFile>(raw()?)?;
                if let Some(rows) = value["approval"]["policies"].as_array_mut() {
                    for row in rows {
                        if let Some(selectors) = row["hosts"].as_array_mut() {
                            for item in selectors {
                                if let Some(name) = item.as_str() {
                                    *item = selector(name, hosts);
                                }
                            }
                        }
                    }
                }
                ("policy", Policy, value)
            }
            "risk_rules.toml" => (
                "risk_rules",
                RiskRules,
                known::<crate::risk_config::RiskRules>(raw()?)?,
            ),
            "execution_limits.toml" => {
                let mut value = known::<ExecutionLimitConfig>(raw()?)?;
                if let Some(overrides) = value["host"].as_object() {
                    value["host"] = Value::Array(overrides.iter().map(|(name, rule)| {
                    json!({"selector": selector(name, hosts), "rule": rule})
                }).collect());
                }
                ("execution_limits", ExecutionLimits, value)
            }
            "anomaly.toml" => ("anomaly", Anomaly, known::<AnomalyConfig>(raw()?)?),
            "webhook.toml" => {
                let webhook = decode_toml::<WebhookEvents>(bytes)?;
                let mut events = webhook.events;
                events.sort();
                events.dedup();
                ("webhook", Webhook, json!({"events": events}))
            }
            _ => return Err(ContractError::InvalidRequest),
        };
    Ok(Setting {
        name,
        kind,
        fields: fields(value)?,
    })
}

pub(super) fn playbooks(bytes: &[u8]) -> Result<Vec<Playbook>, ContractError> {
    let raw = to_value(decode_toml::<toml::Value>(bytes)?)?;
    if raw.as_object().is_none_or(|root| {
        root.keys()
            .any(|key| key != "playbooks" && key != "raw_definitions_json")
    }) {
        return Err(ContractError::UnsupportedFeature);
    }
    let mirror = raw.get("playbooks").cloned().unwrap_or_else(|| json!([]));
    let mirror = mirror.as_array().ok_or(ContractError::InvalidPackage)?;
    let projected: Vec<Playbook> = mirror
        .iter()
        .map(|entry| {
            serde_json::from_value(entry.clone()).map_err(|_| ContractError::InvalidPackage)
        })
        .collect::<Result<_, _>>()?;

    if let Some(documents) = raw.get("raw_definitions_json") {
        let documents: Vec<Value> =
            serde_json::from_str(documents.as_str().ok_or(ContractError::InvalidPackage)?)
                .map_err(|_| ContractError::InvalidPackage)?;
        let definitions = documents
            .iter()
            .cloned()
            .map(known::<Playbook>)
            .collect::<Result<Vec<_>, _>>()?;
        if to_value(&projected)? != Value::Array(definitions) {
            return Err(ContractError::InvalidPackage);
        }
    }
    for entry in mirror {
        known::<Playbook>(entry.clone())?;
    }
    projected
        .into_iter()
        .map(|playbook| {
            crate::playbook::validate_playbook(playbook).map_err(|_| ContractError::InvalidPackage)
        })
        .collect()
}
