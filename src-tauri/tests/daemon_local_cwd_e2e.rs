#![cfg(feature = "daemon")]

//! Working-directory regression coverage using the real daemon, CLI and MCP.

mod common;

use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

use common::daemon::{free_loopback_addr, result_text, McpSession, TestDaemon};
use serde_json::{json, Value};

fn environment() -> &'static str {
    if cfg!(windows) {
        "local:cmd"
    } else {
        "local:sh"
    }
}

fn pwd() -> &'static str {
    if cfg!(windows) {
        "chcp 65001 >nul & cd"
    } else {
        "pwd"
    }
}

fn probe_project() -> &'static str {
    if cfg!(windows) {
        "type project.txt & git rev-parse --show-toplevel"
    } else {
        "cat project.txt; git rev-parse --show-toplevel"
    }
}

fn create_project(root: &Path, parent: &str, content: &str) -> PathBuf {
    let path = root.join(parent).join("repo");
    std::fs::create_dir_all(path.join("nested")).unwrap();
    std::fs::write(path.join("project.txt"), format!("{content}\n")).unwrap();
    let output = Command::new("git")
        .args(["init", "--quiet"])
        .current_dir(&path)
        .output()
        .expect("start git");
    assert!(output.status.success(), "{output:?}");
    path
}

fn decode(response: reqwest::blocking::Response, code: u16) -> Value {
    let status = response.status();
    let body = response.text().unwrap();
    assert_eq!(status, code, "{body}");
    serde_json::from_str(&body).expect("daemon JSON response")
}

fn normalized(path: &str) -> String {
    path.strip_prefix(r"\\?\")
        .unwrap_or(path)
        .replace('\\', "/")
}

fn physical_path(path: &str) -> String {
    let absolute = std::fs::canonicalize(path).unwrap_or_else(|error| {
        panic!("could not canonicalize observed or expected directory {path:?}: {error}")
    });
    normalized(absolute.to_str().unwrap())
}

// The CLI expands "." in the caller. Unix getcwd resolves symlinks such as
// macOS /tmp, while explicit absolute requests must preserve their spelling.
fn cli_dot_directory(path: &Path) -> PathBuf {
    #[cfg(unix)]
    return path.canonicalize().unwrap();
    #[cfg(not(unix))]
    path.to_owned()
}

fn assert_project(result: &Value, path: &Path, marker: &str) {
    assert_eq!(result["exit_code"], 0, "{result}");
    let stdout = result["stdout"].as_str().unwrap();
    let output: Vec<_> = stdout.lines().collect();
    assert_eq!(output.len(), 2, "{result}");
    assert_eq!(output[0], marker, "{result}");
    assert_eq!(
        physical_path(output[1]),
        physical_path(path.to_str().unwrap()),
        "{result}"
    );
    assert_eq!(
        normalized(result["startup_directory"]["path"].as_str().unwrap()),
        normalized(path.to_str().unwrap())
    );
    assert_eq!(result["startup_directory"]["namespace"], "host");
    assert_eq!(result["startup_directory"]["source"], "request");
    assert_eq!(
        result["startup_directory"]["stage"],
        "before_shell_initialization"
    );
}

#[test]
fn parallel_local_exec_uses_each_project_and_overrides_the_configured_directory() {
    let root = tempfile::tempdir().unwrap();
    let alpha = create_project(root.path(), "项目 A [& ']", "alpha");
    let beta = create_project(root.path(), "项目 B [& ']", "beta");
    let configured = root.path().join("configured");
    std::fs::create_dir(&configured).unwrap();
    let toml = format!(
        "[[environment]]\nid = 'cwd-project'\nbase = '{}'\ncwd = '{}'\n",
        environment().strip_prefix("local:").unwrap(),
        configured.display()
    );
    let daemon = TestDaemon::start_with_environments("project-cwd", &toml);
    let default = decode(
        daemon.post_local_exec(json!({"host":"local:cwd-project","command":pwd(),"force":true})),
        200,
    );
    assert_eq!(default["startup_directory"]["source"], "environment");
    assert_eq!(
        physical_path(default["stdout"].as_str().unwrap().trim()),
        physical_path(configured.to_str().unwrap())
    );

    // Removal of a configured directory cannot invalidate a usable override.
    std::fs::remove_dir(&configured).unwrap();
    std::thread::scope(|scope| {
        for (path, marker) in [(&alpha, "alpha"), (&beta, "beta")] {
            let daemon = &daemon;
            scope.spawn(move || {
                let result = decode(
                    daemon.post_local_exec(json!({
                        "host":"local:cwd-project", "cwd":path, "command":probe_project(), "force":true
                    })),
                    200,
                );
                assert_project(&result, path, marker);
            });
        }
    });
}

#[test]
fn invalid_native_directories_and_unsupported_targets_never_run_the_command() {
    let daemon = TestDaemon::start_configured("invalid-cwd", None, true, |command, dir| {
        command.current_dir(dir);
    });
    let invalid = daemon.dir.join("missing");
    let existing_file = daemon.dir.join("daemon.token");
    for (host, options, reason) in [
        (environment(), json!({"cwd":"."}), "absolute"),
        (environment(), json!({"cwd":invalid}), "working directory"),
        (
            environment(),
            json!({"cwd":existing_file}),
            "working directory",
        ),
        (
            environment(),
            json!({"wsl_cwd":"/tmp"}),
            "only supported for WSL",
        ),
        (
            environment(),
            json!({"cwd":daemon.dir,"wsl_cwd":"/tmp"}),
            "mutually exclusive",
        ),
        (
            "local:docker:synthetic",
            json!({"cwd":daemon.dir}),
            "not supported for container",
        ),
    ] {
        let mut body = json!({
            "host":host,
            "command":"echo cwd-regression > cwd-must-not-run",
            "force":true,
        });
        body.as_object_mut()
            .unwrap()
            .extend(options.as_object().unwrap().clone());
        let body = decode(daemon.post_local_exec(body), 400);
        assert!(body["error"].as_str().unwrap().contains(reason), "{body}");
        assert!(!daemon.dir.join("cwd-must-not-run").exists());
    }
}

fn cli(dir: &Path, addr: &str, cwd: &Path, command: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .env(agent2ssh::store::CONFIG_DIR_ENV, dir)
        .env("AGENT2SSH_DAEMON_ADDR", addr)
        .current_dir(cwd)
        .args(command)
        .output()
        .expect("run agent2ssh CLI")
}

fn cli_json(output: Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).expect("CLI JSON response")
}

fn mcp_call(mcp: &mut McpSession, id: u64, tool: &str, arguments: Value) -> Value {
    mcp.call(id, tool, arguments);
    mcp.next_response()
}

fn mcp_result(reply: &Value) -> &Value {
    assert_ne!(reply["result"]["isError"], true, "{reply}");
    &reply["result"]["structuredContent"]
}

#[test]
fn cli_relative_cwd_and_mcp_resident_open_use_the_requested_directory() {
    let daemon = TestDaemon::start("client-cwd");
    let alpha = create_project(&daemon.dir, "项目 A [& ']", "alpha");
    let beta = create_project(&daemon.dir, "项目 B [& ']", "beta");
    let result = cli_json(cli(
        &daemon.dir,
        &daemon.addr,
        &alpha,
        &[
            "local",
            "exec",
            "-H",
            environment(),
            "--cwd",
            ".",
            "--force",
            "--json",
            probe_project(),
        ],
    ));
    let caller = cli_dot_directory(&alpha);
    assert_project(&result, &caller, "alpha");
    let cli_session = cli_json(cli(
        &daemon.dir,
        &daemon.addr,
        &alpha,
        &[
            "resident",
            "open",
            "-H",
            environment(),
            "--cwd",
            ".",
            "--force",
            "--json",
        ],
    ));
    let cli_id = cli_session["id"].as_str().unwrap();
    assert_eq!(
        cli_session["startup_directory"]["path"],
        caller.to_str().unwrap()
    );
    let result = cli_json(cli(
        &daemon.dir,
        &daemon.addr,
        &beta,
        &[
            "resident",
            "exec",
            cli_id,
            "--force",
            "--json",
            "git rev-parse --show-toplevel",
        ],
    ));
    // A resident cmd can print its prompt immediately before the Git output.
    // The UTF-8 Git path uses forward slashes, distinct from that prompt.
    let root = physical_path(alpha.to_str().unwrap());
    let output = result["stdout"].as_str().unwrap();
    assert!(output.lines().any(|line| line.ends_with(&root)), "{result}");
    cli_json(cli(
        &daemon.dir,
        &daemon.addr,
        &beta,
        &["resident", "close", cli_id, "--json"],
    ));

    let mut mcp = McpSession::start(&daemon);
    let reply = mcp_call(
        &mut mcp,
        1,
        "local_exec",
        json!({"host":environment(),"command":probe_project(),"cwd":beta,"force":true}),
    );
    assert_project(mcp_result(&reply), &beta, "beta");
    let reply = mcp_call(
        &mut mcp,
        6,
        "local_exec",
        json!({"host":environment(),"command":"echo no","cwd":".","force":true}),
    );
    assert_eq!(reply["result"]["isError"], true, "{reply}");
    assert!(result_text(&reply).contains("absolute"), "{reply}");

    let reply = mcp_call(
        &mut mcp,
        2,
        "resident_session_open",
        json!({"host":environment(),"cwd":beta,"force":true}),
    );
    let session = mcp_result(&reply);
    let id = &session["id"];
    assert!(id.is_string(), "{reply}");
    assert_eq!(session["startup_directory"]["path"], beta.to_str().unwrap());
    let reply = mcp_call(
        &mut mcp,
        3,
        "resident_session_exec",
        json!({"session_id":id,"command":"cd nested","force":true}),
    );
    assert_eq!(mcp_result(&reply)["exit_code"], 0, "{reply}");
    let reply = mcp_call(
        &mut mcp,
        4,
        "resident_session_exec",
        json!({"session_id":id,"command":"git rev-parse --show-prefix","force":true}),
    );
    let observed = mcp_result(&reply)["stdout"].as_str().unwrap();
    assert!(
        observed.lines().any(|line| line.ends_with("nested/")),
        "{reply}"
    );
    let reply = mcp_call(
        &mut mcp,
        5,
        "resident_session_close",
        json!({"session_id":id}),
    );
    mcp_result(&reply);
}

#[cfg(unix)]
#[test]
fn explicit_symlink_is_preserved_but_cli_dot_uses_the_physical_project() {
    let daemon = TestDaemon::start("cwd-alias");
    let project = create_project(&daemon.dir, "项目 [&]", "linked");
    let alias = daemon.dir.join("link");
    std::os::unix::fs::symlink(&project, &alias).unwrap();
    let explicit = decode(
        daemon.post_local_exec(json!({
            "host":environment(), "cwd":alias, "command":probe_project(), "force":true
        })),
        200,
    );
    assert_project(&explicit, &alias, "linked");
    let relative = cli_json(cli(
        &daemon.dir,
        &daemon.addr,
        &alias,
        &[
            "local",
            "exec",
            "-H",
            environment(),
            "--cwd",
            ".",
            "--force",
            "--json",
            probe_project(),
        ],
    ));
    assert_project(&relative, &cli_dot_directory(&project), "linked");
}

#[test]
fn cli_passes_a_remote_alias_directory_to_the_target_machine_without_expanding_it() {
    let daemon = TestDaemon::start("remote-client-cwd");
    let project = create_project(&daemon.dir, "remote target", "remote");
    std::fs::write(
        daemon.dir.join("remotes.toml"),
        format!(
            "[[remotes]]\nalias = 'target'\nurl = '{}'\ntoken = '{}'\n",
            daemon.url(""),
            daemon.token
        ),
    )
    .unwrap();
    let args = [
        "--daemon",
        "target",
        "local",
        "exec",
        "-H",
        environment(),
        "--force",
        "--json",
        "--cwd",
    ];
    let mut relative = args.to_vec();
    relative.extend([".", probe_project()]);
    let output = cli(&daemon.dir, &daemon.addr, &project, &relative);
    assert!(!output.status.success(), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("absolute"),
        "{output:?}"
    );
    let mut absolute = args.to_vec();
    absolute.extend([project.to_str().unwrap(), probe_project()]);
    let result = cli_json(cli(&daemon.dir, &daemon.addr, &daemon.dir, &absolute));
    assert_project(&result, &project, "remote");
}

#[test]
fn cli_and_mcp_fallback_preserve_cwd_when_the_daemon_cannot_be_reached() {
    let config = tempfile::tempdir().unwrap();
    let path = create_project(config.path(), "fallback project", "offline");
    let addr = free_loopback_addr();
    std::fs::write(
        config.path().join("daemon.token"),
        "synthetic-offline-token",
    )
    .unwrap();
    let result = cli_json(cli(
        config.path(),
        &addr,
        &path,
        &[
            "local",
            "exec",
            "-H",
            environment(),
            "--cwd",
            ".",
            "--force",
            "--json",
            probe_project(),
        ],
    ));
    assert_project(&result, &cli_dot_directory(&path), "offline");

    let mut mcp = McpSession::start_in(config.path(), &addr);
    let reply = mcp_call(
        &mut mcp,
        1,
        "local_exec",
        json!({"host":environment(),"command":probe_project(),"cwd":path,"force":true}),
    );
    assert_project(mcp_result(&reply), &path, "offline");
}

#[tokio::test(flavor = "multi_thread")]
async fn cli_and_mcp_refuse_legacy_daemons_and_do_not_retry_after_sending() {
    use axum::{
        body::Body,
        routing::{get, post},
        Json, Router,
    };

    for advertise_cwd in [false, true] {
        let config = tempfile::tempdir().unwrap();
        let root = config.path().to_owned();
        std::fs::write(root.join("daemon.token"), "synthetic-fixture-token").unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let posts = Arc::new(AtomicUsize::new(0));
        let app = Router::new()
            .route(
                "/health",
                get(move || async move {
                    Json(if advertise_cwd {
                        json!({"capabilities":["local.exec.cwd","resident.cwd"]})
                    } else {
                        json!({"capabilities":[]})
                    })
                }),
            )
            .route(
                "/local-exec",
                post({
                    let posts = posts.clone();
                    let root = root.clone();
                    move |Json(body): Json<Value>| async move {
                        // CLI submits "." first. MCP then passes the original
                        // absolute path, including any temp-directory symlink.
                        let expected = if posts.load(Ordering::SeqCst) == 0 {
                            cli_dot_directory(&root)
                        } else {
                            root
                        };
                        assert_eq!(body["cwd"], expected.to_str().unwrap());
                        posts.fetch_add(1, Ordering::SeqCst);
                        Body::from_stream(futures_util::stream::once(async {
                            Err::<String, _>(std::io::Error::other("response disconnected"))
                        }))
                    }
                }),
            )
            .route(
                "/resident-sessions",
                post({
                    let posts = posts.clone();
                    move || async move {
                        posts.fetch_add(1, Ordering::SeqCst);
                        "{}"
                    }
                }),
            );
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        tokio::task::spawn_blocking(move || {
            let command = "echo unexpectedly-reran > must-not-exist";
            let output = cli(
                &root,
                &addr,
                &root,
                &[
                    "local",
                    "exec",
                    "-H",
                    environment(),
                    "--cwd",
                    ".",
                    "--force",
                    command,
                ],
            );
            assert!(!output.status.success(), "{output:?}");
            if !advertise_cwd {
                assert!(
                    String::from_utf8_lossy(&output.stderr).contains("daemon lacks local.exec.cwd"),
                    "{output:?}"
                );
                let output = cli(
                    &root,
                    &addr,
                    &root,
                    &[
                        "resident",
                        "open",
                        "-H",
                        environment(),
                        "--cwd",
                        ".",
                        "--force",
                    ],
                );
                assert!(!output.status.success(), "{output:?}");
                assert!(
                    String::from_utf8_lossy(&output.stderr).contains("daemon lacks resident.cwd"),
                    "{output:?}"
                );
            }
            let mut mcp = McpSession::start_in(&root, &addr);
            let reply = mcp_call(
                &mut mcp,
                1,
                "local_exec",
                json!({"host":environment(),"command":command,"cwd":root,"force":true}),
            );
            assert_eq!(reply["result"]["isError"], true, "{reply}");
            if advertise_cwd {
                assert!(result_text(&reply).contains("ssh_audit"), "{reply}");
            } else {
                assert!(
                    result_text(&reply).contains("daemon lacks local.exec.cwd"),
                    "{reply}"
                );
                let reply = mcp_call(
                    &mut mcp,
                    2,
                    "resident_session_open",
                    json!({"host":environment(),"cwd":root,"force":true}),
                );
                assert_eq!(reply["result"]["isError"], true, "{reply}");
                assert!(
                    result_text(&reply).contains("daemon lacks resident.cwd"),
                    "{reply}"
                );
            }
            assert!(!root.join("must-not-exist").exists());
        })
        .await
        .unwrap();
        assert_eq!(
            posts.load(Ordering::SeqCst),
            if advertise_cwd { 2 } else { 0 }
        );
        server.abort();
    }
}

#[test]
fn launch_directory_metadata_is_distinct_from_the_location_after_prelude() {
    let definition = format!(
        "[[environment]]\nid = 'with-prelude'\nbase = '{}'\nprelude = 'cd nested'\n",
        environment().strip_prefix("local:").unwrap()
    );
    let daemon = TestDaemon::start_with_environments("cwd-prelude", &definition);
    let initial = daemon.dir.join("startup");
    let effective = initial.join("nested");
    std::fs::create_dir_all(&effective).unwrap();
    let outcome = decode(
        daemon.post_local_exec(json!({
            "host":"local:with-prelude", "cwd":initial, "command":pwd(), "force":true
        })),
        200,
    );
    assert_eq!(outcome["exit_code"], 0, "{outcome}");
    assert_eq!(
        outcome["startup_directory"]["path"],
        initial.to_str().unwrap()
    );
    assert_eq!(
        physical_path(outcome["stdout"].as_str().unwrap().trim()),
        physical_path(effective.to_str().unwrap()),
        "{outcome}"
    );
}

#[cfg(windows)]
#[test]
fn windows_providers_preserve_project_roots_when_installed() {
    use base64::{engine::general_purpose::STANDARD, Engine};

    if std::env::var_os("AGENT2SSH_TEST_WINDOWS_LOCAL_CWD").is_none() {
        eprintln!("skipping real Windows providers: set AGENT2SSH_TEST_WINDOWS_LOCAL_CWD=1");
        return;
    }
    let daemon = TestDaemon::start("windows-cwd");
    let project = create_project(&daemon.dir, "项目 Windows [& ']", "providers");
    let native_path = physical_path(project.to_str().unwrap());
    for (host, command) in [
        (
            "local:pwsh",
            "'A2S_CWD_B64=' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((Get-Location).Path)); Get-Content project.txt",
        ),
        (
            "local:vs",
            "'A2S_CWD_B64=' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((Get-Location).Path)); Get-Content project.txt; where.exe cl",
        ),
        ("local:gitbash", "printf 'A2S_ACTUAL_CWD=%s\\n' \"$(pwd -W)\"; cat project.txt"),
    ] {
        let result = decode(
            daemon.post_local_exec(json!({
                "host":host,"cwd":project,"command":command,"force":true
            })),
            200,
        );
        assert_eq!(result["exit_code"], 0, "{result}");
        let stdout = result["stdout"].as_str().unwrap();
        // The developer-shell banner can initialize PowerShell's output writer
        // in the system encoding before the command runs.
        let cwd = stdout.lines().find_map(|line| {
            if let Some(encoded) = line.strip_prefix("A2S_CWD_B64=") {
                return Some(String::from_utf8(STANDARD.decode(encoded).unwrap()).unwrap());
            }
            line.strip_prefix("A2S_ACTUAL_CWD=").map(str::to_owned)
        }).unwrap_or_else(|| panic!("no directory probe output: {result}"));
        assert_eq!(physical_path(&cwd), native_path, "{result}");
        assert!(stdout.lines().any(|line| line == "providers"), "{result}");
        if host == "local:vs" {
            assert!(stdout.to_lowercase().contains("cl.exe"), "{result}");
        }
        eprintln!("{host}: startup_directory={native_path}, stdout={stdout:?}");
    }
}

#[cfg(windows)]
#[test]
fn real_wsl_launch_uses_both_path_namespaces_and_refuses_missing_directories() {
    let Ok(distro) = std::env::var("AGENT2SSH_TEST_LOCAL_CWD_WSL_DISTRO") else {
        eprintln!("skipping real WSL cwd: set AGENT2SSH_TEST_LOCAL_CWD_WSL_DISTRO");
        return;
    };
    let daemon = TestDaemon::start("wsl-cwd");
    let project = create_project(&daemon.dir, "项目 WSL [& ']", "wsl-marker");
    let named = format!("local:wsl:{distro}");
    let conversion = Command::new("wsl.exe")
        .args(["-d", &distro, "--exec", "wslpath", "-a", "-u"])
        .arg(&project)
        .output()
        .expect("wslpath in the test distribution");
    assert!(conversion.status.success(), "{conversion:?}");
    let guest = String::from_utf8(conversion.stdout).unwrap();
    let guest = guest.trim();
    let host_result = decode(
        daemon.post_local_exec(json!({
            "host":"local:wsl","cwd":project,"command":"pwd; cat project.txt","force":true
        })),
        200,
    );
    let guest_result = decode(
        daemon.post_local_exec(json!({
            "host":named,"wsl_cwd":guest,"command":"pwd; cat project.txt","force":true
        })),
        200,
    );
    for (result, namespace) in [(&host_result, "host"), (&guest_result, "wsl")] {
        assert_eq!(result["exit_code"], 0, "{result}");
        assert_eq!(result["startup_directory"]["namespace"], namespace);
        assert_eq!(
            result["stdout"]
                .as_str()
                .unwrap()
                .lines()
                .collect::<Vec<_>>(),
            [guest, "wsl-marker"],
            "{result}"
        );
        eprintln!(
            "WSL {namespace}: configured={:?}, actual={guest}",
            result["startup_directory"]["path"]
        );
    }

    let missing = format!("{guest}/missing-cwd");
    let relative = decode(
        daemon.post_local_exec(json!({
            "host":named,"wsl_cwd":"relative","command":"echo MUST_NOT_RUN","force":true
        })),
        400,
    );
    assert!(
        relative["error"]
            .as_str()
            .unwrap()
            .contains("absolute WSL path"),
        "{relative}"
    );
    let failed = decode(
        daemon.post_local_exec(json!({
            "host":named,"wsl_cwd":missing,"command":"echo MUST_NOT_RUN","force":true
        })),
        200,
    );
    assert_eq!(failed["exit_code"], 125, "{failed}");
    assert_eq!(failed["stdout"], "", "{failed}");
    assert!(
        failed["stderr"]
            .as_str()
            .unwrap()
            .contains("could not enter WSL working directory"),
        "{failed}"
    );

    let mut mcp = McpSession::start(&daemon);
    let reply = mcp_call(
        &mut mcp,
        1,
        "resident_session_open",
        json!({"host":named,"wsl_cwd":guest,"force":true}),
    );
    let session = mcp_result(&reply);
    assert_eq!(session["startup_directory"]["path"], guest, "{reply}");
    let id = &session["id"];
    let reply = mcp_call(
        &mut mcp,
        2,
        "resident_session_exec",
        json!({"session_id":id,"command":"pwd","force":true}),
    );
    assert_eq!(
        mcp_result(&reply)["stdout"].as_str().unwrap().trim(),
        guest,
        "{reply}"
    );
    let reply = mcp_call(
        &mut mcp,
        3,
        "resident_session_close",
        json!({"session_id":id}),
    );
    mcp_result(&reply);
    let reply = mcp_call(
        &mut mcp,
        4,
        "resident_session_open",
        json!({"host":named,"wsl_cwd":missing,"force":true}),
    );
    assert_eq!(reply["result"]["isError"], true, "{reply}");
    assert!(
        result_text(&reply).contains("could not enter WSL working directory"),
        "{reply}"
    );
}
