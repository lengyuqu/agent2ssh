//! Built-in configuration templates shared with the desktop frontend.
//!
//! The definitions live in `src/lib/config-templates.json` and are compiled
//! into this crate with `include_str!`, so the TypeScript panel and the daemon
//! `/config/templates` routes read the exact same three templates.
use anyhow::{anyhow, Result};
use serde::{Deserialize, Serialize};

const TEMPLATES_JSON: &str = include_str!("../../src/lib/config-templates.json");

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ConfigTemplate {
    pub id: String,
    pub name: String,
    pub description: String,
    #[serde(rename = "policyToml")]
    pub policy_toml: String,
    #[serde(rename = "limitsToml")]
    pub limits_toml: String,
}

/// One template as listed by `GET /config/templates`: the files it will
/// overwrite, never the file contents.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ConfigTemplateInfo {
    pub id: String,
    pub name: String,
    pub description: String,
    pub files: Vec<String>,
}

/// The files a template writes. Intentionally fixed: a template only ever
/// touches `policy.toml` and `execution_limits.toml`.
pub const TEMPLATE_FILES: [&str; 2] = ["policy.toml", "execution_limits.toml"];

pub fn templates() -> Vec<ConfigTemplate> {
    serde_json::from_str(TEMPLATES_JSON).expect("embedded config templates must be valid JSON")
}

pub fn template_infos() -> Vec<ConfigTemplateInfo> {
    templates()
        .into_iter()
        .map(|template| ConfigTemplateInfo {
            id: template.id,
            name: template.name,
            description: template.description,
            files: TEMPLATE_FILES
                .iter()
                .map(|name| (*name).to_string())
                .collect(),
        })
        .collect()
}

pub fn find_template(id: &str) -> Result<ConfigTemplate> {
    templates()
        .into_iter()
        .find(|template| template.id == id)
        .ok_or_else(|| {
            anyhow!(
                "unknown config template '{id}'; expected one of: baseline, development, production"
            )
        })
}

/// The `(file name, content)` pairs `apply_config_template` writes for a
/// template. Only `policy.toml` and `execution_limits.toml` are ever included.
pub fn template_files(template: &ConfigTemplate) -> Vec<(String, String)> {
    vec![
        ("policy.toml".to_string(), template.policy_toml.clone()),
        (
            "execution_limits.toml".to_string(),
            template.limits_toml.clone(),
        ),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_json_lists_the_three_builtin_templates() {
        let loaded = templates();
        let ids: Vec<&str> = loaded.iter().map(|template| template.id.as_str()).collect();
        assert_eq!(ids, ["baseline", "development", "production"]);
        for template in loaded {
            assert!(!template.name.is_empty());
            assert!(!template.description.is_empty());
            assert!(toml::from_str::<toml::Value>(&template.policy_toml).is_ok());
            assert!(toml::from_str::<toml::Value>(&template.limits_toml).is_ok());
        }
    }

    #[test]
    fn template_info_names_only_the_two_overwritten_files() {
        for info in template_infos() {
            assert_eq!(info.files, ["policy.toml", "execution_limits.toml"]);
        }
        assert!(find_template("development").is_ok());
        assert!(find_template("unknown").is_err());
    }

    #[test]
    fn template_files_never_leave_the_two_file_scope() {
        let template = find_template("production").unwrap();
        let files = template_files(&template);
        assert_eq!(files.len(), 2);
        assert!(files
            .iter()
            .all(|(name, _)| TEMPLATE_FILES.contains(&name.as_str())));
    }
}
