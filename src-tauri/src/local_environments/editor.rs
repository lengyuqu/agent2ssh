//! Profile-local configuration editing for the bundled desktop CLI.

use anyhow::Context;
use serde::{Deserialize, Serialize};
use std::{fs, io::ErrorKind, path::Path};
use toml_edit::{value, ArrayOfTables, DocumentMut, Item, Table};

use super::{validate, RawEnvironment, ENVIRONMENTS_FILE};
use crate::{store, store_commit::sha256_bytes};

const EDITOR_LOCK: &str = ".environments.lock";
const KNOWN_FIELDS: &[&str] = &[
    "id",
    "description",
    "base",
    "distro",
    "cwd",
    "prelude",
    "env",
];

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    Snapshot,
    Save {
        expected_revision: String,
        original_id: Option<String>,
        definition: RawEnvironment,
    },
    Delete {
        expected_revision: String,
        id: String,
    },
}

#[derive(Serialize)]
pub struct Snapshot {
    revision: String,
    definitions: Vec<RawEnvironment>,
    diagnostic: Option<String>,
}

#[derive(Debug, thiserror::Error)]
pub enum EditError {
    #[error("the configured profile no longer matches the local profile shown in the editor")]
    ProfileChanged,
    #[error("environments.toml changed since it was read; refresh before editing")]
    Conflict,
    #[error("{0}")]
    Invalid(String),
    #[error("{0}")]
    Definition(String),
    #[error(transparent)]
    File(#[from] anyhow::Error),
}

impl EditError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::ProfileChanged => "profile_changed",
            Self::Conflict => "conflict",
            Self::Invalid(_) | Self::Definition(_) => "invalid",
            Self::File(_) => "file_error",
        }
    }
}

fn read(path: &Path) -> anyhow::Result<Option<String>> {
    match fs::read_to_string(path) {
        Ok(text) => Ok(Some(text)),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error).context("could not read environments.toml"),
    }
}

fn revision(text: Option<&str>) -> String {
    match text {
        Some(text) => sha256_bytes(text.as_bytes()),
        None => "missing".into(),
    }
}

fn parse(text: &str) -> Result<DocumentMut, EditError> {
    text.parse::<DocumentMut>()
        .map_err(|error| EditError::Invalid(format!("could not parse environments.toml: {error}")))
}

fn snapshot(text: Option<&str>) -> Result<Snapshot, EditError> {
    let parsed: toml::Table = text.unwrap_or_default().parse().map_err(|error| {
        EditError::Invalid(format!("could not parse environments.toml: {error}"))
    })?;
    let mut definitions = Vec::new();
    if let Some(environments) = parsed.get("environment") {
        let rows = environments
            .as_array()
            .ok_or_else(|| EditError::Invalid("environment must be an array of tables".into()))?;
        for (index, row) in rows.iter().enumerate() {
            let mut fields = row.as_table().cloned().ok_or_else(|| {
                EditError::Invalid(format!("environment row {} must be a table", index + 1))
            })?;
            fields.retain(|key, _| KNOWN_FIELDS.contains(&key));
            let definition = toml::Value::Table(fields).try_into().map_err(|_| {
                EditError::Invalid(format!(
                    "environment row {} has missing or wrongly typed fields",
                    index + 1
                ))
            })?;
            definitions.push(definition);
        }
    }
    Ok(Snapshot {
        revision: revision(text),
        definitions,
        diagnostic: super::EnvironmentRegistry::parse(text.unwrap_or_default()).load_error()
            .map(|_| "The runtime could not load this file. See the execution environment catalog for its diagnostic.".into()),
    })
}

fn tables(document: &mut DocumentMut) -> Result<ArrayOfTables, EditError> {
    let Some(item) = document.remove("environment") else {
        return Ok(ArrayOfTables::new());
    };
    if item.as_array().is_some_and(|array| array.is_empty()) {
        return Ok(ArrayOfTables::new());
    }
    item.into_array_of_tables()
        .map_err(|_| EditError::Invalid("environment must be an array of tables".into()))
}

fn find(tables: &ArrayOfTables, id: &str) -> Result<Option<usize>, EditError> {
    let mut indexes = tables.iter().enumerate().filter_map(|(index, table)| {
        (table.get("id").and_then(Item::as_str) == Some(id)).then_some(index)
    });
    let found = indexes.next();
    if indexes.next().is_some() {
        return Err(EditError::Invalid(format!(
            "environment '{id}' has duplicate definitions; disambiguate the entries in environments.toml"
        )));
    }
    Ok(found)
}

fn update(table: &mut Table, definition: RawEnvironment) {
    let RawEnvironment {
        id,
        description,
        base,
        distro,
        cwd,
        prelude,
        env,
    } = definition;
    for (key, content) in [
        ("id", Some(id)),
        ("description", description),
        ("base", base),
        ("distro", distro),
        ("cwd", cwd),
        ("prelude", prelude),
    ] {
        match content {
            Some(content) if table.get(key).and_then(Item::as_str) != Some(content.as_str()) => {
                table.insert(key, value(content));
            }
            Some(_) => {}
            None => {
                table.remove(key);
            }
        }
    }
    if env.is_empty() {
        table.remove("env");
    } else {
        if table.get("env").and_then(Item::as_table_like).is_none() {
            table.insert("env", Item::Table(Table::new()));
        }
        let variables = table["env"]
            .as_table_like_mut()
            .expect("env table is initialized");
        let removed: Vec<_> = variables
            .iter()
            .filter(|(name, _)| !env.contains_key(*name))
            .map(|(name, _)| name.to_owned())
            .collect();
        for name in removed {
            variables.remove(&name);
        }
        for (name, content) in env {
            if variables.get(&name).and_then(Item::as_str) != Some(content.as_str()) {
                variables.insert(&name, value(content));
            }
        }
    }
}

pub fn edit(expected_config: &Path, request: Request) -> Result<Snapshot, EditError> {
    let config = store::config_dir()?
        .canonicalize()
        .context("could not resolve the local configuration directory")?;
    if !expected_config.is_absolute() || config != expected_config {
        return Err(EditError::ProfileChanged);
    }
    edit_file(&config, request, None, false)
}

/// The peer can supply new values or refer to existing fields by name. Values
/// already on the service are only read under the same edit/revision lock.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RemoteEdit {
    pub request: Request,
    #[serde(default)]
    retain_env: Vec<String>,
    #[serde(default)]
    retain_prelude: bool,
}

#[derive(Serialize)]
pub struct RemoteSnapshot {
    revision: String,
    definitions: Vec<RemoteDefinition>,
    diagnostic: Option<String>,
}

#[derive(Serialize)]
pub struct RemoteDefinition {
    #[serde(flatten)]
    definition: RawEnvironment,
    env_names: Vec<String>,
    has_prelude: bool,
}

impl From<Snapshot> for RemoteSnapshot {
    fn from(snapshot: Snapshot) -> Self {
        Self {
            revision: snapshot.revision,
            diagnostic: snapshot.diagnostic,
            definitions: snapshot
                .definitions
                .into_iter()
                .map(|mut definition| {
                    let env_names = definition.env.keys().cloned().collect();
                    definition.env.clear();
                    let has_prelude = definition.prelude.take().is_some();
                    RemoteDefinition {
                        definition,
                        env_names,
                        has_prelude,
                    }
                })
                .collect(),
        }
    }
}

pub fn edit_remote(edit: Option<RemoteEdit>, preview: bool) -> Result<RemoteSnapshot, EditError> {
    let config = store::config_dir()?
        .canonicalize()
        .context("could not resolve the configuration directory")?;
    let (request, protected) = match edit {
        Some(RemoteEdit {
            request,
            retain_env,
            retain_prelude,
        }) => (request, Some((retain_env, retain_prelude))),
        None => (Request::Snapshot, None),
    };
    edit_file(&config, request, protected, preview).map(RemoteSnapshot::from)
}

fn edit_file(
    config: &Path,
    request: Request,
    protected: Option<(Vec<String>, bool)>,
    preview: bool,
) -> Result<Snapshot, EditError> {
    let path = config.join(ENVIRONMENTS_FILE);
    if matches!(request, Request::Snapshot) {
        let text = read(&path)?;
        return snapshot(text.as_deref());
    }
    let _guard = store::lock_config_file(EDITOR_LOCK)?;
    let before = read(&path)?;
    let expected = match &request {
        Request::Save {
            expected_revision, ..
        }
        | Request::Delete {
            expected_revision, ..
        } => expected_revision,
        Request::Snapshot => unreachable!(),
    };
    if &revision(before.as_deref()) != expected {
        return Err(EditError::Conflict);
    }
    let mut document = parse(before.as_deref().unwrap_or_default())?;
    let mut rows = tables(&mut document)?;
    match request {
        Request::Save {
            original_id,
            mut definition,
            ..
        } => {
            // Use the execution registry's validator on the proposed fields.
            // Future metadata is left untouched and the runtime's existing
            // unknown-field diagnostic is preserved.
            let edited_id = definition.id.clone();
            let destination = find(&rows, &edited_id)?;
            let origin = match original_id {
                Some(id) => Some(find(&rows, &id)?.ok_or(EditError::Conflict)?),
                None => None,
            };
            if let Some((names, retain_prelude)) = protected {
                let original = origin.and_then(|index| rows.get(index));
                for name in names {
                    let existing = original
                        .and_then(|table| table.get("env"))
                        .and_then(Item::as_table_like)
                        .and_then(|env| env.get(&name))
                        .and_then(Item::as_str)
                        .ok_or(EditError::Conflict)?;
                    if definition.env.insert(name, existing.to_owned()).is_some() {
                        return Err(EditError::Invalid(
                            "Cannot set and retain the same variable".into(),
                        ));
                    }
                }
                if retain_prelude {
                    if definition.prelude.is_some() {
                        return Err(EditError::Invalid(
                            "Cannot set and retain the prelude".into(),
                        ));
                    }
                    definition.prelude = Some(
                        original
                            .and_then(|table| table.get("prelude"))
                            .and_then(Item::as_str)
                            .ok_or(EditError::Conflict)?
                            .to_owned(),
                    );
                }
            }
            validate(definition.clone()).map_err(EditError::Definition)?;
            if destination.is_some() && destination != origin {
                return Err(EditError::Invalid(format!(
                    "environment '{edited_id}' already exists"
                )));
            }
            if let Some(index) = origin {
                update(
                    rows.get_mut(index).expect("index came from these rows"),
                    definition,
                );
            } else {
                let mut table = Table::new();
                update(&mut table, definition);
                rows.push(table);
            }
        }
        Request::Delete { id, .. } => {
            let index = find(&rows, &id)?.ok_or(EditError::Conflict)?;
            rows.remove(index);
        }
        Request::Snapshot => unreachable!(),
    }
    if !rows.is_empty() {
        document.insert("environment", Item::ArrayOfTables(rows));
    }
    let after = document.to_string();
    let result = snapshot(Some(&after))?;
    // Also catch editors that do not acquire our advisory lock when they
    // finish a write while we validate and render the replacement.
    if read(&path)? != before {
        return Err(EditError::Conflict);
    }
    if !preview && before.as_deref() != Some(after.as_str()) {
        store::write_private_text(&path, &after)?;
    }
    Ok(result)
}
