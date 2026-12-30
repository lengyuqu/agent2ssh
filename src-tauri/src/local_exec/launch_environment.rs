//! Execution and diagnostics use one resolved launch snapshot. The public
//! diagnostic contains no prelude, environment values, or internal fingerprint.
use std::{
    ffi::OsString,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

use anyhow::{anyhow, bail, Context, Result};
use serde::Serialize;
use sha2::{Digest, Sha256};

use super::{
    apply_launch_directory, configure_process_group, container_target_for_host, file_stem_lower,
    kill_process_tree, layer_custom_environment, programs, registered_environment,
    resolve_environment_from_shells, spawn_reader, vs_bootstrap_script,
    vs_dev_shell_plan_for_script, CommandStyle, EnvironmentPlan, LocalEnvironment,
    LocalLaunchContext, LocalProgramCandidate, ProgramSource, ReaderStream,
};
use crate::local_environments::{self, EnvironmentRegistry};

#[derive(Debug, Clone, Serialize)]
pub struct LocalEnvironmentDiagnostic {
    pub host: String,
    pub base: &'static str,
    pub config_source: &'static str,
    pub program: String,
    pub program_source: ProgramSource,
    pub shell_style: &'static str,
    pub profile_mode: &'static str,
    pub launcher_directory: PathBuf,
    pub directory_source: &'static str,
    pub wsl_directory: Option<String>,
    pub wsl_directory_namespace: Option<&'static str>,
    pub distribution: Option<String>,
    pub distribution_source: Option<&'static str>,
    pub version: Option<String>,
    pub version_status: &'static str,
    pub candidates: Vec<LocalProgramCandidate>,
}

/// A snapshot for a single spawn. Code that deduplicates launches can compute
/// the fingerprint before moving this exact plan into the runner.
pub(crate) struct ResolvedLocalLaunch {
    pub(crate) plan: EnvironmentPlan,
    diagnostic: LocalEnvironmentDiagnostic,
    initialization_script: Option<PathBuf>,
}

pub(crate) fn resolve_local_launch(
    host: &str,
    context: &LocalLaunchContext,
) -> Result<ResolvedLocalLaunch> {
    resolve_registered_launch(host, &local_environments::current(), context, false)
}

/// Resolve one execution target without running the shell or its setup.
/// Version probing, if requested, starts only the selected program with a
/// fixed version query. Neither a configured prelude nor a user command runs.
pub fn inspect_local_environment(
    host: &str,
    context: &LocalLaunchContext,
    probe_version: bool,
) -> Result<LocalEnvironmentDiagnostic> {
    let mut launch =
        resolve_registered_launch(host, &local_environments::current(), context, true)?;
    if probe_version {
        launch.diagnostic.version = query_version(&launch.plan);
        launch.diagnostic.version_status = if launch.diagnostic.version.is_some() {
            "known"
        } else {
            "unknown"
        };
    }
    Ok(launch.diagnostic)
}

pub(super) fn resolve_registered_launch(
    host: &str,
    registry: &EnvironmentRegistry,
    context: &LocalLaunchContext,
    include_candidates: bool,
) -> Result<ResolvedLocalLaunch> {
    if container_target_for_host(host).is_some() {
        bail!("environment diagnostics require a local shell target");
    }
    let (request, custom) = registered_environment(host, registry)?;
    let base = request.environment;
    let candidates = programs::candidates(base, include_candidates || context.program.is_some());
    let selected = programs::select_program(&candidates, context)?;
    let shell = selected.as_ref().map(|candidate| &candidate.shell);
    let installed = shell.map_or(&[][..], std::slice::from_ref);
    let mut initialization_script = None;
    let result = match base {
        LocalEnvironment::Default => {
            let shell = shell.ok_or_else(|| anyhow!("the default local shell is unavailable"))?;
            if file_stem_lower(Path::new(&shell.path)) == "wsl" {
                bail!("'{}' is not a shell: use 'local:wsl' (or 'local:wsl:<distribution>') so the command runs in a distribution's own login shell", shell.path);
            }
            Ok(EnvironmentPlan::plain(shell))
        }
        LocalEnvironment::VsDevShell => {
            let script = vs_bootstrap_script()?;
            let result = vs_dev_shell_plan_for_script(installed, &script);
            initialization_script = Some(script);
            result
        }
        _ => resolve_environment_from_shells(base, request.distro.as_deref(), installed),
    };
    let mut plan = result.map_err(|error| match custom {
        Some(config) => {
            let message = format!(
                "environment '{}' is based on {}, which is not usable: {error}",
                config.id,
                base.label()
            );
            anyhow!(message)
        }
        None => error,
    })?;
    let selected = selected.expect("a shell plan cannot be built without a program");
    if let Some(config) = custom {
        plan = layer_custom_environment(plan, config);
    }
    let configured_cwd = plan.cwd.is_some();
    apply_launch_directory(&mut plan, context)?;

    let (distribution, distribution_source) = if base != LocalEnvironment::Wsl {
        (None, None)
    } else if let Some(name) = request.distro {
        (Some(name), Some("named"))
    } else {
        // Keep the distribution used to resolve this launch even if the
        // Windows default changes before the process starts. Registry-less
        // installs still let the launcher pick its default.
        let default = default_wsl_distribution();
        if let Some(name) = &default {
            plan.prefix.extend(["-d".into(), name.clone()]);
        }
        (default, Some("default"))
    };

    let (shell_style, profile_mode) = match plan.style {
        CommandStyle::PosixDashC => ("posix", "non_login"),
        CommandStyle::PowerShellCommand => ("powershell", "disabled"),
        CommandStyle::CmdSlashC => ("cmd", "autorun_disabled"),
        CommandStyle::WslLoginShell => ("wsl", "login"),
    };
    let wsl_directory = plan.wsl_cd.as_ref().map(|dir| dir.path.clone());
    let wsl_directory_namespace =
        plan.wsl_cd
            .as_ref()
            .map(|dir| if dir.host_path { "native" } else { "wsl" });
    let directory_source = if context.wsl_cwd.is_some() {
        "wsl_request"
    } else if context.cwd.is_some() {
        "request"
    } else if configured_cwd {
        "configuration"
    } else {
        "inherited"
    };
    let diagnostic = LocalEnvironmentDiagnostic {
        host: host.to_owned(),
        base: base.id(),
        config_source: if custom.is_some() {
            "environments.toml"
        } else {
            "builtin"
        },
        program: selected.shell.path,
        program_source: selected.source,
        shell_style,
        profile_mode,
        launcher_directory: match &plan.cwd {
            Some(cwd) => cwd.clone(),
            None => std::env::current_dir()
                .context("cannot resolve the launcher's working directory")?,
        },
        directory_source,
        wsl_directory,
        wsl_directory_namespace,
        distribution,
        distribution_source,
        version: None,
        version_status: "not_requested",
        candidates: if include_candidates {
            candidates
        } else {
            Vec::new()
        },
    };
    Ok(ResolvedLocalLaunch {
        plan,
        diagnostic,
        initialization_script,
    })
}

impl ResolvedLocalLaunch {
    pub(crate) fn launcher_directory(&self) -> &Path {
        &self.diagnostic.launcher_directory
    }

    /// Internal launch identity for reuse and task dispatch. Hashes the effective
    /// argv, launch locations, program identity, config, inherited variables and
    /// initialization. A file identity stamp detects ordinary updates in place
    /// without having to read the whole interpreter image on each open.
    #[allow(
        dead_code,
        reason = "resident reuse and background dispatch consume this internal API"
    )]
    pub(crate) fn fingerprint(&self) -> Result<[u8; 32]> {
        let mut inherited: Vec<_> = std::env::vars_os().collect();
        inherited.sort();
        self.fingerprint_with_inherited_env(&inherited)
    }

    fn fingerprint_with_inherited_env(
        &self,
        inherited: &[(OsString, OsString)],
    ) -> Result<[u8; 32]> {
        let mut digest = Sha256::new();
        let plan = &self.plan;
        let info = &self.diagnostic;
        if plan.style == CommandStyle::WslLoginShell && info.distribution.is_none() {
            bail!("cannot identify the default WSL distribution; specify local:wsl:<distribution> for a stable launch identity");
        }
        let program = plan.program.canonicalize()?;
        let metadata = program.metadata()?;
        let modified = metadata.modified().ok();
        let created = metadata.created().ok();
        let startup = (
            "agent2ssh-local-launch-v1",
            &info.host,
            info.base,
            info.config_source,
            info.shell_style,
            info.profile_mode,
            &info.distribution,
            &info.wsl_directory,
            info.wsl_directory_namespace,
            &plan.prefix,
            plan.style.invocation(""),
            plan.forwards_stdin,
            &plan.prelude,
            metadata.len(),
            modified,
            created,
        );
        hash_part(&mut digest, &serde_json::to_vec(&startup)?);
        hash_part(&mut digest, plan.program.as_os_str().as_encoded_bytes());
        hash_part(&mut digest, program.as_os_str().as_encoded_bytes());
        let cwd = &info.launcher_directory;
        hash_part(
            &mut digest,
            cwd.canonicalize()?.as_os_str().as_encoded_bytes(),
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            for id in [metadata.dev(), metadata.ino()] {
                hash_part(&mut digest, &id.to_le_bytes());
            }
            for time in [metadata.ctime(), metadata.ctime_nsec()] {
                hash_part(&mut digest, &time.to_le_bytes());
            }
        }
        if let Some(script) = &self.initialization_script {
            hash_part(&mut digest, script.as_os_str().as_encoded_bytes());
            hash_part(&mut digest, &std::fs::read(script)?);
        }
        for (key, value) in inherited {
            hash_part(&mut digest, key.as_encoded_bytes());
            hash_part(&mut digest, value.as_encoded_bytes());
        }
        hash_part(&mut digest, &serde_json::to_vec(&plan.env)?);
        Ok(digest.finalize().into())
    }
}

fn hash_part(digest: &mut Sha256, bytes: &[u8]) {
    digest.update((bytes.len() as u64).to_le_bytes());
    digest.update(bytes);
}

#[cfg(not(windows))]
fn default_wsl_distribution() -> Option<String> {
    None
}

#[cfg(windows)]
fn default_wsl_distribution() -> Option<String> {
    use windows_sys::Win32::System::Registry::HKEY_CURRENT_USER;
    const DISTROS: &str = "Software\\Microsoft\\Windows\\CurrentVersion\\Lxss";
    let id = registry_string(HKEY_CURRENT_USER, DISTROS, "DefaultDistribution")?;
    let distro = registry_string(
        HKEY_CURRENT_USER,
        &format!("{DISTROS}\\{id}"),
        "DistributionName",
    )?;
    super::wsl_inventory::valid_name(&distro).then_some(distro)
}

#[cfg(windows)]
pub(super) fn registry_string(
    key: windows_sys::Win32::System::Registry::HKEY,
    path: &str,
    value: &str,
) -> Option<String> {
    use windows_sys::Win32::System::Registry::{RegGetValueW, RRF_RT_REG_SZ};
    let wide = |s: &str| s.encode_utf16().chain([0]).collect::<Vec<_>>();
    let path = wide(path);
    let value = wide(value);
    let mut buffer = [0u16; 1024];
    let mut bytes = std::mem::size_of_val(&buffer) as u32;
    let status = unsafe {
        RegGetValueW(
            key,
            path.as_ptr(),
            value.as_ptr(),
            RRF_RT_REG_SZ,
            std::ptr::null_mut(),
            buffer.as_mut_ptr().cast(),
            &mut bytes,
        )
    };
    if status != 0 {
        return None;
    }
    let end = buffer.iter().position(|unit| *unit == 0)?;
    String::from_utf16(&buffer[..end])
        .ok()
        .filter(|text| !text.is_empty())
}

fn query_version(plan: &EnvironmentPlan) -> Option<String> {
    let args = match plan.style {
        CommandStyle::PowerShellCommand => &[
            "-NoProfile",
            "-NoLogo",
            "-NonInteractive",
            "-Command",
            "$PSVersionTable.PSVersion.ToString()",
        ][..],
        // /U gives a pipe UTF-16 instead of the console's active code page.
        CommandStyle::CmdSlashC => &["/D", "/U", "/C", "ver"],
        CommandStyle::WslLoginShell | CommandStyle::PosixDashC => &["--version"],
    };
    let mut process = Command::new(&plan.program);
    process.args(args);
    if plan.style == CommandStyle::PosixDashC {
        process.env_remove("BASH_ENV").env_remove("ENV");
    }
    let bytes = bounded_stdout(process, Duration::from_secs(3))?;
    let output = if bytes.starts_with(&[0xff, 0xfe]) || bytes.contains(&0) {
        if bytes.len() % 2 != 0 {
            return None;
        }
        let units: Vec<_> = bytes
            .chunks_exact(2)
            .map(|unit| u16::from_le_bytes([unit[0], unit[1]]))
            .collect();
        String::from_utf16(&units).ok()?
    } else {
        String::from_utf8(bytes).ok()?
    };
    let line = output
        .trim_start_matches('\u{feff}')
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())?;
    (!line.chars().any(char::is_control) && line.len() <= 512).then(|| line.to_string())
}

fn bounded_stdout(mut process: Command, timeout: Duration) -> Option<Vec<u8>> {
    configure_process_group(&mut process);
    let mut child = process
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()
        .ok()?;
    let (tx, rx) = mpsc::channel();
    spawn_reader(child.stdout.take().unwrap(), 8192, ReaderStream::Stdout, tx);
    let deadline = Instant::now() + timeout;
    let output = loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => {
                break rx
                    .recv_timeout(deadline.saturating_duration_since(Instant::now()))
                    .ok();
            }
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(10)),
            _ => break None,
        }
    };
    if output.is_none() {
        kill_process_tree(&mut child);
        let _ = child.wait();
    }
    output
        .filter(|(_, capture)| !capture.truncated())
        .map(|(_, capture)| capture.into_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fingerprint_covers_configuration_and_initialization_changes() {
        let fixture = tempfile::tempdir().unwrap();
        let dir = fixture.path().to_str().unwrap().replace('\\', "/");
        let base = if cfg!(windows) { "cmd" } else { "sh" };
        let config = |value: &str, prelude: &str| {
            EnvironmentRegistry::parse(&format!(
                "[[environment]]\nid = 'fingerprint'\nbase = '{base}'\ncwd = '{dir}'\nprelude = '{prelude}'\n[environment.env]\nA2S_TEST = '{value}'\n"
            ))
        };
        let launch = |registry: &EnvironmentRegistry| {
            resolve_registered_launch(
                "local:fingerprint",
                registry,
                &LocalLaunchContext::default(),
                false,
            )
            .unwrap()
        };
        let registry = config("one", "echo one");
        let baseline = launch(&registry);
        let inherited = [("A2S_TEST_INHERITED".into(), "one".into())];
        let fingerprint = |launch: &ResolvedLocalLaunch| {
            launch.fingerprint_with_inherited_env(&inherited).unwrap()
        };
        let before = fingerprint(&baseline);
        assert_eq!(before, fingerprint(&launch(&registry)));
        assert_ne!(
            before,
            baseline
                .fingerprint_with_inherited_env(&[("A2S_TEST_INHERITED".into(), "two".into())])
                .unwrap()
        );
        assert_ne!(before, fingerprint(&launch(&config("two", "echo one"))));
        assert_ne!(before, fingerprint(&launch(&config("one", "echo two"))));

        let mut different_cwd = launch(&registry);
        different_cwd.diagnostic.launcher_directory = std::env::current_dir().unwrap();
        assert_ne!(before, fingerprint(&different_cwd));

        let mut updated = launch(&registry);
        let boot = fixture.path().join("bootstrap.ps1");
        std::fs::write(&boot, b"setup A").unwrap();
        updated.initialization_script = Some(boot.clone());
        let before_setup = fingerprint(&updated);
        std::fs::write(&boot, b"setup B").unwrap();
        let after_setup = fingerprint(&updated);
        assert_ne!(before_setup, after_setup);
        updated.plan.prefix.push("--different-argument".into());
        assert_ne!(after_setup, fingerprint(&updated));
        let report = serde_json::to_string(&baseline.diagnostic).unwrap();
        assert!(!report.contains("A2S_TEST"));
        assert!(!report.contains("echo one"));
        assert!(!report.contains("fingerprint\":"));
    }

    #[test]
    fn version_probe_timeout_is_bounded() {
        #[cfg(windows)]
        let mut process =
            Command::new(std::env::var_os("ComSpec").unwrap_or_else(|| "cmd.exe".into()));
        #[cfg(not(windows))]
        let mut process = Command::new("/bin/sh");
        #[cfg(windows)]
        process.args(["/D", "/C", "ping -n 8 127.0.0.1"]);
        #[cfg(not(windows))]
        process.args(["-c", "sleep 8"]);
        let start = Instant::now();
        assert!(bounded_stdout(process, Duration::from_millis(100)).is_none());
        assert!(start.elapsed() < Duration::from_secs(4));
    }
}
