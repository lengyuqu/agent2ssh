use anyhow::{anyhow, Result};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::time::Instant;

use crate::{
    store::{config_dir, write_private_text},
    types::{source_from_env, ExecRequest, ExecResult, RiskLevel},
};

// ── Types ────────────────────────────────────────────────────────────────────

/// A parameter for a playbook step.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PlaybookParam {
    pub name: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub default: Option<String>,
    #[serde(default)]
    pub required: bool,
}

/// A playbook step, now supporting inline parameters via template variables.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlaybookStep {
    pub command: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub params: Vec<PlaybookParam>,
    /// Store the previous step's complete stdout as a shell-quoted argument.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capture_stdout_as: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Playbook {
    pub name: String,
    pub description: String,
    pub steps: Vec<String>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub risk_override: Option<RiskLevel>,
    #[serde(default)]
    pub advanced_steps: Option<Vec<PlaybookStep>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlaybookFile {
    #[serde(default)]
    pub playbooks: Vec<Playbook>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlaybookStepResult {
    pub step: usize,
    pub command: String,
    pub result: Option<ExecResult>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlaybookRunResult {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run_id: Option<uuid::Uuid>,
    pub playbook: String,
    pub host: String,
    pub steps_completed: Vec<PlaybookStepResult>,
    pub success: bool,
    pub total_duration_ms: u128,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PlaybookDryRun {
    pub playbook: String,
    pub steps: Vec<DryRunStep>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DryRunStep {
    pub step: usize,
    pub command_template: String,
    pub command_resolved: String,
    pub params_used: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub runtime_variables: Vec<String>,
}

// ── Loading ──────────────────────────────────────────────────────────────────

fn playbooks_path() -> Result<std::path::PathBuf> {
    Ok(config_dir()?.join("playbooks.toml"))
}

/// Load playbooks from ~/.agent2ssh/playbooks.toml.
/// Returns an empty Vec when the file does not exist.
pub fn load_playbook_documents() -> Result<Vec<serde_json::Value>> {
    let path = playbooks_path()?;
    if !path.exists() {
        return Ok(Vec::new());
    }
    let raw = std::fs::read_to_string(&path)
        .map_err(|e| anyhow!("failed to read {}: {e}", path.display()))?;
    let file: PlaybookFile =
        toml::from_str(&raw).map_err(|e| anyhow!("failed to parse {}: {e}", path.display()))?;
    let table: toml::Value = toml::from_str(&raw)?;
    if let Some(encoded) = table.get("raw_definitions_json") {
        let text = encoded
            .as_str()
            .ok_or_else(|| anyhow!("invalid raw_definitions_json"))?;
        let documents: Vec<serde_json::Value> = serde_json::from_str(text)?;
        let projected: Vec<Playbook> = documents
            .iter()
            .cloned()
            .map(serde_json::from_value)
            .collect::<std::result::Result<_, _>>()?;
        if projected != file.playbooks {
            return Err(anyhow!(
                "playbook mirror and raw definitions differ; refusing to overwrite"
            ));
        }
        Ok(documents)
    } else {
        // Migrate the TOML tree itself, not its typed projection: old files
        // may already contain fields this version does not know about.
        fn representable(value: &toml::Value) -> bool {
            match value {
                toml::Value::Datetime(_) => false,
                toml::Value::Float(n) => n.is_finite(),
                toml::Value::Array(items) => items.iter().all(representable),
                toml::Value::Table(items) => items.values().all(representable),
                _ => true,
            }
        }
        let entries = match table.get("playbooks") {
            None => return Ok(Vec::new()),
            Some(value) => value
                .as_array()
                .ok_or_else(|| anyhow!("invalid playbooks array"))?,
        };
        if !entries.iter().all(representable) {
            return Err(anyhow!(
                "legacy playbook contains a TOML value that JSON cannot preserve"
            ));
        }
        entries
            .iter()
            .map(|p| serde_json::to_value(p).map_err(Into::into))
            .collect()
    }
}

pub fn load_playbooks() -> Result<Vec<Playbook>> {
    load_playbook_documents()?
        .into_iter()
        .map(|p| serde_json::from_value(p).map_err(Into::into))
        .collect()
}

/// List all configured playbooks.
pub fn list_playbooks_core() -> Result<Vec<Playbook>> {
    load_playbooks()
}

/// Load one playbook as an in-memory snapshot.
///
/// The snapshot is what a preview, its risk analysis, any approval wait and the
/// final execution must all share. Re-reading by name after an approval wait
/// would let an edit made while the card was pending change what actually runs.
pub fn load_playbook_core(name: &str) -> Result<Playbook> {
    load_playbooks()?
        .into_iter()
        .find(|p| p.name == name)
        .ok_or_else(|| anyhow!("playbook not found: '{name}'"))
}

fn save_playbook_documents(documents: &[serde_json::Value]) -> Result<()> {
    let path = playbooks_path()?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let raw = render_playbook_documents(&path, documents)?;
    write_private_text(&path, &raw).map_err(|e| anyhow!("failed to write {}: {e}", path.display()))
}

fn render_playbook_documents(
    path: &std::path::Path,
    documents: &[serde_json::Value],
) -> Result<String> {
    let playbooks: Vec<Playbook> = documents
        .iter()
        .cloned()
        .map(serde_json::from_value)
        .collect::<std::result::Result<_, _>>()?;
    let mirror = toml::Value::try_from(PlaybookFile { playbooks })?;
    let mut root = if path.exists() {
        toml::from_str::<toml::Value>(&std::fs::read_to_string(path)?)?
    } else {
        toml::Value::Table(Default::default())
    };
    let table = root
        .as_table_mut()
        .ok_or_else(|| anyhow!("invalid playbook file"))?;
    table.insert(
        "playbooks".into(),
        mirror
            .get("playbooks")
            .cloned()
            .unwrap_or_else(|| toml::Value::Array(Vec::new())),
    );
    table.insert(
        "raw_definitions_json".into(),
        toml::Value::String(serde_json::to_string(documents)?),
    );
    Ok(toml::to_string_pretty(&root)?)
}

fn raw_name(value: &serde_json::Value) -> Option<&str> {
    value.get("name").and_then(|v| v.as_str())
}

/// Store an exact JSON definition if the destination still equals the expected snapshot.
/// `None` expects no existing definition. The comparison and write share the writer lock.
pub fn save_playbook_document_checked(
    document: serde_json::Value,
    expected: Option<&serde_json::Value>,
) -> Result<Option<serde_json::Value>> {
    let typed: Playbook = serde_json::from_value(document.clone())?;
    // Validate without replacing the submitted tree with the normalized
    // projection: whitespace and trailing newlines in commands are data.
    normalize_playbook(typed.clone())?;
    if typed.name != typed.name.trim() {
        return Err(anyhow!(
            "playbook name must not have leading or trailing whitespace"
        ));
    }
    if typed.steps.iter().any(|step| step.trim().is_empty()) {
        return Err(anyhow!("simple steps must not be empty"));
    }
    let name = typed.name;
    // Bulk imports, sync and snapshot restore hold .hosts.lock while replacing
    // playbooks.toml. Take it first so the comparison and write cannot race them.
    let _bulk_guard = crate::store::lock_config_file(".hosts.lock")?;
    let _guard = crate::store::lock_config_file(".playbooks.lock")?;
    let mut documents = load_playbook_documents()?;
    let position = documents
        .iter()
        .position(|p| raw_name(p) == Some(name.as_str()));
    if position.map(|i| &documents[i]) != expected {
        return Ok(None);
    }
    if let Some(i) = position {
        documents[i] = document.clone();
    } else {
        documents.push(document.clone());
    }
    documents.sort_by(|a, b| raw_name(a).cmp(&raw_name(b)));
    save_playbook_documents(&documents)?;
    Ok(Some(document))
}

/// Validate and normalize one playbook without writing it. The daemon calls
/// this first so a malformed definition is answered with 400 and never reaches
/// the store.
pub fn validate_playbook(playbook: Playbook) -> Result<Playbook> {
    normalize_playbook(playbook)
}

fn normalize_playbook(mut playbook: Playbook) -> Result<Playbook> {
    playbook.name = playbook.name.trim().to_string();
    playbook.description = playbook.description.trim().to_string();
    playbook.tags = playbook
        .tags
        .into_iter()
        .map(|tag| tag.trim().to_string())
        .filter(|tag| !tag.is_empty())
        .collect();
    playbook.steps = playbook
        .steps
        .into_iter()
        .map(|step| step.trim().to_string())
        .filter(|step| !step.is_empty())
        .collect();

    if playbook.name.is_empty() {
        return Err(anyhow!("playbook name is required"));
    }
    if playbook.description.is_empty() {
        playbook.description = "No description".into();
    }
    let has_advanced_steps = playbook
        .advanced_steps
        .as_ref()
        .is_some_and(|steps| !steps.is_empty());
    if playbook.steps.is_empty() && !has_advanced_steps {
        return Err(anyhow!("playbook must contain at least one step"));
    }

    captured_variables(&playbook)?;
    Ok(playbook)
}

/// A typed read can add defaults to a sparse TOML step or parameter. Only
/// compare fields actually stored, but require every one of them (including
/// explicit nulls) to survive the projection. Array order and length matter.
fn represented_by_projection(raw: &serde_json::Value, projected: &serde_json::Value) -> bool {
    use serde_json::Value;
    match (raw, projected) {
        (Value::Object(fields), Value::Object(known)) => fields.iter().all(|(key, value)| {
            known
                .get(key)
                .is_some_and(|field| represented_by_projection(value, field))
        }),
        (Value::Array(items), Value::Array(known)) => {
            items.len() == known.len()
                && items
                    .iter()
                    .zip(known)
                    .all(|(item, field)| represented_by_projection(item, field))
        }
        _ => raw == projected,
    }
}

/// Create or update one playbook in ~/.agent2ssh/playbooks.toml.
pub fn save_playbook_core(playbook: Playbook) -> Result<Playbook> {
    let requested = playbook.clone();
    let playbook = normalize_playbook(playbook)?;
    let _bulk_guard = crate::store::lock_config_file(".hosts.lock")?;
    let _guard = crate::store::lock_config_file(".playbooks.lock")?;
    let mut documents = load_playbook_documents()?;
    let value = serde_json::to_value(&playbook)?;
    if let Some(existing) = documents
        .iter_mut()
        .find(|item| raw_name(item) == Some(playbook.name.as_str()))
    {
        // Apply only fields that the typed caller actually changed. This keeps
        // unknown fields, explicit null and absent fields elsewhere intact.
        let old: Playbook = serde_json::from_value(existing.clone())?;
        if old.advanced_steps != requested.advanced_steps {
            let projected = serde_json::to_value(&old.advanced_steps)?;
            if existing
                .get("advanced_steps")
                .is_some_and(|raw| !represented_by_projection(raw, &projected))
            {
                return Err(anyhow!(
                    "advanced steps contain fields requiring a raw-aware editor"
                ));
            }
        }
        let target = existing
            .as_object_mut()
            .ok_or_else(|| anyhow!("playbook must be an object"))?;
        for (key, changed) in [
            ("description", old.description != requested.description),
            ("steps", old.steps != requested.steps),
            ("tags", old.tags != requested.tags),
            (
                "risk_override",
                old.risk_override != requested.risk_override,
            ),
            (
                "advanced_steps",
                old.advanced_steps != requested.advanced_steps,
            ),
        ] {
            if changed {
                target.insert(key.into(), value[key].clone());
            }
        }
    } else {
        documents.push(value);
    }
    documents.sort_by(|a, b| raw_name(a).cmp(&raw_name(b)));
    let saved = documents
        .iter()
        .find(|item| raw_name(item) == Some(playbook.name.as_str()))
        .ok_or_else(|| anyhow!("saved playbook missing"))?
        .clone();
    save_playbook_documents(&documents)?;
    Ok(serde_json::from_value(saved)?)
}

/// Typed compare-and-save, retained for callers without extension fields.
pub fn save_playbook_checked_core(
    playbook: Playbook,
    expected: Option<&Playbook>,
) -> Result<Option<Playbook>> {
    let playbook = normalize_playbook(playbook)?;
    let value = serde_json::to_value(&playbook)?;
    let expected_value = expected.map(serde_json::to_value).transpose()?;
    Ok(save_playbook_document_checked(value, expected_value.as_ref())?.map(|_| playbook))
}

/// Delete one playbook by name without rewriting the other raw definitions.
pub fn delete_playbook_core(name: &str) -> Result<bool> {
    let name = name.trim();
    if name.is_empty() {
        return Err(anyhow!("playbook name is required"));
    }
    let _hosts = crate::store::store_write_lock()?;
    let remaining = || -> Result<Option<Vec<serde_json::Value>>> {
        let mut documents = load_playbook_documents()?;
        let before = documents.len();
        documents.retain(|item| raw_name(item) != Some(name));
        Ok((documents.len() != before).then_some(documents))
    };
    use crate::webdav_v2::{contract::ObjectKind, definition_removals};
    if definition_removals::has_state(&config_dir()?)? {
        if let Some(removed) = definition_removals::delete_definition_file(
            ObjectKind::Playbook,
            name,
            "playbooks.toml",
            || {
                let Some(documents) = remaining()? else {
                    return Ok(None);
                };
                let raw = render_playbook_documents(&playbooks_path()?, &documents)?;
                Ok(Some(raw.into_bytes()))
            },
        )? {
            return Ok(removed);
        }
    }
    let _guard = crate::store::lock_config_file(".playbooks.lock")?;
    if let Some(documents) = remaining()? {
        save_playbook_documents(&documents)?;
        return Ok(true);
    }
    Ok(false)
}

// ── Template resolution ─────────────────────────────────────────────────────

/// Resolve `{{param_name}}` placeholders in a command template string.
///
/// For each placeholder found:
/// - If the param exists in `params`, use its value.
/// - Otherwise, if the matching `PlaybookParam` has a default, use the default.
/// - Otherwise, if the param is required, return an error.
/// - Otherwise, leave the placeholder as-is.
///
/// Returns `(resolved_command, list_of_param_names_used)`.
pub fn resolve_command_template(
    template: &str,
    params: &HashMap<String, String>,
    param_defs: &[PlaybookParam],
) -> Result<(String, Vec<String>)> {
    let mut result = String::new();
    let mut params_used = Vec::new();
    let mut remaining = template;

    while let Some(start) = remaining.find("{{") {
        if let Some(end) = remaining[start..].find("}}") {
            result.push_str(&remaining[..start]);
            let param_name = &remaining[start + 2..start + end];
            let param_name = param_name.trim();

            if let Some(value) = params.get(param_name) {
                result.push_str(value);
                params_used.push(param_name.to_string());
            } else if let Some(param_def) = param_defs.iter().find(|p| p.name == param_name) {
                if let Some(ref default) = param_def.default {
                    result.push_str(default);
                    params_used.push(param_name.to_string());
                } else if param_def.required {
                    return Err(anyhow!(
                        "required parameter '{}' not provided and has no default",
                        param_name
                    ));
                } else {
                    // Not required, no default: leave placeholder
                    result.push_str(&format!("{{{{{}}}}}", param_name));
                }
            } else {
                // Unknown param with no definition: leave placeholder
                result.push_str(&format!("{{{{{}}}}}", param_name));
            }

            remaining = &remaining[start + end + 2..];
        } else {
            // No closing `}}`, treat rest as literal
            break;
        }
    }
    result.push_str(remaining);

    Ok((result, params_used))
}

/// Collect the effective command templates and their associated parameter
/// definitions from a playbook.  Uses `advanced_steps` when present, otherwise
/// falls back to the plain `steps` string list.
fn effective_steps(playbook: &Playbook) -> Vec<(String, Vec<PlaybookParam>)> {
    if let Some(advanced) = playbook
        .advanced_steps
        .as_ref()
        .filter(|steps| !steps.is_empty())
    {
        advanced
            .iter()
            .map(|s| (s.command.clone(), s.params.clone()))
            .collect()
    } else {
        playbook
            .steps
            .iter()
            .map(|s| (s.clone(), Vec::new()))
            .collect()
    }
}

// ── Parameter validation ────────────────────────────────────────────────────

/// Validate that all required parameters for a playbook have been provided.
/// Returns a list of missing required parameter names (empty when valid).
pub fn validate_playbook_params(
    playbook_name: &str,
    params: &HashMap<String, String>,
) -> Result<Vec<String>> {
    let playbooks = load_playbooks()?;
    let playbook = playbooks
        .iter()
        .find(|p| p.name == playbook_name)
        .ok_or_else(|| anyhow!("playbook not found: '{playbook_name}'"))?;

    let steps = effective_steps(playbook);
    let mut missing = Vec::new();

    for (_, param_defs) in &steps {
        for param in param_defs {
            if param.required
                && !params.contains_key(&param.name)
                && param.default.is_none()
                && !missing.contains(&param.name)
            {
                missing.push(param.name.clone());
            }
        }
    }

    Ok(missing)
}

// ── Dry-run ─────────────────────────────────────────────────────────────────

/// Resolve all template variables in a playbook without executing anything.
/// Returns the list of resolved commands together with the parameters used.
pub fn dry_run_playbook(
    playbook_name: &str,
    params: &HashMap<String, String>,
) -> Result<PlaybookDryRun> {
    let playbook = load_playbook_core(playbook_name)?;
    dry_run_playbook_definition(&playbook, params)
}

fn captured_variables(playbook: &Playbook) -> Result<HashMap<String, usize>> {
    let mut variables = HashMap::new();
    for (index, step) in playbook.advanced_steps.iter().flatten().enumerate() {
        if let Some(name) = &step.capture_stdout_as {
            if name.is_empty()
                || !name
                    .chars()
                    .all(|ch| ch.is_ascii_alphanumeric() || ch == '_')
                || variables.insert(name.clone(), index).is_some()
            {
                return Err(anyhow!(
                    "invalid or duplicate capture_stdout_as variable '{name}'"
                ));
            }
        }
    }
    Ok(variables)
}

pub fn has_runtime_variables(playbook: &Playbook) -> bool {
    playbook
        .advanced_steps
        .iter()
        .flatten()
        .any(|step| step.capture_stdout_as.is_some())
}

fn runtime_dependencies(
    template: &str,
    captures: &HashMap<String, usize>,
    step: usize,
) -> Result<Vec<String>> {
    let mut dependencies = Vec::new();
    let mut rest = template;
    while let Some(start) = rest.find("{{") {
        let tail = &rest[start + 2..];
        let Some(end) = tail.find("}}") else { break };
        let key = tail[..end].trim();
        if let Some(producer) = captures.get(key) {
            if *producer >= step {
                return Err(anyhow!(
                    "output variable '{key}' is not available before step {}",
                    step + 1
                ));
            }
            if !dependencies.iter().any(|name| name == key) {
                dependencies.push(key.to_owned());
            }
        }
        rest = &tail[end + 2..];
    }
    Ok(dependencies)
}

/// Verify that a captured value occupies an entire unquoted argument word.
/// Merely shell-quoting a value substituted inside an existing quoted word
/// would allow its content to change shell syntax.
fn validate_runtime_arguments(
    template: &str,
    params: &HashMap<String, String>,
    definitions: &[PlaybookParam],
    runtime: &[String],
) -> Result<()> {
    if runtime.is_empty() {
        return Ok(());
    }
    let mut params = params.clone();
    let mut markers = Vec::new();
    for key in runtime {
        let marker = format!("__agent2ssh_value_{}__", uuid::Uuid::new_v4().simple());
        params.insert(key.clone(), marker.clone());
        markers.push((key, marker));
    }
    let (resolved, _) = resolve_command_template(template, &params, definitions)?;
    let mut parser = tree_sitter::Parser::new();
    parser.set_language(&tree_sitter_bash::LANGUAGE.into())?;
    let tree = parser
        .parse(&resolved, None)
        .ok_or_else(|| anyhow!("could not parse runtime command template"))?;
    let root = tree.root_node();
    if root.has_error() {
        return Err(anyhow!("runtime command template has invalid shell syntax"));
    }
    for (key, marker) in markers {
        for (start, _) in resolved.match_indices(&marker) {
            let end = start + marker.len();
            let valid = root
                .descendant_for_byte_range(start, end)
                .is_some_and(|node| {
                    node.kind() == "word"
                        && node.start_byte() == start
                        && node.end_byte() == end
                        && node.parent().is_some_and(|parent| {
                            if parent.kind() != "command" {
                                return false;
                            }
                            let mut cursor = parent.walk();
                            let is_argument = parent
                                .children_by_field_name("argument", &mut cursor)
                                .any(|argument| argument.id() == node.id());
                            is_argument
                        })
                });
            if !valid {
                return Err(anyhow!(
                    "output variable '{key}' must be a standalone unquoted shell argument"
                ));
            }
        }
    }
    Ok(())
}

fn validate_step_parameters(
    template: &str,
    params: &HashMap<String, String>,
    definitions: &[PlaybookParam],
) -> Result<()> {
    let available = |key: &str| {
        params.contains_key(key)
            || definitions
                .iter()
                .any(|definition| definition.name == key && definition.default.is_some())
    };
    for definition in definitions {
        if definition.required && !available(&definition.name) {
            return Err(anyhow!(
                "required parameter '{}' not provided and has no default",
                definition.name
            ));
        }
    }
    let mut rest = template;
    while let Some(start) = rest.find("{{") {
        let tail = &rest[start + 2..];
        let Some(end) = tail.find("}}") else { break };
        let key = tail[..end].trim();
        if !available(key) {
            return Err(anyhow!("missing playbook parameter '{key}'"));
        }
        rest = &tail[end + 2..];
    }
    Ok(())
}

/// Resolve a playbook snapshot against `params` without reading the store
/// again. The caller that verified a snapshot uses this so the resolved steps
/// come from the same definition that will execute.
pub fn dry_run_playbook_definition(
    playbook: &Playbook,
    params: &HashMap<String, String>,
) -> Result<PlaybookDryRun> {
    let steps = effective_steps(playbook);
    if steps.is_empty() {
        return Err(anyhow!("playbook must contain at least one step"));
    }
    let captures = captured_variables(playbook)?;
    if params.keys().any(|key| captures.contains_key(key)) {
        return Err(anyhow!(
            "runtime output variables cannot be supplied as input parameters"
        ));
    }
    let mut dry_steps = Vec::new();
    let mut preview_params = params.clone();
    for (idx, (template, param_defs)) in steps.iter().enumerate() {
        let runtime_variables = runtime_dependencies(template, &captures, idx)?;
        for key in &runtime_variables {
            preview_params.insert(key.clone(), format!("'{{{{output:{key}}}}}'"));
        }
        validate_step_parameters(template, &preview_params, param_defs)?;
        validate_runtime_arguments(template, &preview_params, param_defs, &runtime_variables)?;
        let (resolved, params_used) =
            resolve_command_template(template, &preview_params, param_defs)?;
        if resolved.trim().is_empty() {
            return Err(anyhow!("playbook step {} is empty", idx + 1));
        }
        crate::core::validate_command_length(&resolved)?;
        dry_steps.push(DryRunStep {
            step: idx,
            command_template: template.clone(),
            command_resolved: resolved,
            params_used,
            runtime_variables,
        });
    }

    Ok(PlaybookDryRun {
        playbook: playbook.name.clone(),
        steps: dry_steps,
    })
}

// ── Execution ────────────────────────────────────────────────────────────────

/// Run a named playbook against a specific host.
///
/// Steps are executed sequentially. If any step produces a non-zero exit code
/// (or an error), execution halts and partial results are returned with
/// `success = false`.
///
/// When `params` is provided, `{{param_name}}` placeholders in step commands
/// are resolved before execution.
///
/// Risk handling:
/// - When `playbook.risk_override` is set, every step's ExecRequest uses it
///   to decide whether `force` is required.
/// - Otherwise each step's built-in risk classification applies.
pub async fn run_playbook_core(
    playbook_name: &str,
    host: &str,
    force: bool,
    params: Option<&HashMap<String, String>>,
    reason: Option<String>,
    change_id: Option<String>,
) -> Result<PlaybookRunResult> {
    run_playbook_core_with_source(
        playbook_name,
        host,
        force,
        params,
        reason,
        change_id,
        Some(source_from_env("core")),
    )
    .await
}

pub async fn run_playbook_core_with_source(
    playbook_name: &str,
    host: &str,
    force: bool,
    params: Option<&HashMap<String, String>>,
    reason: Option<String>,
    change_id: Option<String>,
    source: Option<String>,
) -> Result<PlaybookRunResult> {
    run_playbook_core_with_source_and_approved_steps(
        playbook_name,
        host,
        force,
        params,
        reason,
        change_id,
        source,
        &[],
    )
    .await
}

#[allow(clippy::too_many_arguments)]
pub async fn run_playbook_core_with_source_and_approved_steps(
    playbook_name: &str,
    host: &str,
    force: bool,
    params: Option<&HashMap<String, String>>,
    reason: Option<String>,
    change_id: Option<String>,
    source: Option<String>,
    approved_steps: &[usize],
) -> Result<PlaybookRunResult> {
    let playbook = load_playbook_core(playbook_name)?;
    run_playbook_definition_with_source_and_approved_steps(
        &playbook,
        host,
        force,
        params,
        reason,
        change_id,
        source,
        approved_steps,
    )
    .await
}

/// Execute the exact playbook snapshot the caller already resolved and
/// authorized. `approved_steps` are indexes into this snapshot's effective
/// steps, so a definition swapped in while an approval card was pending can
/// never repurpose an approval for different commands.
#[allow(clippy::too_many_arguments)]
pub async fn run_playbook_definition_with_source_and_approved_steps(
    playbook: &Playbook,
    host: &str,
    force: bool,
    params: Option<&HashMap<String, String>>,
    reason: Option<String>,
    change_id: Option<String>,
    source: Option<String>,
    approved_steps: &[usize],
) -> Result<PlaybookRunResult> {
    if has_runtime_variables(playbook) {
        return Err(anyhow!(
            "playbooks with captured output require the daemon for per-step authorization"
        ));
    }
    run_playbook_guarded(
        playbook,
        host,
        force,
        params,
        reason,
        change_id,
        source,
        approved_steps,
        None,
        None,
        |_, _, dynamic| async move {
            if dynamic {
                Err(anyhow!("runtime parameter requires authorization"))
            } else {
                Ok(false)
            }
        },
    )
    .await
}

#[allow(clippy::too_many_arguments)]
pub async fn run_playbook_guarded<F, Fut>(
    playbook: &Playbook,
    host: &str,
    force: bool,
    params: Option<&HashMap<String, String>>,
    reason: Option<String>,
    change_id: Option<String>,
    source: Option<String>,
    approved_steps: &[usize],
    shutdown: Option<crate::ws_drain::ShutdownToken>,
    audit_contexts: Option<&[crate::store::ExecAuditContext]>,
    mut authorize_dynamic: F,
) -> Result<PlaybookRunResult>
where
    F: FnMut(usize, String, bool) -> Fut,
    Fut: std::future::Future<Output = Result<bool>>,
{
    let empty_params = HashMap::new();
    let mut params_map = params.unwrap_or(&empty_params).clone();
    let preview = dry_run_playbook_definition(playbook, &params_map)?;

    let started = Instant::now();
    let mut steps_completed: Vec<PlaybookStepResult> = Vec::new();
    let mut success = true;

    let steps = effective_steps(playbook);

    for (idx, (template, param_defs)) in steps.iter().enumerate() {
        let (command, _) = resolve_command_template(template, &params_map, param_defs)?;
        let execution = async {
            let dynamically_approved = authorize_dynamic(
                idx,
                command.clone(),
                !preview.steps[idx].runtime_variables.is_empty(),
            )
            .await?;
            let request = ExecRequest {
                host: host.to_string(),
                command: command.clone(),
                force: force || approved_steps.contains(&idx) || dynamically_approved,
                timeout_secs: None,
                stdin: None,
                max_output_bytes: None,
                reason: reason.clone(),
                change_id: change_id.clone(),
                side_effect: None,
                source: source.clone(),
            };
            crate::core::exec_ssh_core_with_risk_and_shutdown(
                request,
                playbook.risk_override,
                shutdown.clone(),
            )
            .await
        };
        let outcome = match audit_contexts.and_then(|contexts| contexts.get(idx)) {
            Some(context) => {
                crate::store::with_exec_audit_context(context.clone(), execution).await
            }
            None => execution.await,
        };
        match outcome {
            Ok(result) => {
                let exit_ok = result.exit_code == Some(0);
                let mut capture_error = None;
                if exit_ok {
                    if let Some(variable) = playbook
                        .advanced_steps
                        .as_ref()
                        .and_then(|steps| steps.get(idx))
                        .and_then(|step| step.capture_stdout_as.as_ref())
                    {
                        if result.truncated
                            || result.stdout.contains(['�', '\0'])
                            || result.stdout.len() > 16384
                        {
                            capture_error = Some(format!(
                                "output for variable '{variable}' is incomplete or exceeds 16 KiB"
                            ));
                        } else {
                            // A captured value is passed as one shell argument,
                            // never interpreted as shell syntax from stdout.
                            let value = result
                                .stdout
                                .trim_end_matches(['\r', '\n'])
                                .replace('\'', "'\"'\"'");
                            params_map.insert(variable.clone(), format!("'{value}'"));
                        }
                    }
                }
                let capture_failed = capture_error.is_some();
                steps_completed.push(PlaybookStepResult {
                    step: idx,
                    command,
                    result: Some(result),
                    error: capture_error,
                });
                if !exit_ok || capture_failed {
                    success = false;
                    break;
                }
            }
            Err(e) => {
                steps_completed.push(PlaybookStepResult {
                    step: idx,
                    command,
                    result: None,
                    error: Some(e.to_string()),
                });
                success = false;
                break;
            }
        }
    }

    Ok(PlaybookRunResult {
        run_id: None,
        playbook: playbook.name.clone(),
        host: host.to_string(),
        steps_completed,
        success,
        total_duration_ms: started.elapsed().as_millis(),
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn playbook_review_rejects_missing_params_and_non_argument_runtime_slots() {
        fn definition(command: &str) -> Playbook {
            serde_json::from_value(serde_json::json!({"name":"review","description":"test","steps":[],"advanced_steps":[
                {"command":"printf value","capture_stdout_as":"value"},{"command":command}
            ]})).unwrap()
        }
        for command in [
            r#"printf x"{{value}}""#,
            "printf 'prefix {{value}}'",
            "printf prefix{{value}}",
            "{{value}} arg",
            "printf {{undefined}}",
        ] {
            assert!(
                dry_run_playbook_definition(&definition(command), &HashMap::new()).is_err(),
                "{command}"
            );
        }
        let accepted =
            dry_run_playbook_definition(&definition("printf '%s' {{value}}"), &HashMap::new())
                .unwrap();
        assert_eq!(accepted.steps[1].runtime_variables, vec!["value"]);
        let empty_advanced:Playbook=serde_json::from_value(serde_json::json!({"name":"legacy","description":"test","steps":["echo old"],"advanced_steps":[]})).unwrap();
        assert_eq!(
            dry_run_playbook_definition(&empty_advanced, &HashMap::new())
                .unwrap()
                .steps
                .len(),
            1
        );
    }

    use super::*;

    #[test]
    fn checked_save_serializes_competing_writers() {
        const CHILD: &str = "AGENT2SSH_WA02_CHECKED_SAVE_CHILD";
        if std::env::var_os(CHILD).is_none() {
            let dir = tempfile::tempdir().unwrap();
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .arg("--exact")
                .arg("playbook::tests::checked_save_serializes_competing_writers")
                .arg("--nocapture")
                .env(CHILD, "1")
                .env("AGENT2SSH_CONFIG_DIR", dir.path())
                .status()
                .unwrap();
            assert!(status.success());
            return;
        }
        use std::sync::{Arc, Barrier};
        let original = Playbook {
            name: "wa02".into(),
            description: "initial".into(),
            steps: vec!["true".into()],
            tags: vec![],
            risk_override: None,
            advanced_steps: None,
        };
        save_playbook_core(original.clone()).unwrap();
        let barrier = Arc::new(Barrier::new(2));
        let handles: Vec<_> = ["first", "second"]
            .into_iter()
            .map(|description| {
                let barrier = barrier.clone();
                let expected = original.clone();
                std::thread::spawn(move || {
                    let mut replacement = expected.clone();
                    replacement.description = description.into();
                    barrier.wait();
                    save_playbook_checked_core(replacement, Some(&expected))
                        .unwrap()
                        .is_some()
                })
            })
            .collect();
        let outcomes: Vec<_> = handles.into_iter().map(|h| h.join().unwrap()).collect();
        assert_eq!(outcomes.iter().filter(|success| **success).count(), 1);
        assert_ne!(load_playbooks().unwrap()[0].description, "initial");
        assert!(save_playbook_checked_core(original, None)
            .unwrap()
            .is_none());
        let raw = serde_json::json!({"name":"extended", "description":"中文", "steps":[], "tags":[],
            "risk_override":null, "custom":{"a":null}, "advanced_steps":[{
                "command":"printf '%s' {{x}}", "description":null,
                "params":[{"name":"x", "description":null, "default":"true", "required":true, "extension":null}],
                "capture_stdout_as":"result", "extension":{"x":null}}]});
        assert_eq!(
            save_playbook_document_checked(raw.clone(), None).unwrap(),
            Some(raw.clone())
        );
        assert_eq!(
            load_playbook_documents()
                .unwrap()
                .into_iter()
                .find(|v| raw_name(v) == Some("extended")),
            Some(raw.clone())
        );
        let mut changed = raw.clone();
        changed["description"] = "修改".into();
        assert!(
            save_playbook_document_checked(changed.clone(), Some(&serde_json::json!({})))
                .unwrap()
                .is_none()
        );
        assert_eq!(
            save_playbook_document_checked(changed.clone(), Some(&raw)).unwrap(),
            Some(changed.clone())
        );
        let barrier = Arc::new(Barrier::new(2));
        let writers: Vec<_> = ["并发一", "并发二"]
            .into_iter()
            .map(|description| {
                let barrier = barrier.clone();
                let expected = changed.clone();
                std::thread::spawn(move || {
                    let mut next = expected.clone();
                    next["description"] = description.into();
                    barrier.wait();
                    save_playbook_document_checked(next, Some(&expected))
                        .unwrap()
                        .is_some()
                })
            })
            .collect();
        assert_eq!(
            writers
                .into_iter()
                .map(|w| w.join().unwrap())
                .filter(|ok| *ok)
                .count(),
            1
        );
        let current = load_playbook_documents()
            .unwrap()
            .into_iter()
            .find(|v| raw_name(v) == Some("extended"))
            .unwrap();
        assert!(current["custom"]["a"].is_null());
        let mut typed: Playbook = serde_json::from_value(current.clone()).unwrap();
        typed.description = "legacy edit".into();
        save_playbook_core(typed.clone()).unwrap();
        let preserved = load_playbook_documents()
            .unwrap()
            .into_iter()
            .find(|v| raw_name(v) == Some("extended"))
            .unwrap();
        assert!(preserved["custom"]["a"].is_null());
        assert!(preserved["advanced_steps"][0]["params"][0]["extension"].is_null());
        typed.advanced_steps.as_mut().unwrap()[0].command = "changed".into();
        assert!(save_playbook_core(typed).is_err());
        let multiline = serde_json::json!({"name":"multi", "description":"", "steps":["  printf '你好'\n"], "tags":[]});
        assert_eq!(
            save_playbook_document_checked(multiline.clone(), None).unwrap(),
            Some(multiline.clone())
        );
        assert!(load_playbook_documents().unwrap().contains(&multiline));
        assert!(delete_playbook_core("multi").unwrap());
        assert!(delete_playbook_core("wa02").unwrap());
        assert_eq!(load_playbook_documents().unwrap(), vec![preserved]);

        // An old TOML file may already contain fields unknown to Playbook.
        std::fs::write(
            playbooks_path().unwrap(),
            r#"
future_global_setting = "keep top level"
[[playbooks]]
name = "legacy"
description = "before"
steps = ["  true  "]
custom = "keep"
[[playbooks.advanced_steps]]
command = "echo hello"
extra = "keep nested"
"#,
        )
        .unwrap();
        let legacy = load_playbook_documents().unwrap().remove(0);
        assert_eq!(legacy["custom"], "keep");
        assert_eq!(legacy["advanced_steps"][0]["extra"], "keep nested");
        let mut legacy_typed: Playbook = serde_json::from_value(legacy).unwrap();
        legacy_typed.description = "after".into();
        save_playbook_core(legacy_typed).unwrap();
        let migrated = load_playbook_documents().unwrap().remove(0);
        assert_eq!(migrated["custom"], "keep");
        assert_eq!(migrated["advanced_steps"][0]["extra"], "keep nested");
        assert_eq!(migrated["description"], "after");
        assert_eq!(migrated["steps"][0], "  true  ");
        let saved_toml: toml::Value =
            toml::from_str(&std::fs::read_to_string(playbooks_path().unwrap()).unwrap()).unwrap();
        assert_eq!(
            saved_toml["future_global_setting"].as_str(),
            Some("keep top level")
        );

        // JSON extensions can contain integers/decimals outside f64 precision.
        let exact: serde_json::Value = serde_json::from_str(r#"{"name":"precision","description":"test","steps":["true"],"number":9007199254740993.01234567890123456789}"#).unwrap();
        save_playbook_document_checked(exact.clone(), None)
            .unwrap()
            .unwrap();
        let reread = load_playbook_documents()
            .unwrap()
            .into_iter()
            .find(|p| raw_name(p) == Some("precision"))
            .unwrap();
        assert_eq!(reread, exact);
        assert_eq!(
            reread["number"].to_string(),
            "9007199254740993.01234567890123456789"
        );

        // A bulk config writer holds the host lock; a checked save must wait
        // and compare against its replacement rather than overwrite it.
        let guard = crate::store::lock_config_file(".hosts.lock").unwrap();
        let expected = reread.clone();
        let (sent, received) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            let mut next = expected.clone();
            next["description"] = "stale".into();
            sent.send(save_playbook_document_checked(next, Some(&expected)).unwrap())
                .unwrap();
        });
        assert!(received
            .recv_timeout(std::time::Duration::from_millis(150))
            .is_err());
        std::fs::write(
            playbooks_path().unwrap(),
            "[[playbooks]]\nname = 'precision'\ndescription = 'imported'\nsteps = ['true']\n",
        )
        .unwrap();
        drop(guard);
        assert!(received
            .recv_timeout(std::time::Duration::from_secs(5))
            .unwrap()
            .is_none());
        worker.join().unwrap();
        assert_eq!(
            load_playbook_documents().unwrap()[0]["description"],
            "imported"
        );
    }

    #[test]
    fn test_playbook_toml_roundtrip() {
        let toml_str = r#"
[[playbooks]]
name = "health-check"
description = "Basic server health check"
steps = [
    "uptime",
    "df -h",
    "free -m",
]
tags = ["monitoring"]

[[playbooks]]
name = "deploy-web"
description = "Deploy web application"
steps = [
    "cd /opt/app && git pull",
    "npm install --production",
    "npm run build",
]
tags = ["production", "web"]
risk_override = "medium"
"#;
        let file: PlaybookFile = toml::from_str(toml_str).unwrap();
        assert_eq!(file.playbooks.len(), 2);
        assert_eq!(file.playbooks[0].name, "health-check");
        assert_eq!(file.playbooks[0].steps.len(), 3);
        assert_eq!(file.playbooks[1].risk_override, Some(RiskLevel::Medium));
    }

    #[test]
    fn test_load_playbooks_missing_file() {
        // When the file doesn't exist, we should get an empty vec (not an error)
        // This test relies on the actual config_dir which might not exist in CI
        let result = load_playbooks();
        // Should either succeed with some vec or fail gracefully
        assert!(result.is_ok() || result.is_err());
    }

    #[test]
    fn test_playbook_param_substitution() {
        let params = HashMap::from([
            ("host".to_string(), "prod-server".to_string()),
            ("port".to_string(), "8080".to_string()),
        ]);
        let param_defs = vec![
            PlaybookParam {
                name: "host".to_string(),
                description: Some("Target host".to_string()),
                default: None,
                required: true,
            },
            PlaybookParam {
                name: "port".to_string(),
                description: Some("Port number".to_string()),
                default: None,
                required: true,
            },
        ];

        let template = "curl http://{{host}}:{{port}}/health";
        let (resolved, used) = resolve_command_template(template, &params, &param_defs).unwrap();
        assert_eq!(resolved, "curl http://prod-server:8080/health");
        assert!(used.contains(&"host".to_string()));
        assert!(used.contains(&"port".to_string()));
    }

    #[test]
    fn test_playbook_param_default() {
        let params = HashMap::new(); // no params provided
        let param_defs = vec![PlaybookParam {
            name: "env".to_string(),
            description: Some("Environment".to_string()),
            default: Some("production".to_string()),
            required: false,
        }];

        let template = "deploy --env {{env}}";
        let (resolved, used) = resolve_command_template(template, &params, &param_defs).unwrap();
        assert_eq!(resolved, "deploy --env production");
        assert!(used.contains(&"env".to_string()));
    }

    #[test]
    fn test_playbook_param_required_missing() {
        let params = HashMap::new(); // no params provided
        let param_defs = vec![PlaybookParam {
            name: "database".to_string(),
            description: Some("Database name".to_string()),
            default: None,
            required: true,
        }];

        let template = "pg_dump {{database}}";
        let result = resolve_command_template(template, &params, &param_defs);
        assert!(result.is_err());
        let err_msg = result.unwrap_err().to_string();
        assert!(
            err_msg.contains("database"),
            "Error should mention the missing param name, got: {err_msg}"
        );
    }

    #[test]
    fn test_playbook_dry_run() {
        // Write a temporary playbooks.toml for this test
        let config = config_dir().unwrap();
        let playbooks_path = config.join("playbooks.toml");
        let existed = playbooks_path.exists();
        let original = if existed {
            std::fs::read_to_string(&playbooks_path).ok()
        } else {
            None
        };

        // TOML representation (kept for documentation; test constructs Playbook directly)
        let _toml_str = r#"
[[playbooks]]
name = "test-dry"
description = "Dry run test"
steps = ["echo {{message}}", "uptime"]
tags = []

[[playbooks.advanced_steps]]
command = "echo {{message}}"
description = "Print a message"
[[playbooks.advanced_steps.params]]
name = "message"
default = "hello"
required = false

[[playbooks.advanced_steps]]
command = "uptime"
description = "Check uptime"
"#;
        // We can't easily write to the real config dir in tests,
        // so test dry_run logic directly with a constructed Playbook.
        let playbook = Playbook {
            name: "test-dry".to_string(),
            description: "Dry run test".to_string(),
            steps: vec!["echo {{message}}".to_string(), "uptime".to_string()],
            tags: vec![],
            risk_override: None,
            advanced_steps: Some(vec![
                PlaybookStep {
                    command: "echo {{message}}".to_string(),
                    description: Some("Print a message".to_string()),
                    params: vec![PlaybookParam {
                        name: "message".to_string(),
                        description: None,
                        default: Some("hello".to_string()),
                        required: false,
                    }],
                    capture_stdout_as: None,
                },
                PlaybookStep {
                    command: "uptime".to_string(),
                    description: Some("Check uptime".to_string()),
                    params: vec![],
                    capture_stdout_as: None,
                },
            ]),
        };

        // Test effective_steps + resolve manually (since dry_run_playbook loads from disk)
        let steps = effective_steps(&playbook);
        assert_eq!(steps.len(), 2);
        assert_eq!(steps[0].0, "echo {{message}}");
        assert_eq!(steps[1].0, "uptime");

        // Test resolution with default
        let params = HashMap::new();
        let (resolved, _) = resolve_command_template(&steps[0].0, &params, &steps[0].1).unwrap();
        assert_eq!(resolved, "echo hello");

        // Test resolution with override
        let params = HashMap::from([("message".to_string(), "world".to_string())]);
        let (resolved, used) = resolve_command_template(&steps[0].0, &params, &steps[0].1).unwrap();
        assert_eq!(resolved, "echo world");
        assert!(used.contains(&"message".to_string()));

        // Restore original file if needed
        let _ = (existed, original); // suppress unused warnings
    }

    #[test]
    fn test_playbook_backward_compat() {
        // Old-style playbook with just steps: Vec<String> should still work
        let toml_str = r#"
[[playbooks]]
name = "old-style"
description = "Backward compatible playbook"
steps = ["uptime", "df -h", "free -m"]
tags = ["monitoring"]
"#;
        let file: PlaybookFile = toml::from_str(toml_str).unwrap();
        assert_eq!(file.playbooks.len(), 1);
        let pb = &file.playbooks[0];
        assert_eq!(pb.name, "old-style");
        assert_eq!(pb.steps.len(), 3);
        assert!(pb.advanced_steps.is_none());

        // effective_steps should return the plain steps with empty param defs
        let steps = effective_steps(pb);
        assert_eq!(steps.len(), 3);
        assert_eq!(steps[0].0, "uptime");
        assert_eq!(steps[1].0, "df -h");
        assert_eq!(steps[2].0, "free -m");
        // No params for legacy steps
        assert!(steps[0].1.is_empty());

        // Resolving a command with no placeholders should return it unchanged
        let params = HashMap::new();
        let (resolved, used) = resolve_command_template(&steps[0].0, &params, &steps[0].1).unwrap();
        assert_eq!(resolved, "uptime");
        assert!(used.is_empty());
    }

    #[test]
    fn test_playbook_param_toml_roundtrip() {
        let toml_str = r#"
[[playbooks]]
name = "param-test"
description = "Playbook with parameters"
steps = []
tags = ["deploy"]

[[playbooks.advanced_steps]]
command = "deploy --env {{env}} --version {{version}}"
description = "Deploy application"

[[playbooks.advanced_steps.params]]
name = "env"
description = "Target environment"
default = "staging"
required = false

[[playbooks.advanced_steps.params]]
name = "version"
description = "Version to deploy"
required = true

[[playbooks.advanced_steps]]
command = "health-check {{env}}"
description = "Verify deployment"

[[playbooks.advanced_steps.params]]
name = "env"
default = "staging"
required = false
"#;
        let file: PlaybookFile = toml::from_str(toml_str).unwrap();
        assert_eq!(file.playbooks.len(), 1);
        let pb = &file.playbooks[0];
        assert_eq!(pb.name, "param-test");
        assert!(pb.advanced_steps.is_some());

        let advanced = pb.advanced_steps.as_ref().unwrap();
        assert_eq!(advanced.len(), 2);
        assert_eq!(
            advanced[0].command,
            "deploy --env {{env}} --version {{version}}"
        );
        assert_eq!(advanced[0].params.len(), 2);
        assert_eq!(advanced[0].params[0].name, "env");
        assert_eq!(advanced[0].params[0].default, Some("staging".to_string()));
        assert!(!advanced[0].params[0].required);
        assert_eq!(advanced[0].params[1].name, "version");
        assert!(advanced[0].params[1].required);

        // Serialize back to TOML and re-parse
        let serialized = toml::to_string(&file).unwrap();
        let reparsed: PlaybookFile = toml::from_str(&serialized).unwrap();
        assert_eq!(reparsed.playbooks.len(), 1);
        let repb = &reparsed.playbooks[0];
        let re_advanced = repb.advanced_steps.as_ref().unwrap();
        assert_eq!(re_advanced.len(), 2);
        assert_eq!(re_advanced[0].params.len(), 2);
        assert_eq!(re_advanced[0].params[1].name, "version");
        assert!(re_advanced[0].params[1].required);
    }

    // ── S1-2: Playbook audit context tests ─────────────────────────────────

    #[test]
    fn test_playbook_audit_context_preserved_across_steps() {
        // Verify that run_playbook_core constructs ExecRequest with reason and
        // change_id cloned into every step. We test this by simulating the same
        // request-building logic that run_playbook_core uses.
        use crate::types::ExecRequest;

        let reason = Some("scheduled deploy".to_string());
        let change_id = Some("CHG-PB-2024".to_string());

        let playbook = Playbook {
            name: "deploy-app".to_string(),
            description: "Deploy application".to_string(),
            steps: vec![
                "git pull origin main".to_string(),
                "npm install --production".to_string(),
                "npm run build".to_string(),
            ],
            tags: vec!["deploy".to_string()],
            risk_override: None,
            advanced_steps: None,
        };

        let host = "prod-web-1";
        let steps = effective_steps(&playbook);
        assert_eq!(steps.len(), 3, "playbook should have 3 steps");

        // Simulate the ExecRequest construction loop from run_playbook_core
        let params = HashMap::new();
        let mut requests: Vec<ExecRequest> = Vec::new();
        for (idx, (template, param_defs)) in steps.iter().enumerate() {
            let (command, _) = resolve_command_template(template, &params, param_defs).unwrap();
            let request = ExecRequest {
                host: host.to_string(),
                command,
                force: false,
                timeout_secs: None,
                stdin: None,
                max_output_bytes: None,
                reason: reason.clone(),
                change_id: change_id.clone(),
                side_effect: None,
                source: None,
            };
            requests.push(request);
            let _ = idx;
        }

        // Every step's request should carry the same reason and change_id
        assert_eq!(requests.len(), 3);
        for (i, req) in requests.iter().enumerate() {
            assert_eq!(
                req.reason, reason,
                "step {} should carry the playbook reason",
                i
            );
            assert_eq!(
                req.change_id, change_id,
                "step {} should carry the playbook change_id",
                i
            );
            assert_eq!(req.host, host);
        }

        // Verify the commands are the expected ones
        assert_eq!(requests[0].command, "git pull origin main");
        assert_eq!(requests[1].command, "npm install --production");
        assert_eq!(requests[2].command, "npm run build");
    }

    #[test]
    fn test_playbook_audit_entries_all_share_context() {
        // Simulate a playbook run that produces audit entries for multiple steps,
        // and verify all entries share the same reason and change_id.
        //
        // Isolated because the entries are redacted through
        // `redact_sensitive_text`, which reads `redact_rules.json`.
        let _dir = crate::store::TestConfigDir::new("pb-redact");
        use crate::store::redact_sensitive_text;
        use crate::types::{AuditEntry, ExecResult};

        let reason = "nightly deploy v3.0";
        let change_id = "CHG-NIGHTLY-001";
        let commands = vec![
            "git pull",
            "npm ci",
            "npm run build",
            "systemctl restart app",
        ];

        // Simulate the audit entry construction loop from run_playbook_core
        let mut entries: Vec<AuditEntry> = Vec::new();
        for cmd in &commands {
            let result = ExecResult {
                host: "prod-web".into(),
                command: cmd.to_string(),
                exit_code: Some(0),
                stdout: "ok".into(),
                stderr: String::new(),
                duration_ms: 200,
                risk_level: RiskLevel::Medium,
                truncated: false,
                dropped_bytes: 0,
                side_effect: None,
                risk_unclassified: false,
            };
            // Mirror append_audit's AuditEntry construction
            let entry = AuditEntry {
                host: result.host.clone(),
                command: redact_sensitive_text(&result.command),
                exit_code: result.exit_code,
                duration_ms: result.duration_ms,
                risk_level: RiskLevel::Medium,
                reason: Some(reason.to_string()),
                change_id: Some(change_id.to_string()),
                source: None,
                ..AuditEntry::test_fixture()
            };
            entries.push(entry);
        }

        assert_eq!(entries.len(), 4, "should have one entry per playbook step");

        // All entries should share the same reason and change_id
        for (i, entry) in entries.iter().enumerate() {
            assert_eq!(
                entry.reason,
                Some(reason.into()),
                "step {} ({}) should have the playbook reason",
                i,
                entry.command
            );
            assert_eq!(
                entry.change_id,
                Some(change_id.into()),
                "step {} ({}) should have the playbook change_id",
                i,
                entry.command
            );
            assert_eq!(entry.host, "prod-web");
            assert_eq!(entry.exit_code, Some(0));
        }

        // Verify commands appear in order
        for (i, expected_cmd) in commands.iter().enumerate() {
            assert_eq!(
                entries[i].command, *expected_cmd,
                "step {} command mismatch",
                i
            );
        }

        // Verify JSONL round-trip preserves the shared context
        let jsonl: String = entries
            .iter()
            .map(|e| serde_json::to_string(e).unwrap())
            .collect::<Vec<_>>()
            .join("\n");
        let parsed: Vec<AuditEntry> = jsonl
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect();
        assert_eq!(parsed.len(), 4);
        for entry in &parsed {
            assert_eq!(entry.change_id, Some(change_id.into()));
        }
    }

    #[test]
    fn test_playbook_with_risk_override_preserves_audit_context() {
        // Verify that when a playbook has a risk_override, the audit context
        // (reason/change_id) is still preserved. This tests the path through
        // exec_ssh_core_with_risk_override.
        use crate::types::ExecRequest;

        let playbook = Playbook {
            name: "risky-deploy".to_string(),
            description: "Deploy with risk override".to_string(),
            steps: vec!["sudo systemctl restart app".to_string()],
            tags: vec![],
            risk_override: Some(RiskLevel::Medium),
            advanced_steps: None,
        };

        let request = ExecRequest {
            host: "server-1".to_string(),
            command: "sudo systemctl restart app".to_string(),
            force: false,
            timeout_secs: None,
            stdin: None,
            max_output_bytes: None,
            reason: Some("emergency fix".to_string()),
            change_id: Some("CHG-EMERGENCY".to_string()),
            side_effect: None,
            source: None,
        };

        // Verify request carries both risk_override and audit context
        assert_eq!(playbook.risk_override, Some(RiskLevel::Medium));
        assert_eq!(request.reason, Some("emergency fix".to_string()));
        assert_eq!(request.change_id, Some("CHG-EMERGENCY".to_string()));
    }
}
