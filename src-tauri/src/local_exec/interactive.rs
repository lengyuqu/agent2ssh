//! Resolve a local terminal at open time. Never run the prelude during discovery.

use super::{
    interactive_shell_program, layer_custom_environment, resolve_environment, EnvironmentPlan,
    LocalEnvironment, LocalEnvironmentRequest, LOCAL_TARGET_ID,
};
use crate::{
    local_environments::{self, EnvironmentRegistry, ENVIRONMENTS_FILE},
    shell_list::executable_path,
    types::LOCAL_ENV_PREFIX,
};
use anyhow::{anyhow, bail, Result};
use std::path::PathBuf;

/// Owned launch snapshot for the daemon. The environment and initialization
/// command are private launch data, so this type is neither serialized nor logged.
pub struct InteractiveShellPlan {
    pub host: String,
    pub program: PathBuf,
    pub args: Vec<String>,
    pub cwd: PathBuf,
    pub env: Vec<(String, String)>,
    pub prelude: Option<String>,
    pub shell: String,
}

pub fn resolve_interactive_plan(host: &str) -> Result<InteractiveShellPlan> {
    interactive_plan(host, &local_environments::current())
}

pub(crate) fn interactive_plan(
    host: &str,
    registry: &EnvironmentRegistry,
) -> Result<InteractiveShellPlan> {
    // The exec parser accepts aliases, case folding and container/distribution
    // suffixes. Terminal identities must match the platform catalog exactly.
    let (base, custom) = if host == LOCAL_TARGET_ID {
        (LocalEnvironment::Default, None)
    } else {
        if !cfg!(target_os = "macos") {
            bail!("named local terminals are not supported on this platform");
        }
        let id = host
            .strip_prefix(LOCAL_ENV_PREFIX)
            .filter(|id| !id.is_empty() && !id.contains(':'))
            .ok_or_else(|| anyhow!("expected local or local:<environment> without arguments"))?;
        if LocalEnvironment::SELECTABLE_IDS.contains(&id) {
            (super::environment_for_host(host)?.environment, None)
        } else if let Some(reason) = registry.blocking_rejection(id) {
            bail!("environment '{id}' was rejected: {reason}");
        } else if let Some(entry) = registry.get(id) {
            if entry.base != LocalEnvironment::Default
                && !LocalEnvironment::SELECTABLE_IDS.contains(&entry.base.id())
            {
                bail!(
                    "{} is not a terminal base on this platform",
                    entry.base.label()
                );
            }
            (entry.base, Some(entry))
        } else if let Some(error) = registry.load_error() {
            bail!("{ENVIRONMENTS_FILE} could not be loaded: {error}");
        } else {
            bail!("unknown or unsupported local terminal environment '{id}'");
        }
    };

    // Keep an explicit default path, even when a different executable with
    // the same filename is installed. Custom default bases use this rule too.
    let mut plan = if base == LocalEnvironment::Default {
        let program = interactive_shell_program()?;
        EnvironmentPlan::plain(&super::describe_shell(&program, &[]))
    } else {
        resolve_environment(LocalEnvironmentRequest::plain(base))?
    };
    if let Some(entry) = custom {
        plan = layer_custom_environment(plan, entry);
    }
    let program = executable_path(&plan.program)
        .ok_or_else(|| anyhow!("{} shell executable is unavailable", base.label()))?;
    let shell = program
        .file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned();
    if plan.prelude.is_some()
        && !matches!(
            shell.as_str(),
            "zsh" | "bash" | "sh" | "pwsh" | "pwsh-preview" | "powershell"
        )
    {
        bail!("interactive initialization is unsupported for {shell}");
    }
    let cwd = match plan.cwd {
        Some(dir) if dir.is_dir() => dir,
        Some(_) => bail!("the working directory is unavailable"),
        None => dirs::home_dir()
            .filter(|dir| dir.is_absolute() && dir.is_dir())
            .ok_or_else(|| anyhow!("Local terminal home directory unavailable"))?,
    };
    Ok(InteractiveShellPlan {
        host: host.to_owned(),
        program,
        // A controlling PTY is sufficient for interactive mode.
        args: Vec::new(),
        cwd,
        env: plan.env,
        prelude: plan.prelude,
        shell,
    })
}
