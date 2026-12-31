use std::{collections::BTreeMap, fs, path::Path};

use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use uuid::Uuid;

use crate::{
    host_context::identity::{self, HostMarks, Publication},
    privilege_contract::{CredentialStateV1, HostPrivilegeStateV1},
    secrets::{self, HostSuStore, SecretRef},
    store_commit::sha256_bytes,
    types::{AppConfig, HostProfile},
};

use super::{config_path, migrate_config, normalize_config, password_clear};

mod use_binding;
pub use use_binding::{HostCredentialBinding, HostCredentialError};

/// The disk-only form of HostProfile.su_password. A clear retains a non-secret
/// revision so a window from before a replace-and-clear cannot save over it.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SuRecord {
    revision: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    credential: Option<SuBinding>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct SuBinding {
    reference: String,
    endpoint: String,
}

impl SuRecord {
    pub(crate) fn reference(&self) -> Option<&str> {
        self.credential
            .as_ref()
            .map(|binding| binding.reference.as_str())
    }
}

type Records = BTreeMap<String, SuRecord>;

pub(crate) struct DiskConfig {
    pub(crate) config: AppConfig,
    pub(crate) marks: HostMarks,
    su_passwords: Records,
    pub(crate) password_clears: password_clear::Records,
}

pub(crate) fn su_records(value: &Value) -> Result<Records> {
    let mut records = BTreeMap::new();
    for host in value
        .get("hosts")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let Some(field) = host.get("su_password") else {
            continue;
        };
        let name = host
            .get("name")
            .and_then(Value::as_str)
            .context("su credential reference has no host alias")?;
        let record: SuRecord = serde_json::from_value(field.clone())
            .map_err(|_| anyhow::anyhow!("invalid su credential record"))?;
        if record.credential.as_ref().is_some_and(|binding| {
            !matches!(
                secrets::parse_secret_ref(&binding.reference),
                Some(SecretRef::Tagged(_))
            ) || binding.endpoint.len() != 64
                || !binding
                    .endpoint
                    .bytes()
                    .all(|byte| byte.is_ascii_hexdigit())
        }) || records.insert(name.to_owned(), record).is_some()
        {
            bail!("invalid su credential reference");
        }
    }
    Ok(records)
}

pub(crate) fn parse_disk_config(raw: &[u8]) -> Result<DiskConfig> {
    let mut value: Value = serde_json::from_slice(raw).context("failed to parse hosts config")?;
    let marks = HostMarks::read(&value);
    let su_passwords = su_records(&value)?;
    let password_clears = password_clear::Records::read(&value);
    if !su_passwords.is_empty() {
        if let Some(hosts) = value.get_mut("hosts").and_then(Value::as_array_mut) {
            for host in hosts.iter_mut().filter_map(Value::as_object_mut) {
                host.remove("su_password");
            }
        }
    }
    let config = serde_json::from_value(value).context("failed to parse hosts config")?;
    Ok(DiskConfig {
        config: normalize_config(migrate_config(config)),
        marks,
        su_passwords,
        password_clears,
    })
}

pub(crate) fn read_disk_config(path: &Path) -> Result<DiskConfig> {
    parse_disk_config(&fs::read(path).context("failed to read hosts config")?)
}

pub(crate) fn read_for_save(path: &Path) -> Result<DiskConfig> {
    match fs::read(path) {
        Ok(raw) => parse_disk_config(&raw),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(DiskConfig {
            config: AppConfig::default(),
            marks: HostMarks::default(),
            su_passwords: Records::new(),
            password_clears: password_clear::Records::default(),
        }),
        Err(error) => Err(error).context("failed to read hosts config"),
    }
}

pub(crate) fn unresolved_config() -> Result<AppConfig> {
    Ok(read_disk_config(&config_path()?)?.config)
}

fn endpoint(host: &HostProfile) -> Result<String> {
    Ok(sha256_bytes(&serde_json::to_vec(&(
        &host.host,
        crate::embedded_ssh::resolved_username(host),
        host.port.unwrap_or(22),
    ))?))
}

fn tagged(value: Option<&str>) -> Option<&str> {
    match secrets::parse_secret_ref(value?) {
        Some(SecretRef::Tagged(tag)) => Some(tag),
        _ => None,
    }
}

fn revision(host: &HostProfile, record: Option<&SuRecord>) -> Result<String> {
    Ok(sha256_bytes(&serde_json::to_vec(&(
        host.clone().redacted_for_transport(),
        endpoint(host)?,
        tagged(host.password.as_deref()),
        tagged(host.passphrase.as_deref()),
        record,
    ))?))
}

pub(crate) fn state(name: &str) -> Result<Option<HostPrivilegeStateV1>> {
    let disk = read_for_save(&config_path()?)?;
    let Some(host) = disk.config.hosts.iter().find(|host| host.name == name) else {
        return Ok(None);
    };
    let record = disk.su_passwords.get(name);
    let revision = revision(host, record)?;
    let su_password = match record.and_then(|record| record.credential.as_ref()) {
        None if secrets::secret_exists(&secrets::host_su_account(name)) => {
            CredentialStateV1::Unavailable
        }
        None => CredentialStateV1::NotConfigured,
        Some(binding)
            if binding.endpoint == endpoint(host)?
                && secrets::host_su_available(
                    name,
                    &binding.reference,
                    disk.config.secrets_generation,
                ) =>
        {
            CredentialStateV1::Configured
        }
        Some(_) => CredentialStateV1::Unavailable,
    };
    Ok(Some(HostPrivilegeStateV1 {
        host: name.to_owned(),
        revision,
        su_password,
    }))
}

pub(crate) enum SuChange<'a> {
    Keep,
    Clear,
    Replace(&'a str),
    // The incoming profile holds the new login value. Stage it through the
    // paired writer only while the previous account matches this reference.
    GuardedLoginWrite(Option<&'a str>),
}

pub(crate) struct SuEdit<'a> {
    pub(crate) original_name: Option<&'a str>,
    pub(crate) name: &'a str,
    pub(crate) change: SuChange<'a>,
}

impl DiskConfig {
    /// Preserve explicit clears and check the endpoint of saved references.
    /// The caller still checks the credential generation and slot tag.
    pub(crate) fn portable_su_reference(&self, host: &HostProfile) -> Result<Option<Option<&str>>> {
        let Some(record) = self.su_passwords.get(&host.name) else {
            return Ok(None);
        };
        match record.credential.as_ref() {
            Some(binding) if binding.endpoint == endpoint(host)? => {
                Ok(Some(Some(&binding.reference)))
            }
            Some(_) => bail!("the su credential belongs to a different endpoint"),
            None => Ok(Some(None)),
        }
    }

    /// Build only the disk-only record. Synchronization must never call the
    /// ordinary credential-use path or the host writer to stage a su change.
    pub(crate) fn portable_su_record(
        host: &HostProfile,
        reference: Option<String>,
    ) -> Result<Value> {
        let credential = reference
            .map(|reference| -> Result<SuBinding> {
                if !matches!(
                    secrets::parse_secret_ref(&reference),
                    Some(SecretRef::Tagged(_))
                ) {
                    bail!("invalid staged su credential reference");
                }
                Ok(SuBinding {
                    reference,
                    endpoint: endpoint(host)?,
                })
            })
            .transpose()?;
        Ok(serde_json::to_value(SuRecord {
            revision: Uuid::new_v4(),
            credential,
        })?)
    }

    /// Check before the legacy delete path cleans up login credentials.
    pub(crate) fn require_removable_su(&self, name: &str) -> Result<()> {
        let referenced = self
            .su_passwords
            .get(name)
            .and_then(SuRecord::reference)
            .is_some();
        if secrets::is_initialized()
            && (referenced || secrets::secret_exists(&secrets::host_su_account(name)))
            && !secrets::try_unlock_from_env()
        {
            bail!("unlock the credential store before deleting the host's saved su password");
        }
        Ok(())
    }

    pub(super) fn prepare_su(
        &mut self,
        config: &AppConfig,
        edit: Option<SuEdit<'_>>,
    ) -> Result<Option<HostSuStore>> {
        let mut writer = None;
        let mut changed = false;
        if let Some(SuEdit {
            original_name,
            name,
            change,
        }) = edit
        {
            let previous_name = original_name.unwrap_or(name);
            let mut record = self.su_passwords.remove(previous_name);
            match change {
                SuChange::Keep if previous_name != name => {
                    if let Some(binding) = record
                        .as_mut()
                        .and_then(|record| record.credential.as_mut())
                    {
                        let store = writer.insert(HostSuStore::open(false)?);
                        binding.reference =
                            store.rename(previous_name, name, &binding.reference)?;
                        changed = true;
                    }
                }
                SuChange::Keep => {}
                SuChange::GuardedLoginWrite(expected) => {
                    let store = writer.insert(HostSuStore::open(true)?);
                    store.check_login_before_write(
                        name,
                        expected,
                        self.config.secrets_generation,
                    )?;
                    changed = true;
                }
                SuChange::Clear => {
                    if secrets::is_initialized()
                        && (record.as_ref().and_then(SuRecord::reference).is_some()
                            || secrets::secret_exists(&secrets::host_su_account(previous_name)))
                    {
                        changed = writer
                            .insert(HostSuStore::open(false)?)
                            .remove(previous_name);
                    }
                    record = Some(SuRecord {
                        revision: Uuid::new_v4(),
                        credential: None,
                    });
                }
                SuChange::Replace(value) => {
                    let host = config
                        .hosts
                        .iter()
                        .find(|host| host.name == name)
                        .context("host missing from su credential save")?;
                    let store = writer.insert(HostSuStore::open(true)?);
                    let reference = store.replace(name, value)?;
                    if previous_name != name {
                        store.remove(previous_name);
                    }
                    record = Some(SuRecord {
                        revision: Uuid::new_v4(),
                        credential: Some(SuBinding {
                            reference,
                            endpoint: endpoint(host)?,
                        }),
                    });
                    changed = true;
                }
            }
            if let Some(record) = record {
                self.su_passwords.insert(name.to_owned(), record);
            }
        }
        for removed in self
            .config
            .hosts
            .iter()
            .filter(|old| !config.hosts.iter().any(|host| host.name == old.name))
        {
            let name = &removed.name;
            let referenced = self
                .su_passwords
                .remove(name)
                .and_then(|record| record.credential)
                .is_some();
            if secrets::is_initialized()
                && (referenced || secrets::secret_exists(&secrets::host_su_account(name)))
            {
                if writer.is_none() {
                    writer = Some(HostSuStore::open(false)?);
                }
                changed |= writer.as_mut().expect("su store prepared").remove(name);
            }
        }
        if changed {
            Ok(writer)
        } else {
            Ok(None)
        }
    }

    pub(super) fn encode(
        &self,
        config: &AppConfig,
        binding: &Publication,
        clear: Option<password_clear::Edit<'_>>,
    ) -> Result<String> {
        let mut value = serde_json::to_value(config)?;
        let hosts = value
            .get_mut("hosts")
            .and_then(Value::as_array_mut)
            .context("missing serialized host profiles")?;
        for (host, profile) in hosts.iter_mut().zip(&config.hosts) {
            if let Some(record) = self.su_passwords.get(&profile.name) {
                host["su_password"] = serde_json::to_value(record)?;
            }
        }
        identity::write_marks(&mut value, &binding.marks)?;
        self.password_clears
            .encode(&mut value, config, binding, clear);
        Ok(serde_json::to_string_pretty(&value)?)
    }
}

pub(crate) fn require_removable_su(name: &str) -> Result<()> {
    read_for_save(&config_path()?)?.require_removable_su(name)
}
