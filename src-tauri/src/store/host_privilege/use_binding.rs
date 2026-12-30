use std::{
    fs,
    io::Read,
    path::{Path, PathBuf},
    time::SystemTime,
};

use tokio::time::Instant;

use crate::{
    privilege_contract::{CredentialStateV1, SaveTargetV1},
    secrets,
};

use super::super::{save_config_with_su_unlocked, store_write_lock};
use super::{config_path, endpoint, parse_disk_config, revision, DiskConfig, SuChange, SuEdit};
use crate::types::HostProfile;

#[derive(Clone, PartialEq, Eq)]
pub struct HostCredentialBinding {
    host: String,
    login_account: String,
    revision: String,
    editor_revision: String,
    config_file: PathBuf,
    config_stamp: ConfigStamp,
}

/// AUTH-05 already ties saved credentials to their per-entry content tags.
/// The file identity also invalidates a binding to an otherwise identical host
/// removed and recreated without any credential between the two writes.
#[derive(Clone, PartialEq, Eq, serde::Serialize)]
struct ConfigStamp {
    modified: SystemTime,
    length: u64,
    #[cfg(unix)]
    identity: (u64, u64, i64, i64),
    #[cfg(windows)]
    created: u64,
}

impl ConfigStamp {
    fn new(file: &fs::File) -> std::io::Result<Self> {
        #[cfg(unix)]
        use std::os::unix::fs::MetadataExt;
        #[cfg(windows)]
        use std::os::windows::fs::MetadataExt;

        let metadata = file.metadata()?;
        Ok(Self {
            modified: metadata.modified()?,
            length: metadata.len(),
            #[cfg(unix)]
            identity: (
                metadata.dev(),
                metadata.ino(),
                metadata.ctime(),
                metadata.ctime_nsec(),
            ),
            #[cfg(windows)]
            created: metadata.creation_time(),
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum HostCredentialError {
    #[error("host credential binding is stale")]
    Stale,
    #[error("host credential is not configured")]
    Missing,
    #[error("host credential is unavailable")]
    Unavailable,
}

use HostCredentialError as Error;

fn read_current(path: &Path) -> Result<(DiskConfig, ConfigStamp), Error> {
    let mut file = fs::File::open(path).map_err(|error| match error.kind() {
        std::io::ErrorKind::NotFound => Error::Stale,
        _ => Error::Unavailable,
    })?;
    let stamp = ConfigStamp::new(&file).map_err(|_| Error::Unavailable)?;
    let mut raw = zeroize::Zeroizing::new(Vec::new());
    file.read_to_end(&mut raw).map_err(|_| Error::Unavailable)?;
    if ConfigStamp::new(&file).map_err(|_| Error::Unavailable)? != stamp {
        return Err(Error::Stale);
    }
    let disk = parse_disk_config(&raw).map_err(|_| Error::Unavailable)?;
    Ok((disk, stamp))
}

impl HostCredentialBinding {
    /// Capture beside canonical host/route resolution on the trusted server,
    /// before opening the task channel or the user terminal.
    pub fn capture(host: &str, login_account: &str) -> Result<Self, Error> {
        let (_, binding) = Self::snapshot(host)?;
        if binding.login_account != login_account {
            return Err(Error::Stale);
        }
        Ok(binding)
    }

    /// Resolve public routing and credential revisions from the same snapshot.
    pub fn snapshot(host: &str) -> Result<(HostProfile, Self), Error> {
        let _guard = store_write_lock().map_err(|_| Error::Unavailable)?;
        let config_file = config_path().map_err(|_| Error::Unavailable)?;
        let (disk, config_stamp) = read_current(&config_file)?;
        let profile = profile(&disk, host)?;
        let login_account = crate::embedded_ssh::resolved_username(profile);
        let editor_revision =
            revision(profile, disk.su_passwords.get(host)).map_err(|_| Error::Unavailable)?;
        let revision = super::sha256_bytes(
            &serde_json::to_vec(&(&editor_revision, &config_file, &config_stamp))
                .map_err(|_| Error::Unavailable)?,
        );
        Ok((
            profile.clone().redacted_for_transport(),
            Self {
                host: host.to_owned(),
                login_account,
                revision,
                editor_revision,
                config_file,
                config_stamp,
            },
        ))
    }

    pub(crate) fn checked_login_config(&self) -> Result<crate::types::AppConfig, Error> {
        let _guard = store_write_lock().map_err(|_| Error::Unavailable)?;
        let mut config = self.current()?.config;
        super::super::internalize_secrets(&mut config, false);
        Ok(config)
    }

    pub fn host(&self) -> &str {
        &self.host
    }

    pub fn login_account(&self) -> &str {
        &self.login_account
    }

    pub fn revision(&self) -> &str {
        &self.revision
    }

    pub(crate) fn editor_revision(&self) -> &str {
        &self.editor_revision
    }

    fn current(&self) -> Result<DiskConfig, Error> {
        if config_path().map_err(|_| Error::Unavailable)? != self.config_file {
            return Err(Error::Stale);
        }
        let (disk, stamp) = read_current(&self.config_file)?;
        let profile = profile(&disk, &self.host)?;
        if stamp != self.config_stamp
            || crate::embedded_ssh::resolved_username(profile) != self.login_account
            || revision(profile, disk.su_passwords.get(&self.host))
                .map_err(|_| Error::Unavailable)?
                != self.editor_revision
        {
            return Err(Error::Stale);
        }
        Ok(disk)
    }

    pub(crate) fn state(&self, purpose: SaveTargetV1) -> Result<CredentialStateV1, Error> {
        let _guard = store_write_lock().map_err(|_| Error::Unavailable)?;
        let disk = self.current()?;
        match reference(&disk, &self.host, purpose) {
            Ok(reference)
                if secrets::bound_host_password_available(
                    &self.host,
                    purpose,
                    reference,
                    disk.config.secrets_generation,
                ) =>
            {
                Ok(CredentialStateV1::Configured)
            }
            Ok(_) | Err(Error::Unavailable) => Ok(CredentialStateV1::Unavailable),
            Err(Error::Missing) => Ok(CredentialStateV1::NotConfigured),
            Err(Error::Stale) => Err(Error::Stale),
        }
    }

    pub(crate) fn with_password<T>(
        &self,
        purpose: SaveTargetV1,
        use_password: impl FnOnce(&str) -> T,
    ) -> Result<T, Error> {
        let _guard = store_write_lock().map_err(|_| Error::Unavailable)?;
        let disk = self.current()?;
        let reference = reference(&disk, &self.host, purpose)?;
        secrets::with_bound_host_password(
            &self.host,
            purpose,
            reference,
            disk.config.secrets_generation,
            use_password,
        )
        .map_err(|_| Error::Unavailable)
    }

    /// Only the prompt's confirmed, single-use writeback may call this. Hold
    /// the hosts guard across both the comparison and the existing store write.
    pub(crate) fn write_confirmed(
        &self,
        purpose: SaveTargetV1,
        value: &str,
        allow_replacement: bool,
        deadline: Instant,
    ) -> Result<(), Error> {
        if value.is_empty() || secrets::is_secret_ref(value) {
            return Err(Error::Unavailable);
        }
        let _guard = store_write_lock().map_err(|_| Error::Unavailable)?;
        let mut disk = self.current()?;
        let expected = match reference(&disk, &self.host, purpose) {
            Ok(reference) if allow_replacement => {
                // Never overwrite an unavailable or orphaned reference.
                secrets::with_bound_host_password(
                    &self.host,
                    purpose,
                    reference,
                    disk.config.secrets_generation,
                    |_| (),
                )
                .map_err(|_| Error::Unavailable)?;
                Some(zeroize::Zeroizing::new(reference.to_owned()))
            }
            Ok(_) => return Err(Error::Stale),
            Err(Error::Missing) => None,
            Err(error) => return Err(error),
        };
        if Instant::now() >= deadline {
            return Err(Error::Stale);
        }
        let result = match purpose {
            SaveTargetV1::LoginPassword => {
                let profile = disk
                    .config
                    .hosts
                    .iter_mut()
                    .find(|profile| profile.name == self.host)
                    .ok_or(Error::Stale)?;
                profile.password = Some(value.to_owned());
                let result = save_config_with_su_unlocked(
                    &disk.config,
                    SuEdit {
                        original_name: Some(&self.host),
                        name: &self.host,
                        change: SuChange::GuardedLoginWrite(
                            expected.as_deref().map(String::as_str),
                        ),
                    },
                );
                profile_password_zeroize(&mut disk.config.hosts, &self.host);
                result
            }
            SaveTargetV1::SuPassword => save_config_with_su_unlocked(
                &disk.config,
                SuEdit {
                    original_name: Some(&self.host),
                    name: &self.host,
                    change: SuChange::Replace(value),
                },
            ),
        };
        result.map_err(|_| Error::Unavailable)
    }
}

fn profile_password_zeroize(profiles: &mut [HostProfile], host: &str) {
    use zeroize::Zeroize;
    if let Some(value) = profiles
        .iter_mut()
        .find(|profile| profile.name == host)
        .and_then(|profile| profile.password.as_mut())
    {
        value.zeroize();
    }
}

fn profile<'a>(disk: &'a DiskConfig, name: &str) -> Result<&'a HostProfile, Error> {
    let mut matches = disk.config.hosts.iter().filter(|host| host.name == name);
    let profile = matches.next().ok_or(Error::Stale)?;
    if matches.next().is_some() {
        return Err(Error::Unavailable);
    }
    Ok(profile)
}

fn reference<'a>(
    disk: &'a DiskConfig,
    name: &str,
    purpose: SaveTargetV1,
) -> Result<&'a str, Error> {
    let profile = profile(disk, name)?;
    let (stored, account) = match purpose {
        SaveTargetV1::LoginPassword => (
            profile
                .password
                .as_deref()
                .filter(|value| !value.is_empty()),
            secrets::host_account(name),
        ),
        SaveTargetV1::SuPassword => {
            let binding = disk
                .su_passwords
                .get(name)
                .and_then(|record| record.credential.as_ref());
            if let Some(binding) = binding {
                if binding.endpoint != endpoint(profile).map_err(|_| Error::Unavailable)? {
                    return Err(Error::Unavailable);
                }
            }
            (
                binding.map(|binding| binding.reference.as_str()),
                secrets::host_su_account(name),
            )
        }
    };
    match stored {
        Some(value) if super::tagged(Some(value)).is_some() => Ok(value),
        Some(_) => Err(Error::Unavailable),
        None if secrets::secret_exists(&account) => Err(Error::Unavailable),
        None => Err(Error::Missing),
    }
}
