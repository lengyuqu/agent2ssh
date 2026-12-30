#![cfg(feature = "daemon")]

//! Cross-process local tasks, using separate daemon ports, configs and effects.
use std::{
    io::{BufRead, BufReader, ErrorKind, Write},
    net::{TcpListener, TcpStream},
    process::Command,
    thread,
    time::{Duration, Instant},
};

use base64::{engine::general_purpose::STANDARD, Engine};
use reqwest::{blocking::Response, Method};
use serde_json::{json, Value};

mod common;
use common::daemon::{McpSession, TestDaemon, MCP_SOURCE};

const ROUTE: &str = "/local-tasks";

fn shell_host() -> &'static str {
    if cfg!(windows) {
        "local:pwsh"
    } else {
        "local:sh"
    }
}

fn script(windows: &'static str, unix: &'static str) -> &'static str {
    if cfg!(windows) {
        windows
    } else {
        unix
    }
}

fn api(daemon: &TestDaemon, method: Method, path: &str, body: Option<&Value>) -> Response {
    let mut request = daemon
        .client()
        .request(method, daemon.url(path))
        .bearer_auth(&daemon.token);
    if let Some(body) = body {
        request = request.json(body);
    }
    request.send().expect("send daemon request")
}

fn read(response: Response, status: u16) -> Value {
    let actual = response.status();
    let body = response.text().expect("read daemon response");
    assert_eq!(actual, status, "{body}");
    serde_json::from_str(&body).unwrap_or_else(|error| panic!("{error}: {body}"))
}

fn post(daemon: &TestDaemon, path: &str, body: Value) -> Value {
    read(api(daemon, Method::POST, path, Some(&body)), 200)
}

fn get(daemon: &TestDaemon, path: &str) -> Value {
    read(api(daemon, Method::GET, path, None), 200)
}

fn start_body(daemon: &TestDaemon, key: &str, command: &str) -> Value {
    json!({"request_id":key,"host":shell_host(),"cwd":daemon.dir,"command":command,"force":true})
}

fn task_id(body: &Value) -> &str {
    body["task_id"].as_str().expect("task_id")
}

fn wait_for(mut predicate: impl FnMut() -> Option<Value>) -> Value {
    let deadline = Instant::now() + Duration::from_secs(25);
    while Instant::now() < deadline {
        if let Some(value) = predicate() {
            return value;
        }
        thread::sleep(Duration::from_millis(40));
    }
    panic!("local task condition did not become true");
}

fn terminal(daemon: &TestDaemon, id: &str) -> Value {
    wait_for(|| {
        let result = get(daemon, &format!("{ROUTE}/{id}/result"));
        (result["finished"] == true).then_some(result)
    })
}

fn shut_down(daemon: &mut TestDaemon) {
    #[cfg(windows)]
    post(daemon, "/shutdown", json!({"expect_pid":daemon.child.id()}));
    #[cfg(unix)]
    assert_eq!(
        unsafe { libc::kill(daemon.child.id() as i32, libc::SIGTERM) },
        0
    );
    wait_for(|| {
        daemon
            .child
            .try_wait()
            .unwrap()
            .map(|status| json!(status.success()))
    });
    assert!(daemon.child.wait().unwrap().success());
}

fn lookup(daemon: &TestDaemon, key: &str) -> Value {
    let response = daemon
        .client()
        .get(daemon.url("/local-tasks/lookup"))
        .bearer_auth(&daemon.token)
        .query(&[("request_id", key)])
        .send()
        .unwrap();
    read(response, 200)
}

fn mcp(session: &mut McpSession, input: Value) -> Value {
    session.call(1, "local_task", input);
    let response = session.next_response();
    assert_ne!(response["result"]["isError"], true, "{response}");
    assert!(
        response["result"]["structuredContent"].is_object(),
        "{response}"
    );
    response["result"]["structuredContent"].clone()
}

fn cli(daemon: &TestDaemon, arguments: &[&str]) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .env(agent2ssh::store::CONFIG_DIR_ENV, &daemon.dir)
        .env("AGENT2SSH_DAEMON_ADDR", &daemon.addr)
        .current_dir(&daemon.dir)
        .args(["local", "task"])
        .args(arguments)
        .arg("--json")
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

fn poll(
    daemon: &TestDaemon,
    id: &str,
    stdout_offset: u64,
    stderr_offset: u64,
    max: usize,
) -> Value {
    post(
        daemon,
        &format!("{ROUTE}/{id}/output"),
        json!({"stdout_offset":stdout_offset,"stderr_offset":stderr_offset,"max_bytes":max}),
    )
}

fn bytes(page: &Value) -> Vec<u8> {
    STANDARD
        .decode(page["content_base64"].as_str().unwrap())
        .unwrap()
}

#[test]
fn streams_before_completion_and_outlives_mcp_with_cli_recovery() {
    let daemon = TestDaemon::start("local-task-live");
    let mut session = McpSession::start(&daemon);
    let project = daemon.dir.join("项目 [one] & two");
    std::fs::create_dir(&project).unwrap();
    let command = script(
        "Add-Content -LiteralPath effect.txt x; [Console]::Out.Write('first'); [Console]::Out.Flush(); [Console]::Error.Write('early-err'); [Console]::Error.Flush(); while (!(Test-Path -LiteralPath release)) { Start-Sleep -Milliseconds 100 }; [Console]::Out.Write('last'); exit 7",
        "echo x >> effect.txt; printf first; printf early-err >&2; while [ ! -f release ]; do sleep 0.1; done; printf last; exit 7",
    );
    let started = mcp(
        &mut session,
        json!({"action":"start","host":shell_host(),"command":command,"request_id":"live", "cwd":project,"force":true}),
    );
    let id = task_id(&started);
    let first = wait_for(|| {
        let page = mcp(&mut session, json!({"action":"poll","task_id":id}));
        assert_ne!(
            page["finished"],
            true,
            "unexpected completion before release: {}",
            get(&daemon, &format!("{ROUTE}/{id}/result"))
        );
        (page["stdout"]["total_bytes"] == 5 && page["stderr"]["total_bytes"] == 9).then_some(page)
    });
    assert_eq!(first["finished"], false, "{first}");
    assert_eq!(bytes(&first["stdout"]), b"first");
    assert_eq!(bytes(&first["stderr"]), b"early-err");
    session.call(2, "local_task", json!({"action":"start","host":shell_host(),"command":command,"request_id":"live", "cwd":project,"force":true,"timeout_secs":71}));
    let conflict = session.next_response();
    assert_eq!(conflict["result"]["isError"], true, "{conflict}");
    assert_eq!(
        conflict["result"]["structuredContent"]["error"]["code"],
        "task_request_conflict"
    );
    drop(session);
    let found = cli(&daemon, &["lookup", "live", "--source", MCP_SOURCE]);
    assert_eq!(task_id(&found["task"]), id, "{found}");
    assert_eq!(cli(&daemon, &["status", id])["finished"], false);
    assert_eq!(
        cli(&daemon, &["list"])["tasks"].as_array().unwrap().len(),
        1
    );
    assert!(get(&daemon, "/tasks")["tasks"]
        .as_array()
        .unwrap()
        .is_empty());
    std::fs::write(project.join("release"), b"").unwrap();
    let result = terminal(&daemon, id);
    assert_eq!(result["status"], "failed", "{result}");
    assert_eq!(cli(&daemon, &["result", id])["result"]["exit_code"], 7);
    assert_eq!(cli(&daemon, &["stop", id])["status"], "failed");
    let next = cli(
        &daemon,
        &["poll", id, "--stdout-offset", "5", "--stderr-offset", "9"],
    );
    assert_eq!(bytes(&next["stdout"]), b"last");
    assert!(bytes(&next["stderr"]).is_empty());
    assert_eq!(
        std::fs::read_to_string(project.join("effect.txt"))
            .unwrap()
            .lines()
            .count(),
        1
    );
    let cli_start = cli(
        &daemon,
        &[
            "start",
            "--host",
            shell_host(),
            "--request-id",
            "cli-owned",
            "--cwd",
            ".",
            "--force",
            "echo cli-start",
        ],
    );
    assert_eq!(
        terminal(&daemon, task_id(&cli_start))["status"],
        "succeeded"
    );
    assert_eq!(
        cli(&daemon, &["lookup", "cli-owned"])["task"]["task_id"],
        cli_start["task_id"]
    );
}

#[test]
fn lost_response_concurrent_matching_ids_conflict_and_restart_never_replay() {
    let mut daemon = TestDaemon::start("local-task-recovery");
    let command = script("Add-Content effect.txt x", "echo x >> effect.txt");
    let body = start_body(&daemon, "lost id &? 中文", command);
    let encoded = body.to_string();
    let mut disconnected = TcpStream::connect(&daemon.addr).unwrap();
    write!(disconnected, "POST {ROUTE} HTTP/1.1\r\nHost: {}\r\nAuthorization: Bearer {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{encoded}", daemon.addr, daemon.token, encoded.len()).unwrap();
    let original = wait_for(|| {
        let found = lookup(&daemon, "lost id &? 中文");
        (found["state"] == "available").then_some(found)
    });
    drop(disconnected); // The start response is never read.
    let id = task_id(&original["task"]).to_owned();

    thread::scope(|scope| {
        let threads: Vec<_> = (0..12)
            .map(|_| scope.spawn(|| post(&daemon, ROUTE, body.clone())))
            .collect();
        for call in threads {
            let outcome = call.join().unwrap();
            assert_eq!(task_id(&outcome), id);
            assert_eq!(outcome["created"], false);
        }
    });
    let conflict = |changed: &Value| read(api(&daemon, Method::POST, ROUTE, Some(changed)), 409);
    let mut changed = body.clone();
    changed["timeout_secs"] = json!(71);
    assert_eq!(conflict(&changed)["code"], "task_request_conflict");
    changed = body.clone();
    changed["cwd"] = json!(std::env::temp_dir());
    assert_eq!(conflict(&changed)["code"], "task_request_conflict");
    assert_eq!(terminal(&daemon, &id)["status"], "succeeded");

    shut_down(&mut daemon);
    daemon.child = TestDaemon::spawn(&daemon.dir, &daemon.addr);
    daemon.wait_until_serving().unwrap();
    let found = lookup(&daemon, "lost id &? 中文");
    assert_eq!(found["state"], "result_unavailable", "{found}");
    assert_eq!(found["task_id"], id);
    assert_eq!(found["outcome_unknown"], true);
    assert_eq!(
        read(api(&daemon, Method::POST, ROUTE, Some(&body)), 409)["code"],
        "task_daemon_restarted"
    );
    assert_eq!(lookup(&daemon, "never seen")["outcome_unknown"], true);
    assert_eq!(
        std::fs::read_to_string(daemon.dir.join("effect.txt"))
            .unwrap()
            .lines()
            .count(),
        1
    );
}

#[test]
fn output_pages_keep_raw_utf8_bytes_and_account_for_evicted_prefixes() {
    let daemon = TestDaemon::start("local-task-bytes");
    let command = script(
        "[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); [Console]::Out.Write(('中' * 370000)); [Console]::Error.Write(('文' * 371000))",
        "awk 'BEGIN { for (i=0;i<370000;i++) printf \"中\"; for (i=0;i<371000;i++) printf \"文\" > \"/dev/stderr\" }'",
    );
    let mut body = start_body(&daemon, "binary", command);
    body["max_output_bytes"] = json!(64);
    let metadata = post(&daemon, ROUTE, body);
    let id = task_id(&metadata);
    let result = terminal(&daemon, id);
    assert_eq!(result["status"], "succeeded", "{result}");
    assert_eq!(result["stdout_bytes"], 1_110_000);
    assert_eq!(result["stderr_bytes"], 1_113_000);
    assert_eq!(result["result"]["truncated"], true);
    let first = poll(&daemon, id, 0, 0, 1);
    assert_eq!(poll(&daemon, id, 0, 0, 1), first);
    let mut offsets = [0, 0];
    let expected = ["中".repeat(370000), "文".repeat(371000)];
    loop {
        let page = poll(&daemon, id, offsets[0], offsets[1], 65536);
        for (index, stream) in ["stdout", "stderr"].into_iter().enumerate() {
            let part = &page[stream];
            assert_eq!(part["gap"], offsets[index] == 0);
            assert_eq!(
                part["retained_from"].as_u64().unwrap(),
                expected[index].len() as u64 - 1048576
            );
            let begin = part["offset"].as_u64().unwrap() as usize;
            let end = part["next_offset"].as_u64().unwrap() as usize;
            assert_eq!(bytes(part), expected[index].as_bytes()[begin..end]);
            offsets[index] = end as u64;
        }
        if page["stdout"]["has_more"] == false && page["stderr"]["has_more"] == false {
            break;
        }
    }
    assert_eq!(offsets, [1_110_000, 1_113_000]);
}

#[test]
fn approval_rejection_and_preapproval_stop_have_zero_effects() {
    let daemon = TestDaemon::start("local-task-approval");
    std::fs::write(
        daemon.dir.join("approval_policies.toml"),
        format!(
            r#"
[[policies]]
name = "fixture approval"
hosts = ["{}"]
command_pattern = "*approval-effect*"
requires_approval = true
"#,
            shell_host()
        ),
    )
    .unwrap();
    let command = script("Add-Content approval-effect x", "echo x >> approval-effect");
    for key in ["reject", "cancel"] {
        let mut body = start_body(&daemon, key, command);
        body["force"] = json!(false);
        let metadata = post(&daemon, ROUTE, body);
        let id = task_id(&metadata);
        let card = wait_for(|| {
            let cards = get(&daemon, "/approvals");
            cards
                .as_array()
                .unwrap()
                .iter()
                .find(|card| card["status"] == "pending")
                .cloned()
        });
        assert_eq!(
            get(&daemon, &format!("{ROUTE}/{id}"))["status"],
            "waiting_approval"
        );
        if key == "reject" {
            post(
                &daemon,
                &format!("/approvals/{}/reject", card["id"].as_str().unwrap()),
                json!({}),
            );
        } else {
            post(&daemon, &format!("{ROUTE}/{id}/stop"), json!({}));
        }
        let result = terminal(&daemon, id);
        assert_eq!(
            result["status"],
            if key == "reject" {
                "rejected"
            } else {
                "cancelled"
            },
            "{result}"
        );
        assert_eq!(result["dispatched"], false);
        assert_eq!(
            post(&daemon, &format!("{ROUTE}/{id}/stop"), json!({}))["status"],
            result["status"]
        );
        assert!(!daemon.dir.join("approval-effect").exists());
    }
}

#[test]
fn approval_dispatch_uses_the_original_environment_snapshot() {
    let environment = |value: &str| {
        format!(
            r#"
[[environment]]
id = "frozen-task"
base = "{}"
[environment.env]
A2S_TASK_ENV = "{value}"
"#,
            script("pwsh", "sh")
        )
    };
    let daemon = TestDaemon::start_with_environments("local-task-frozen", &environment("original"));
    std::fs::write(
        daemon.dir.join("approval_policies.toml"),
        r#"
[[policies]]
name = "freeze task environment"
hosts = ["local:frozen-task"]
command_pattern = "*snapshot-effect*"
requires_approval = true
"#,
    )
    .unwrap();
    let command = script(
        "Add-Content snapshot-effect $env:A2S_TASK_ENV",
        "echo \"$A2S_TASK_ENV\" >> snapshot-effect",
    );
    let mut body = start_body(&daemon, "frozen", command);
    body["host"] = json!("local:frozen-task");
    body["force"] = json!(false);

    // Race the first insert itself, while the winning task cannot dispatch.
    let requests = thread::scope(|scope| {
        let threads: Vec<_> = (0..12)
            .map(|_| scope.spawn(|| post(&daemon, ROUTE, body.clone())))
            .collect();
        threads
            .into_iter()
            .map(|call| call.join().unwrap())
            .collect::<Vec<_>>()
    });
    let first = requests
        .iter()
        .find(|reply| reply["created"] == true)
        .expect("one task was created");
    let id = task_id(first);
    assert_eq!(
        requests
            .iter()
            .filter(|reply| reply["created"] == true)
            .count(),
        1
    );
    assert!(requests.iter().all(|reply| task_id(reply) == id));
    let approval = wait_for(|| {
        let cards = get(&daemon, "/approvals");
        cards
            .as_array()
            .unwrap()
            .iter()
            .find(|card| card["status"] == "pending")
            .cloned()
    });
    std::fs::write(
        daemon
            .dir
            .join(agent2ssh::local_environments::ENVIRONMENTS_FILE),
        environment("changed-to-a-longer-value"),
    )
    .unwrap();
    let changed = read(api(&daemon, Method::POST, ROUTE, Some(&body)), 409);
    assert_eq!(changed["code"], "task_request_conflict");
    assert_eq!(lookup(&daemon, "frozen")["task"]["task_id"], id);
    assert!(!daemon.dir.join("snapshot-effect").exists());

    post(
        &daemon,
        &format!("/approvals/{}/approve", approval["id"].as_str().unwrap()),
        json!({}),
    );
    let result = terminal(&daemon, id);
    assert_eq!(result["status"], "succeeded", "{result}");
    assert_eq!(
        std::fs::read_to_string(daemon.dir.join("snapshot-effect"))
            .unwrap()
            .trim(),
        "original"
    );
}

#[test]
fn timeout_keeps_output_and_confirms_process_stop() {
    let daemon = TestDaemon::start("local-task-timeout");
    let command = script(
        "[Console]::Out.Write('early'); Start-Sleep -Seconds 20",
        "printf early; sleep 20",
    );
    let mut body = start_body(&daemon, "timeout", command);
    body["timeout_secs"] = json!(3);
    let metadata = post(&daemon, ROUTE, body);
    let id = task_id(&metadata);
    let result = terminal(&daemon, id);
    assert_eq!(result["status"], "timed_out", "{result}");
    assert_eq!(result["error"]["details"]["process_stopped"], true);
    assert_eq!(bytes(&poll(&daemon, id, 0, 0, 64)["stdout"]), b"early");
}

#[test]
fn daemon_shutdown_reaps_a_running_shell_before_exit() {
    let mut daemon = TestDaemon::start("local-task-shutdown");
    let command = script(
        "[Console]::Out.WriteLine($PID); Start-Sleep -Seconds 25",
        "echo $$; sleep 25",
    );
    let metadata = post(&daemon, ROUTE, start_body(&daemon, "shutdown", command));
    let id = task_id(&metadata);
    let pid = wait_for(|| {
        let page = poll(&daemon, id, 0, 0, 64);
        let data = bytes(&page["stdout"]);
        let pid = std::str::from_utf8(&data)
            .ok()?
            .trim()
            .parse::<u32>()
            .ok()?;
        Some(json!(pid))
    });
    let pid: u32 = serde_json::from_value(pid).unwrap();
    #[cfg(windows)]
    assert!(windows_pid_running(pid));
    #[cfg(unix)]
    assert_eq!(unsafe { libc::kill(pid as i32, 0) }, 0);
    shut_down(&mut daemon);
    #[cfg(windows)]
    assert!(!windows_pid_running(pid));
    #[cfg(unix)]
    assert_ne!(unsafe { libc::kill(pid as i32, 0) }, 0);
}

#[test]
fn mcp_and_cli_discover_capability_before_posting_to_an_older_daemon() {
    let daemon = TestDaemon::start("local-task-old-client-config");
    let old = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = old.local_addr().unwrap().to_string();
    old.set_nonblocking(true).unwrap();
    let server = thread::spawn(move || {
        for _ in 0..2 {
            let deadline = Instant::now() + Duration::from_secs(12);
            let mut socket = loop {
                match old.accept() {
                    Ok((socket, _)) => break socket,
                    Err(error)
                        if error.kind() == ErrorKind::WouldBlock && Instant::now() < deadline =>
                    {
                        thread::sleep(Duration::from_millis(10));
                    }
                    Err(error) => panic!("expected a capability probe: {error}"),
                }
            };
            socket.set_nonblocking(false).unwrap();
            socket
                .set_read_timeout(Some(Duration::from_secs(3)))
                .unwrap();
            let mut reader = BufReader::new(&socket);
            let mut first = String::new();
            reader.read_line(&mut first).unwrap();
            assert!(first.starts_with("GET /health "), "{first}");
            loop {
                let mut header = String::new();
                if reader.read_line(&mut header).unwrap() == 0 || header == "\r\n" {
                    break;
                }
            }
            let body = r#"{"capabilities":["exec.tasks"]}"#;
            write!(socket, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
        }
        thread::sleep(Duration::from_millis(200));
        assert_eq!(old.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
    });

    let mut session = McpSession::start_in(&daemon.dir, &addr);
    session.call(
        1,
        "local_task",
        json!({"action":"start", "host":shell_host(), "command":"echo marker", "request_id":"old"}),
    );
    let mcp = session.next_response();
    assert_eq!(mcp["result"]["isError"], true, "{mcp}");
    assert!(mcp.to_string().contains("local.tasks"), "{mcp}");
    let cli = Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .env(agent2ssh::store::CONFIG_DIR_ENV, &daemon.dir)
        .env("AGENT2SSH_DAEMON_ADDR", &addr)
        .args([
            "local",
            "task",
            "start",
            "--host",
            shell_host(),
            "--request-id",
            "old",
            "echo marker",
        ])
        .output()
        .unwrap();
    assert!(!cli.status.success());
    assert!(String::from_utf8_lossy(&cli.stderr).contains("daemon lacks local.tasks"));
    server.join().unwrap();
}

#[cfg(windows)]
fn windows_pid_running(pid: u32) -> bool {
    use windows_sys::Win32::{
        Foundation::{CloseHandle, WAIT_TIMEOUT},
        System::Threading::{OpenProcess, WaitForSingleObject, PROCESS_SYNCHRONIZE},
    };
    unsafe {
        let process = OpenProcess(PROCESS_SYNCHRONIZE, 0, pid);
        if process.is_null() {
            let error = std::io::Error::last_os_error();
            assert_eq!(
                error.raw_os_error(),
                Some(87),
                "OpenProcess({pid}): {error}"
            );
            return false;
        }
        let alive = WaitForSingleObject(process, 0) == WAIT_TIMEOUT;
        CloseHandle(process);
        alive
    }
}

#[cfg(windows)]
#[test]
fn windows_job_reaps_grandchildren_when_stopped_or_leader_exits() {
    let daemon = TestDaemon::start("local-task-windows-tree");
    std::fs::write(daemon.dir.join("child.ps1"), r#"
$grand = Start-Process -FilePath (Join-Path $PSHOME 'pwsh.exe') -ArgumentList '-NoProfile -NonInteractive -Command "Start-Sleep -Seconds 30"' -PassThru -NoNewWindow
Set-Content pids.txt "$PID $($grand.Id)"
Start-Sleep -Seconds 35
"#).unwrap();
    for (key, finish) in [
        ("stop-tree", "Start-Sleep -Seconds 35"),
        ("after-exit", "exit 0"),
    ] {
        let _ = std::fs::remove_file(daemon.dir.join("pids.txt"));
        let _ = std::fs::remove_file(daemon.dir.join("release"));
        let command = format!("Start-Process -FilePath (Join-Path $PSHOME 'pwsh.exe') -ArgumentList '-NoProfile -File child.ps1' -NoNewWindow; while (!(Test-Path release)) {{ Start-Sleep -Milliseconds 100 }}; {finish}");
        let metadata = post(&daemon, ROUTE, start_body(&daemon, key, &command));
        let id = task_id(&metadata);
        let pids = wait_for(|| {
            let text = std::fs::read_to_string(daemon.dir.join("pids.txt")).ok()?;
            let pids: Vec<u32> = text
                .split_whitespace()
                .filter_map(|part| part.parse().ok())
                .collect();
            (pids.len() == 2).then(|| json!(pids))
        });
        let pids: Vec<u32> = serde_json::from_value(pids).unwrap();
        assert!(pids.iter().copied().all(windows_pid_running), "{pids:?}");
        if key == "stop-tree" {
            cli(&daemon, &["stop", id]);
        } else {
            std::fs::write(daemon.dir.join("release"), b"").unwrap();
        }
        let result = terminal(&daemon, id);
        let expected = if key == "stop-tree" {
            "cancelled"
        } else {
            "succeeded"
        };
        assert_eq!(result["status"], expected, "{result}");
        assert!(
            pids.iter().copied().all(|pid| !windows_pid_running(pid)),
            "{pids:?}"
        );
    }
}

#[cfg(unix)]
#[test]
fn unix_stop_reaps_the_child_process_group() {
    let daemon = TestDaemon::start("local-task-unix-tree");
    let metadata = post(
        &daemon,
        ROUTE,
        start_body(&daemon, "unix-tree", "sleep 30 & echo $!; wait"),
    );
    let id = task_id(&metadata);
    let pid = wait_for(|| {
        let page = poll(&daemon, id, 0, 0, 64);
        let data = bytes(&page["stdout"]);
        let pid: i32 = std::str::from_utf8(&data).ok()?.trim().parse().ok()?;
        Some(json!(pid))
    });
    let pid = serde_json::from_value::<i32>(pid).unwrap();
    assert_eq!(unsafe { libc::kill(pid, 0) }, 0);
    post(&daemon, &format!("{ROUTE}/{id}/stop"), json!({}));
    let result = terminal(&daemon, id);
    assert_eq!(result["status"], "cancelled", "{result}");
    #[cfg(target_os = "linux")]
    assert!(
        std::fs::read_to_string(format!("/proc/{pid}/stat")).map_or(true, |stat| stat
            .rsplit_once(") ")
            .is_some_and(|(_, fields)| fields.starts_with("Z ")))
    );
    #[cfg(not(target_os = "linux"))]
    assert_ne!(unsafe { libc::kill(pid, 0) }, 0);
}

#[cfg(windows)]
#[test]
fn wsl_stop_checks_processes_inside_the_pinned_distribution() {
    let Some(distribution) = std::env::var_os("AGENT2SSH_TEST_LOCAL_TASK_WSL_DISTRO") else {
        eprintln!("SKIP WSL task test: AGENT2SSH_TEST_LOCAL_TASK_WSL_DISTRO is unset");
        return;
    };
    let distribution = distribution.to_str().unwrap();
    let daemon = TestDaemon::start("local-task-wsl-tree");
    let metadata = post(
        &daemon,
        ROUTE,
        json!({
            "host":format!("local:wsl:{distribution}"), "request_id":"wsl-tree", "force":true,
            "wsl_cwd":"/tmp", "command":"pwd; sleep 30 & printf 'A2S_PID=%s\\n' \"$!\"; wait",
        }),
    );
    let id = task_id(&metadata);
    let evidence = wait_for(|| {
        let page = poll(&daemon, id, 0, 0, 4096);
        let raw = bytes(&page["stdout"]);
        let text = std::str::from_utf8(&raw).ok()?;
        let pid = text
            .lines()
            .find_map(|line| line.strip_prefix("A2S_PID="))?;
        if pid.parse::<u32>().is_err() {
            return None;
        }
        assert!(text.lines().any(|line| line == "/tmp"), "{text}");
        Some(json!(pid))
    });
    let pid = evidence.as_str().unwrap();
    let check = || {
        let outcome = Command::new("wsl.exe").args(["-d", distribution, "--exec", "/bin/sh", "-c",
            "if [ ! -r /proc/$1/stat ]; then echo stopped; else read -r stat < /proc/$1/stat; rest=${stat##*) }; case $rest in 'Z '*) echo stopped;; *) echo live;; esac; fi", "a2s-wsl-check", pid]).output().unwrap();
        assert!(
            outcome.status.success(),
            "{}",
            String::from_utf8_lossy(&outcome.stderr)
        );
        String::from_utf8(outcome.stdout).unwrap().trim().to_owned()
    };
    assert_eq!(check(), "live");
    post(&daemon, &format!("{ROUTE}/{id}/stop"), json!({}));
    let result = terminal(&daemon, id);
    assert_eq!(result["status"], "cancelled", "{result}");
    assert_eq!(result["error"]["details"]["process_stopped"], true);
    assert_eq!(check(), "stopped");
}
