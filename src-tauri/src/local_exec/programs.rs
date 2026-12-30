//! Executable discovery for shell execution. Named targets only search their
//! own family, without running the full desktop environment inventory.
use std::path::{Path, PathBuf};

use anyhow::Result;
use serde::{Deserialize, Serialize};

use super::{
    file_stem_lower, is_wsl_bash_launcher, platform_fallback, shell_override, LocalEnvironment,
    LocalLaunchContext,
};
use crate::shell_list::{self, executable_path, ShellFamily, ShellInfo};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProgramSource {
    Path,
    SystemShells,
    KnownInstallation,
    RegisteredInstallation,
    SystemDefault,
    OperatorOverride,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LocalProgramCandidate {
    pub shell: ShellInfo,
    pub source: ProgramSource,
}

impl LocalProgramCandidate {
    pub(super) fn new(path: &Path, family: ShellFamily, source: ProgramSource) -> Option<Self> {
        let path = executable_path(path)?;
        let name = path.file_name()?.to_str()?;
        Some(Self {
            shell: ShellInfo {
                name: shell_list::pretty_name(name, &path),
                path: path.to_str()?.to_owned(),
                family,
            },
            source,
        })
    }

    fn path(&self) -> &Path {
        Path::new(&self.shell.path)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LocalProgramErrorCode {
    LocalProgramMismatch,
    LocalProgramInvalidPath,
    LocalProgramUnsupported,
    LocalProgramUnavailable,
}

impl LocalProgramErrorCode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::LocalProgramMismatch => "local_program_mismatch",
            Self::LocalProgramInvalidPath => "local_program_invalid_path",
            Self::LocalProgramUnsupported => "local_program_unsupported",
            Self::LocalProgramUnavailable => "local_program_unavailable",
        }
    }
}

#[derive(Debug, Serialize, Deserialize)]
pub struct LocalProgramError {
    pub code: LocalProgramErrorCode,
    pub program: Option<String>,
    pub expected_program: Option<String>,
    pub actual_program: Option<String>,
}

impl std::fmt::Display for LocalProgramError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        use LocalProgramErrorCode::*;
        match self.code {
            LocalProgramMismatch => write!(
                f,
                "expected program '{}' but resolved '{}'",
                self.expected_program.as_deref().unwrap_or_default(),
                self.actual_program.as_deref().unwrap_or_default()
            ),
            LocalProgramInvalidPath => {
                f.write_str("program and expected_program must be absolute executable paths on the target machine")
            }
            LocalProgramUnsupported => {
                f.write_str("program and expected_program are only supported for shell execution")
            }
            LocalProgramUnavailable => {
                if let Some(program) = self.program.as_deref() {
                    write!(f, "program '{program}' is not an available candidate for this environment")
                } else {
                    f.write_str("the selected environment has no executable to match against expected_program")
                }
            }
        }
    }
}

impl std::error::Error for LocalProgramError {}

impl LocalProgramError {
    pub(super) fn new(code: LocalProgramErrorCode, context: &LocalLaunchContext) -> Self {
        Self {
            code,
            program: context.program.clone(),
            expected_program: context.expected_program.clone(),
            actual_program: None,
        }
    }
}

fn same_program(a: &Path, b: &Path) -> bool {
    #[cfg(windows)]
    let same_name = a.file_name().zip(b.file_name()).is_some_and(|(a, b)| {
        a.to_string_lossy()
            .eq_ignore_ascii_case(&b.to_string_lossy())
    });
    #[cfg(not(windows))]
    let same_name = a.file_name() == b.file_name();

    // A symlink under a different name may change shell behavior through argv[0].
    a == b
        || (same_name
            && a.canonicalize()
                .ok()
                .zip(b.canonicalize().ok())
                .is_some_and(|(a, b)| a == b))
}

pub(super) fn select_program(
    candidates: &[LocalProgramCandidate],
    context: &LocalLaunchContext,
) -> Result<Option<LocalProgramCandidate>> {
    use LocalProgramErrorCode::*;
    let program = context.program.as_deref().map(Path::new);
    let expected = context.expected_program.as_deref().map(Path::new);
    if program
        .into_iter()
        .chain(expected)
        .any(|path| !path.is_absolute())
    {
        return Err(LocalProgramError::new(LocalProgramInvalidPath, context).into());
    }
    let actual = match program {
        Some(path) => Some(
            candidates
                .iter()
                .find(|candidate| same_program(candidate.path(), path))
                .ok_or_else(|| {
                    let mut error = LocalProgramError::new(LocalProgramUnavailable, context);
                    error.actual_program = candidates
                        .first()
                        .map(|candidate| candidate.shell.path.clone());
                    error
                })?,
        ),
        None => candidates.first(),
    };
    if expected.is_some() && actual.is_none() {
        return Err(LocalProgramError::new(LocalProgramUnavailable, context).into());
    }
    if let (Some(expected), Some(actual)) = (expected, actual) {
        if !same_program(actual.path(), expected) {
            let mut error = LocalProgramError::new(LocalProgramMismatch, context);
            error.actual_program = Some(actual.shell.path.clone());
            return Err(error.into());
        }
    }
    Ok(actual.cloned())
}

fn from_path(names: &[&str], family: ShellFamily, dirs: &[PathBuf]) -> Vec<LocalProgramCandidate> {
    names
        .iter()
        .flat_map(|name| dirs.iter().map(move |dir| dir.join(name)))
        .filter_map(|path| std::path::absolute(path).ok())
        .filter_map(|path| LocalProgramCandidate::new(&path, family, ProgramSource::Path))
        .collect()
}

fn append_unique(
    candidates: &mut Vec<LocalProgramCandidate>,
    more: impl IntoIterator<Item = LocalProgramCandidate>,
) {
    for candidate in more {
        if !candidates
            .iter()
            .any(|existing| same_program(existing.path(), candidate.path()))
        {
            candidates.push(candidate);
        }
    }
}

fn path_directories() -> Vec<PathBuf> {
    std::env::var_os("PATH")
        .iter()
        .flat_map(|value| std::env::split_paths(value))
        .collect()
}

fn powershell_candidates(dirs: &[PathBuf]) -> Vec<LocalProgramCandidate> {
    #[cfg(windows)]
    let names = ["pwsh.exe", "pwsh-preview.exe", "powershell.exe"];
    #[cfg(not(windows))]
    let names = ["pwsh", "pwsh-preview"];
    from_path(&names, ShellFamily::PowerShell, dirs)
}

#[cfg(windows)]
fn git_bash_candidates(dirs: &[PathBuf], include_alternatives: bool) -> Vec<LocalProgramCandidate> {
    use windows_sys::Win32::System::Registry::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
    let (mut git, other): (Vec<_>, Vec<_>) = from_path(&["bash.exe"], ShellFamily::Posix, dirs)
        .into_iter()
        .filter(|candidate| !is_wsl_bash_launcher(&candidate.shell.path))
        .partition(|candidate| candidate.shell.path.to_ascii_lowercase().contains("git"));
    if git.is_empty() || include_alternatives {
        let installs = shell_list::git_bash_candidate_roots();
        let registered = [HKEY_LOCAL_MACHINE, HKEY_CURRENT_USER]
            .into_iter()
            .filter_map(|hive| {
                super::launch_environment::registry_string(
                    hive,
                    "SOFTWARE\\GitForWindows",
                    "InstallPath",
                )
                .map(PathBuf::from)
            });
        append_unique(
            &mut git,
            installs
                .into_iter()
                .map(|root| (root, ProgramSource::KnownInstallation))
                .chain(registered.map(|root| (root, ProgramSource::RegisteredInstallation)))
                .filter_map(|(root, source)| {
                    LocalProgramCandidate::new(
                        &root.join("bin").join("bash.exe"),
                        ShellFamily::Posix,
                        source,
                    )
                }),
        );
    }
    append_unique(&mut git, other);
    git
}

fn named_candidates(
    environment: LocalEnvironment,
    include_alternatives: bool,
) -> Vec<LocalProgramCandidate> {
    let dirs = path_directories();
    #[cfg(not(windows))]
    let _ = include_alternatives;
    let (name, family) = match environment {
        LocalEnvironment::Pwsh | LocalEnvironment::VsDevShell => {
            return powershell_candidates(&dirs)
        }
        LocalEnvironment::Cmd => ("cmd.exe", ShellFamily::Cmd),
        LocalEnvironment::Wsl => ("wsl.exe", ShellFamily::Posix),
        #[cfg(windows)]
        LocalEnvironment::GitBash => return git_bash_candidates(&dirs, include_alternatives),
        #[cfg(not(windows))]
        LocalEnvironment::GitBash => ("bash", ShellFamily::Posix),
        LocalEnvironment::Zsh => ("zsh", ShellFamily::Posix),
        LocalEnvironment::Bash => ("bash", ShellFamily::Posix),
        LocalEnvironment::Sh => ("sh", ShellFamily::Posix),
        LocalEnvironment::Dash => ("dash", ShellFamily::Posix),
        LocalEnvironment::Default => unreachable!("default shell has its own resolution"),
    };
    let candidates = from_path(&[name], family, &dirs);
    #[cfg(unix)]
    let candidates = {
        let mut candidates = candidates;
        append_unique(
            &mut candidates,
            shell_list::parse_etc_shells()
                .into_iter()
                .map(PathBuf::from)
                .filter(|path| file_stem_lower(path) == name)
                .filter_map(|path| {
                    LocalProgramCandidate::new(&path, family, ProgramSource::SystemShells)
                }),
        );
        candidates
    };
    candidates
}

pub(super) fn candidates(
    environment: LocalEnvironment,
    include_alternatives: bool,
) -> Vec<LocalProgramCandidate> {
    if environment != LocalEnvironment::Default {
        return named_candidates(environment, include_alternatives);
    }
    let (shell, source) = if let Some(requested) = shell_override() {
        let installed = if requested.components().count() == 1 {
            shell_list::list_shells()
        } else {
            Vec::new()
        };
        (
            super::describe_shell(&requested, &installed),
            ProgramSource::OperatorOverride,
        )
    } else {
        let shell = shell_list::default_shell()
            .unwrap_or_else(|| super::describe_shell(&platform_fallback(), &[]));
        (shell, ProgramSource::SystemDefault)
    };
    let Some(mut selected) =
        LocalProgramCandidate::new(Path::new(&shell.path), shell.family, source)
    else {
        return Vec::new();
    };
    selected.shell.name = shell.name;
    let mut result = vec![selected];
    if include_alternatives {
        let stem = file_stem_lower(Path::new(&shell.path));
        let dirs = path_directories();
        let additional = match shell.family {
            ShellFamily::PowerShell => powershell_candidates(&dirs),
            _ => Path::new(&shell.path)
                .file_name()
                .and_then(|name| name.to_str())
                .map_or_else(Vec::new, |name| from_path(&[name], shell.family, &dirs)),
        };
        append_unique(
            &mut result,
            additional
                .into_iter()
                .filter(|candidate| stem != "bash" || !is_wsl_bash_launcher(&candidate.shell.path)),
        );
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn path_order_and_exact_selection_survive_duplicate_basenames() {
        let temp = tempfile::tempdir().unwrap();
        let dirs = [temp.path().join("Shell A"), temp.path().join("Shell B")];
        for dir in &dirs {
            std::fs::create_dir(dir).unwrap();
            let file = dir.join("pwsh.exe");
            std::fs::write(&file, b"fixture").unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(file, std::fs::Permissions::from_mode(0o755)).unwrap();
            }
        }
        let find = |dirs: &[PathBuf]| from_path(&["pwsh.exe"], ShellFamily::PowerShell, dirs);
        let candidates = find(&dirs);
        let first = &candidates[0].shell.path;
        let second = &candidates[1].shell.path;
        assert_eq!(Path::new(first), dirs[0].join("pwsh.exe"));
        let reverse = find(&[dirs[1].clone(), dirs[0].clone()]);
        assert_eq!(&reverse[0].shell.path, second);
        let constrained = LocalLaunchContext {
            expected_program: Some(second.clone()),
            ..Default::default()
        };
        let error = select_program(&candidates, &constrained).unwrap_err();
        let error = error.downcast_ref::<LocalProgramError>().unwrap();
        assert_eq!(error.code, LocalProgramErrorCode::LocalProgramMismatch);
        assert_eq!(error.actual_program.as_ref(), Some(first));
        let selected = LocalLaunchContext {
            program: Some(second.clone()),
            ..constrained
        };
        let candidate = select_program(&candidates, &selected).unwrap().unwrap();
        assert_eq!(&candidate.shell.path, second);
        std::fs::remove_file(second).unwrap();
        assert_eq!(
            select_program(&find(&dirs), &selected)
                .unwrap_err()
                .downcast_ref::<LocalProgramError>()
                .unwrap()
                .code,
            LocalProgramErrorCode::LocalProgramUnavailable
        );
    }
}
