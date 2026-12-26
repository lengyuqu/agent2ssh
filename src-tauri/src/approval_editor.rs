//! Optimistic editing of the effective approval section. Inactive rules live
//! outside the executable list so older readers never activate a disabled rule.
use crate::{approval::ApprovalPolicy, policy, store};
use anyhow::{bail, ensure, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::path::PathBuf;

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Rule {
    pub origin: Option<usize>,
    pub enabled: bool,
    pub policy: ApprovalPolicy,
}

#[derive(Debug, Serialize)]
pub struct Snapshot {
    pub source: String,
    pub revision: String,
    pub rules: Vec<Rule>,
}

#[derive(Debug, Deserialize)]
pub struct Edit {
    pub revision: String,
    pub rules: Vec<Rule>,
}

struct Document {
    path: PathBuf,
    raw: Value,
    unified: bool,
    revision: String,
    // All unknown fields stay inside the daemon. Edits refer to original
    // rows by index in the revision, including after a rename or reorder.
    rows: Vec<(bool, Value)>,
}

// serde_json's arbitrary_precision representation serializes numbers as
// tagged maps in non-JSON serializers. Build native TOML scalars explicitly.
fn as_toml(value: &Value) -> Result<toml::Value> {
    Ok(match value {
        Value::Null => bail!("TOML cannot represent null"),
        Value::Bool(v) => toml::Value::Boolean(*v),
        Value::Number(v) if v.is_f64() => {
            let f = v
                .as_f64()
                .filter(|f| f.is_finite())
                .ok_or_else(|| anyhow::anyhow!("invalid TOML float"))?;
            toml::Value::Float(f)
        }
        Value::Number(v) => toml::Value::Integer(
            v.as_i64()
                .ok_or_else(|| anyhow::anyhow!("integer outside TOML range"))?,
        ),
        Value::String(v) => toml::Value::String(v.clone()),
        Value::Array(rows) => toml::Value::Array(rows.iter().map(as_toml).collect::<Result<_>>()?),
        Value::Object(fields) => toml::Value::Table(
            fields
                .iter()
                .map(|(key, v)| Ok((key.clone(), as_toml(v)?)))
                .collect::<Result<_>>()?,
        ),
    })
}

impl Document {
    fn load() -> Result<Self> {
        let unified = policy::existing_policy_path()?;
        let path = unified
            .clone()
            .unwrap_or(store::config_dir()?.join("approval_policies.toml"));
        let data = match std::fs::read_to_string(&path) {
            Ok(value) => Some(value),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && unified.is_none() => None,
            Err(e) => return Err(e.into()),
        };
        let mut hash = Sha256::new();
        hash.update(path.as_os_str().as_encoded_bytes());
        hash.update([0, u8::from(data.is_some())]);
        let mut raw = match data {
            None => json!({}),
            Some(text) => {
                hash.update(text.as_bytes());
                if unified.is_some() {
                    policy::parse_policy(&path, &text)?;
                } else {
                    toml::from_str::<crate::approval::ApprovalPolicyFile>(&text)?;
                }
                if path.extension().is_some_and(|ext| ext == "json") {
                    serde_json::from_str(&text)?
                } else {
                    let table: toml::Table = toml::from_str(&text)?;
                    let tree = serde_json::to_value(&table)?;
                    ensure!(
                        as_toml(&tree)? == toml::Value::Table(table),
                        "unsupported TOML extension value; preserve the original document"
                    );
                    tree
                }
            }
        };
        let section = if unified.is_some() {
            raw.as_object_mut()
                .ok_or_else(|| anyhow::anyhow!("invalid policy"))?
                .entry("approval")
                .or_insert_with(|| json!({}))
        } else {
            &mut raw
        };
        let mut rows = Vec::new();
        for v in array(section, "policies")? {
            rows.push((true, v.clone()));
        }
        let mut inactive = Vec::new();
        for v in array(section, "disabled_policies")? {
            let at = v["position"]
                .as_u64()
                .ok_or_else(|| anyhow::anyhow!("invalid disabled rule position"))?;
            ensure!(v["policy"].is_object(), "invalid disabled rule");
            inactive.push((at as usize, v["policy"].clone()));
        }
        inactive.sort_by_key(|(at, _)| *at);
        for (at, value) in inactive {
            rows.insert(at.min(rows.len()), (false, value));
        }
        Ok(Self {
            path,
            raw,
            unified: unified.is_some(),
            revision: hex::encode(hash.finalize()),
            rows,
        })
    }

    fn snapshot(&self) -> Result<Snapshot> {
        let mut rules = Vec::new();
        for (index, (enabled, value)) in self.rows.iter().enumerate() {
            rules.push(Rule {
                origin: Some(index),
                enabled: *enabled,
                policy: serde_json::from_value(value.clone())?,
            });
        }
        Ok(Snapshot {
            source: self
                .path
                .file_name()
                .unwrap()
                .to_string_lossy()
                .into_owned(),
            revision: self.revision.clone(),
            rules,
        })
    }

    fn write(mut self, rules: &[Rule]) -> Result<()> {
        let mut active = Vec::new();
        let mut inactive = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for (index, rule) in rules.iter().enumerate() {
            let mut raw = match rule.origin {
                Some(i) => {
                    ensure!(seen.insert(i), "duplicate origin");
                    self.rows
                        .get(i)
                        .ok_or_else(|| anyhow::anyhow!("invalid origin"))?
                        .1
                        .clone()
                }
                None => json!({}),
            };
            let old = if rule.origin.is_some() {
                serde_json::to_value(serde_json::from_value::<ApprovalPolicy>(raw.clone())?)?
            } else {
                Value::Null
            };
            for (key, value) in serde_json::to_value(&rule.policy)?.as_object().unwrap() {
                if old.get(key) == Some(value) {
                    continue;
                }
                if value.is_null() {
                    raw.as_object_mut().unwrap().remove(key);
                } else {
                    raw[key] = value.clone();
                }
            }
            if rule.enabled {
                active.push(raw)
            } else {
                inactive.push(json!({"position":index,"policy":raw}));
            }
        }
        let section = if self.unified {
            &mut self.raw["approval"]
        } else {
            &mut self.raw
        };
        section["policies"] = Value::Array(active);
        if inactive.is_empty() {
            section.as_object_mut().unwrap().remove("disabled_policies");
        } else {
            section["disabled_policies"] = Value::Array(inactive);
        }
        let text = if self.path.extension().is_some_and(|ext| ext == "json") {
            serde_json::to_string_pretty(&self.raw)?
        } else {
            toml::to_string_pretty(&as_toml(&self.raw)?)?
        };
        // Parse before publishing, including every active rule and the
        // unedited unified risk section. Never leave an unreadable policy.
        if self.unified {
            policy::parse_policy(&self.path, &text)?;
        } else {
            toml::from_str::<crate::approval::ApprovalPolicyFile>(&text)?;
        }
        store::write_private_text(&self.path, &text)?;
        policy::invalidate_policy_cache();
        Ok(())
    }
}

fn array<'a>(section: &'a Value, key: &str) -> Result<&'a [Value]> {
    match section.get(key) {
        Some(Value::Array(a)) => Ok(a),
        None if section.is_object() => Ok(&[]),
        _ => bail!("expected an array of approval rules"),
    }
}

pub fn snapshot() -> Result<Snapshot> {
    let _guard = store::lock_config_file_shared(".approval_policies.lock")?;
    Document::load()?.snapshot()
}

pub fn validate(rules: &[Rule]) -> Result<()> {
    for (index, rule) in rules.iter().enumerate() {
        let p = &rule.policy;
        ensure!(!p.name.trim().is_empty(), "rule {} needs a name", index + 1);
        ensure!(
            p.ttl_secs != Some(0),
            "rule {} needs a positive TTL",
            index + 1
        );
        ensure!(
            p.hosts.iter().chain(&p.tags).all(|v| !v.trim().is_empty()),
            "rule {} has an empty host or tag",
            index + 1
        );
    }
    Ok(())
}

pub fn save(edit: Edit) -> Result<Option<Snapshot>> {
    let _bulk = store::lock_config_file(".hosts.lock")?;
    let _guard = store::lock_config_file(".approval_policies.lock")?;
    let doc = Document::load()?;
    if doc.revision != edit.revision {
        return Ok(None);
    }
    validate(&edit.rules)?;
    doc.write(&edit.rules)?;
    Ok(Some(Document::load()?.snapshot()?))
}

/// The legacy endpoint replaces only active policies. Preserve inactive
/// rules and unknown fields on policy names that survive the replacement.
pub(crate) fn replace_active(policies: &[ApprovalPolicy], only_unified: bool) -> Result<bool> {
    let _guard = store::lock_config_file(".approval_policies.lock")?;
    let doc = Document::load()?;
    if only_unified && !doc.unified {
        return Ok(false);
    }
    let original = doc.snapshot()?.rules;
    let mut seen = std::collections::HashSet::new();
    let mut rules = Vec::new();
    for p in policies {
        let origin = original
            .iter()
            .find(|r| r.enabled && r.policy.name == p.name && seen.insert(r.origin))
            .and_then(|r| r.origin);
        rules.push(Rule {
            origin,
            enabled: true,
            policy: p.clone(),
        });
    }
    for (i, row) in original.into_iter().enumerate() {
        if !row.enabled {
            rules.insert(i.min(rules.len()), row);
        }
    }
    doc.write(&rules)?;
    Ok(true)
}
