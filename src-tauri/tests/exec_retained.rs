//! An exec on a host somebody asked to keep connected runs on that connection.
//!
//! `ssh_connect` has always kept a connection open and watched it, but nothing
//! ever used it: every exec, SFTP transfer and session dialled its own. These
//! tests run against a real sshd and pin what changed — an exec on a retained
//! connection opens a *channel*, not a connection — and, as importantly, what
//! must not: a command that times out must not take the connection (or anyone
//! else's command on it) down, and a connection that has died must fall back to
//! a fresh one instead of failing the exec.
//!
//! How reuse is proved rather than assumed: the host profile points at a small
//! TCP proxy that counts the connections it accepts, so "no new connection" is a
//! number, not an inference from timing. The same proxy can sever or silence the
//! connections it already carries, which is how a dead retained connection is
//! produced on demand.
//!
//! Skipped unless `AGENT2SSH_TEST_SSH_PORT` names a reachable sshd — the same
//! variables as `exec_fixture.rs` (`AGENT2SSH_TEST_SSH_HOST`, `_USER`, `_KEY`).
//! Key authentication only: the suite has to run without the credential store.

mod common;
use common::ssh_proxy::Proxy;

use std::path::PathBuf;
use std::time::{Duration, Instant};

use agent2ssh::core::exec_ssh_core;
use agent2ssh::store::CONFIG_DIR_ENV;
use agent2ssh::types::{ExecRequest, ExecResult};
use agent2ssh::{connect_host, disconnect_host, ExecTimedOut};

/// A real sshd and the key that opens it, from the same variables
/// `exec_fixture.rs` reads.
struct Target {
    host: String,
    port: u16,
    user: String,
    key: String,
}

fn target() -> Option<Target> {
    let port = std::env::var("AGENT2SSH_TEST_SSH_PORT")
        .ok()
        .and_then(|raw| raw.trim().parse::<u16>().ok())
        .filter(|port| *port != 0)?;
    // Key auth only: a password would route through the credential store, whose
    // state is process-global and not what is under test here.
    let key = std::env::var("AGENT2SSH_TEST_SSH_KEY")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())?;
    Some(Target {
        host: std::env::var("AGENT2SSH_TEST_SSH_HOST").unwrap_or_else(|_| "127.0.0.1".to_string()),
        port,
        user: std::env::var("AGENT2SSH_TEST_SSH_USER").unwrap_or_else(|_| "root".to_string()),
        key,
    })
}

fn skip() {
    eprintln!(
        "skipping: set AGENT2SSH_TEST_SSH_PORT and AGENT2SSH_TEST_SSH_KEY \
         (see src-tauri/tests/exec_fixture.rs) to run against a real sshd"
    );
}

/// A throwaway config dir holding exactly one host, `fixture`, that goes
/// through `proxy`. `~/.agent2ssh` is never touched.
fn isolated_config(target: &Target, proxy: &Proxy, label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "a2s-exec-retained-{label}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).expect("create the config dir");
    let hosts = serde_json::json!({
        "schema_version": 1,
        "hosts": [{
            "name": "fixture",
            "host": "127.0.0.1",
            "port": proxy.port,
            "user": target.user,
            "key_path": target.key,
        }],
    });
    std::fs::write(
        dir.join("hosts.json"),
        serde_json::to_vec_pretty(&hosts).unwrap(),
    )
    .expect("write hosts.json");
    std::env::set_var(CONFIG_DIR_ENV, &dir);
    dir
}

/// Everything a test holds, torn down in order: the retained connection first
/// (it is process-global state), then the config dir.
struct Rig {
    proxy: Proxy,
    dir: PathBuf,
}

impl Rig {
    fn new(label: &str) -> Option<Self> {
        let Some(target) = target() else {
            // CI sets this so a mis-wired fixture fails instead of passing by
            // running nothing.
            assert!(
                std::env::var("AGENT2SSH_TEST_REQUIRE_SSH").as_deref() != Ok("1"),
                "AGENT2SSH_TEST_REQUIRE_SSH=1 but AGENT2SSH_TEST_SSH_PORT / _KEY are not both set"
            );
            skip();
            return None;
        };
        let proxy = Proxy::start(&target.host, target.port);
        let dir = isolated_config(&target, &proxy, label);
        Some(Self { proxy, dir })
    }
}

impl Drop for Rig {
    fn drop(&mut self) {
        // Drop runs inside the test's own runtime, where blocking on another one
        // panics. A thread of its own has no runtime around it. Skipping this
        // would leave the retained connection in the process-global table, and
        // the next test's `connect_host("fixture")` would find it and return
        // early instead of connecting.
        let _ = std::thread::spawn(|| {
            if let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                let _ = runtime.block_on(disconnect_host("fixture"));
            }
        })
        .join();
        common::restore_default_config_env();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn request(command: &str, timeout_secs: u64) -> ExecRequest {
    ExecRequest {
        host: "fixture".to_string(),
        command: command.to_string(),
        // Benign commands; `force` keeps the suite off the risk classifier.
        force: true,
        timeout_secs: Some(timeout_secs),
        stdin: None,
        max_output_bytes: None,
        reason: Some("exec retained test".to_string()),
        change_id: None,
        side_effect: None,
        source: Some("test".to_string()),
    }
}

async fn run(command: &str) -> ExecResult {
    exec_ssh_core(request(command, 30))
        .await
        .unwrap_or_else(|error| panic!("`{command}` failed: {error:#}"))
}

#[tokio::test]
#[serial_test::serial]
async fn bound_snapshot_connects_to_captured_route_after_live_change() {
    let Some(rig) = Rig::new("bound-fresh") else {
        return;
    };
    let snapshot = std::sync::Arc::new(agent2ssh::store::load_config().unwrap());
    let mut changed = (*snapshot).clone();
    changed.hosts[0].port = Some(1);
    agent2ssh::store::save_config(&changed).unwrap();
    let result = agent2ssh::core::exec_ssh_core_with_snapshot(
        request("echo bound-fresh", 30),
        agent2ssh::ws_drain::ShutdownToken::new(),
        snapshot,
    )
    .await
    .expect("fresh connection must use snapshot rather than changed live port");
    assert_eq!(result.stdout.trim(), "bound-fresh");
    assert_eq!(rig.proxy.accepted(), 1);
}

/// A bound execution must use the captured route even if hosts.json changes before connect.
/// The retained connection, when present, must be matched against that same snapshot.
#[tokio::test]
#[serial_test::serial]
async fn bound_snapshot_survives_live_route_change_and_reuses_matching_connection() {
    let Some(rig) = Rig::new("bound-snapshot") else {
        return;
    };
    connect_host("fixture").await.expect("retain fixture");
    assert_eq!(rig.proxy.accepted(), 1);
    let snapshot = std::sync::Arc::new(agent2ssh::store::load_config().unwrap());
    let mut changed = (*snapshot).clone();
    changed.hosts[0].port = Some(1);
    agent2ssh::store::save_config(&changed).unwrap();
    let result = agent2ssh::core::exec_ssh_core_with_snapshot(
        request("echo bound-snapshot", 30),
        agent2ssh::ws_drain::ShutdownToken::new(),
        snapshot,
    )
    .await
    .expect("snapshot execution must not use changed live port");
    assert_eq!(result.stdout.trim(), "bound-snapshot");
    assert_eq!(
        rig.proxy.accepted(),
        1,
        "matching retained connection must be reused"
    );
}

#[tokio::test]
#[serial_test::serial]
async fn an_exec_without_a_retained_connection_dials_its_own() {
    let Some(rig) = Rig::new("baseline") else {
        return;
    };

    for round in 1..=3 {
        let result = run("echo baseline").await;
        assert_eq!(result.stdout.trim(), "baseline");
        // The behavior reuse is built on top of, unchanged: no retention, no
        // lending — one connection per exec.
        assert_eq!(rig.proxy.accepted(), round, "after exec {round}");
    }
}

#[tokio::test]
#[serial_test::serial]
async fn execs_on_a_retained_connection_open_channels_not_connections() {
    let Some(rig) = Rig::new("reuse") else {
        return;
    };

    connect_host("fixture").await.expect("retain the host");
    assert_eq!(rig.proxy.accepted(), 1, "the retained connection");

    for round in 1..=6 {
        let result = run(&format!("echo round-{round}")).await;
        assert_eq!(result.exit_code, Some(0));
        assert_eq!(result.stdout.trim(), format!("round-{round}"));
    }
    assert_eq!(
        rig.proxy.accepted(),
        1,
        "six execs must ride the retained connection, not dial six more"
    );

    // Output and exit status still come back per command, not per connection.
    let failing = run("echo out; echo err >&2; exit 3").await;
    assert_eq!(failing.exit_code, Some(3));
    assert_eq!(failing.stdout.trim(), "out");
    assert_eq!(failing.stderr.trim(), "err");
    assert_eq!(rig.proxy.accepted(), 1);

    // Stdin goes into this command's channel, not into a neighbour's.
    let mut piped = request("cat", 30);
    piped.stdin = Some("through the retained connection".to_string());
    let result = exec_ssh_core(piped).await.expect("exec with stdin");
    assert_eq!(result.stdout, "through the retained connection");
    assert_eq!(rig.proxy.accepted(), 1);

    // Letting go of the connection returns to one connection per exec.
    disconnect_host("fixture").await.expect("disconnect");
    run("echo after-disconnect").await;
    assert_eq!(rig.proxy.accepted(), 2);
}

#[tokio::test]
#[serial_test::serial]
async fn concurrent_execs_share_one_connection_without_disturbing_each_other() {
    let Some(rig) = Rig::new("concurrent") else {
        return;
    };
    connect_host("fixture").await.expect("retain the host");

    // Each command switches its own view of the connection to non-blocking and
    // back while the others are mid-flight. Sharing the old session-wide
    // settings, one exec's teardown timeout or mode switch reaches the rest.
    let started = Instant::now();
    let runs = (0..6).map(|n| {
        tokio::spawn(async move {
            let result = run(&format!("sleep 1; echo concurrent-{n}")).await;
            (n, result)
        })
    });
    for handle in runs.collect::<Vec<_>>() {
        let (n, result) = handle.await.expect("exec task");
        assert_eq!(result.exit_code, Some(0), "exec {n}");
        assert_eq!(result.stdout.trim(), format!("concurrent-{n}"));
    }
    assert!(
        started.elapsed() < Duration::from_secs(4),
        "six one-second commands took {:?}: they were serialized",
        started.elapsed()
    );
    assert_eq!(rig.proxy.accepted(), 1, "all six shared the connection");
}

/// The reason a borrowed connection gets *views* of the settings rather than
/// the settings themselves. An exec that is waiting on its deadline polls its
/// channel without blocking; another exec finishing on the same connection used
/// to switch the connection to blocking reads and a 30 s teardown timeout, which
/// turned the first one's 3 s deadline into a 30 s wait. Commands that simply
/// print and exit cannot show this — data arriving ends the blocking read — so
/// the victim here is a command that prints nothing and has to be timed out.
#[tokio::test]
#[serial_test::serial]
async fn another_execs_teardown_does_not_stretch_a_deadline() {
    let Some(_rig) = Rig::new("deadline") else {
        return;
    };
    connect_host("fixture").await.expect("retain the host");

    let started = Instant::now();
    let victim = tokio::spawn(async { exec_ssh_core(request("sleep 30", 3)).await });
    // Let the victim settle into its non-blocking drain, then finish another
    // exec on the same connection: its teardown is what used to reach the victim.
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(run("echo bystander").await.stdout.trim(), "bystander");

    let error = victim
        .await
        .expect("victim task")
        .expect_err("`sleep 30` outlives a 3 s timeout");
    assert!(
        error.downcast_ref::<ExecTimedOut>().is_some(),
        "the victim must end in its own timeout, got: {error:#}"
    );
    assert!(
        started.elapsed() < Duration::from_secs(10),
        "a 3 s deadline took {:?}: another exec's teardown settings reached it",
        started.elapsed()
    );
}

#[tokio::test]
#[serial_test::serial]
async fn more_execs_than_the_server_allows_channels_still_all_run() {
    let Some(rig) = Rig::new("overflow") else {
        return;
    };
    connect_host("fixture").await.expect("retain the host");

    // sshd's MaxSessions defaults to 10. Fourteen at once cannot all get a
    // channel on one connection; the ones that cannot must dial their own
    // rather than fail, because nothing had been sent to the server for them.
    let runs = (0..14).map(|n| {
        tokio::spawn(async move {
            let result = run(&format!("sleep 2; echo overflow-{n}")).await;
            (n, result)
        })
    });
    for handle in runs.collect::<Vec<_>>() {
        let (n, result) = handle.await.expect("exec task");
        assert_eq!(result.exit_code, Some(0), "exec {n}");
        assert_eq!(result.stdout.trim(), format!("overflow-{n}"));
    }
    assert!(
        rig.proxy.accepted() > 1,
        "fourteen channels cannot all have fit on one connection"
    );
}

#[tokio::test]
#[serial_test::serial]
async fn a_timeout_closes_its_channel_and_leaves_the_connection_to_the_others() {
    let Some(rig) = Rig::new("timeout") else {
        return;
    };
    connect_host("fixture").await.expect("retain the host");

    // A neighbour mid-flight on the same connection while the other one times
    // out. A timeout used to abort the whole connection; on a shared one that
    // would take the neighbour down with it.
    let neighbour =
        tokio::spawn(async { run("echo neighbour-start; sleep 4; echo neighbour-done").await });

    let started = Instant::now();
    let error = exec_ssh_core(request("echo before-the-deadline; sleep 30", 2))
        .await
        .expect_err("the command outlives its timeout");
    assert!(
        started.elapsed() < Duration::from_secs(10),
        "the timeout did not bound the call: {:?}",
        started.elapsed()
    );
    let timed_out = error
        .downcast_ref::<ExecTimedOut>()
        .unwrap_or_else(|| panic!("a timeout must be the typed error, got: {error:#}"));
    assert!(
        timed_out.stdout.contains("before-the-deadline"),
        "the output printed before the deadline must survive: {:?}",
        timed_out.stdout
    );
    assert!(
        !timed_out.process_stopped,
        "closing a channel does not stop the remote process"
    );

    let neighbour = neighbour.await.expect("neighbour task");
    assert_eq!(neighbour.exit_code, Some(0));
    assert!(
        neighbour.stdout.contains("neighbour-done"),
        "the neighbour was cut off by the other command's timeout: {:?}",
        neighbour.stdout
    );

    // And the connection is still the retained one.
    assert_eq!(run("echo still-here").await.stdout.trim(), "still-here");
    assert_eq!(rig.proxy.accepted(), 1, "nothing had to reconnect");
}

#[tokio::test]
#[serial_test::serial]
async fn a_connection_the_peer_reset_falls_back_to_a_fresh_one() {
    let Some(rig) = Rig::new("reset") else {
        return;
    };
    connect_host("fixture").await.expect("retain the host");
    assert_eq!(run("echo before-reset").await.stdout.trim(), "before-reset");
    assert_eq!(rig.proxy.accepted(), 1);

    rig.proxy.sever_all();
    // Let the reset reach the client's reader task.
    tokio::time::sleep(Duration::from_millis(300)).await;

    // The command must run, not fail because the connection it would have used
    // is gone: nothing had been sent on it, so a new connection is safe.
    let result = run("echo after-reset").await;
    assert_eq!(result.exit_code, Some(0));
    assert_eq!(result.stdout.trim(), "after-reset");
    assert_eq!(rig.proxy.accepted(), 2, "the exec dialled its own");
}

#[tokio::test]
#[serial_test::serial]
async fn a_connection_gone_silent_is_given_up_on_quickly() {
    let Some(rig) = Rig::new("silent") else {
        return;
    };
    connect_host("fixture").await.expect("retain the host");
    assert_eq!(
        run("echo before-silence").await.stdout.trim(),
        "before-silence"
    );

    // No reset, no FIN: the connection just stops answering. Waiting out the
    // command's own timeout for it would make a half-dead retained connection
    // cost a minute per exec.
    rig.proxy.silence_existing();

    let started = Instant::now();
    let result = run("echo after-silence").await;
    assert_eq!(result.stdout.trim(), "after-silence");
    assert!(
        started.elapsed() < Duration::from_secs(15),
        "a silent retained connection cost {:?}; it must be abandoned after the \
         short channel-open bound, not the 30 s command timeout",
        started.elapsed()
    );
    assert_eq!(rig.proxy.accepted(), 2, "the exec dialled its own");

    // The abandoned connection is not offered again.
    let again = run("echo and-again").await;
    assert_eq!(again.stdout.trim(), "and-again");
    assert_eq!(rig.proxy.accepted(), 3);
}

/// What reuse is for, in numbers. Printed for a person, asserted only in the
/// direction that cannot be noise: a channel on a live connection is cheaper
/// than a connection.
#[tokio::test]
#[serial_test::serial]
async fn reuse_is_faster_than_dialling_each_time() {
    let Some(rig) = Rig::new("latency") else {
        return;
    };
    const ROUNDS: u32 = 15;

    let fresh_started = Instant::now();
    for _ in 0..ROUNDS {
        run("true").await;
    }
    let fresh = fresh_started.elapsed();
    assert_eq!(rig.proxy.accepted(), ROUNDS as usize);

    connect_host("fixture").await.expect("retain the host");
    let retained_started = Instant::now();
    for _ in 0..ROUNDS {
        run("true").await;
    }
    let retained = retained_started.elapsed();
    assert_eq!(rig.proxy.accepted(), ROUNDS as usize + 1);

    eprintln!(
        "per exec: {:?} dialling each time, {:?} on a retained connection ({:.1}x)",
        fresh / ROUNDS,
        retained / ROUNDS,
        fresh.as_secs_f64() / retained.as_secs_f64().max(f64::EPSILON)
    );
    assert!(
        retained < fresh,
        "{ROUNDS} execs took {retained:?} on a retained connection and {fresh:?} dialling each time"
    );
}

#[tokio::test]
#[serial_test::serial]
async fn cancelling_an_ordinary_sftp_transfer_does_not_close_the_retained_connection() {
    let Some(rig) = Rig::new("sftp-cancel") else {
        return;
    };
    connect_host("fixture").await.unwrap();
    let local = rig.dir.join("synthetic-upload");
    std::fs::File::create(&local)
        .unwrap()
        .set_len(16 * 1024 * 1024)
        .unwrap();
    let remote = format!("/tmp/a2s-cancel-{}", uuid::Uuid::new_v4());
    let transfer_id = uuid::Uuid::new_v4().to_string();
    let request = agent2ssh::types::SftpUploadRequest {
        host: "fixture".into(),
        local_path: local.to_string_lossy().into_owned(),
        remote_path: remote.clone(),
        resume: false,
        transfer_id: Some(transfer_id.clone()),
    };
    let transfer = tokio::spawn(agent2ssh::core::sftp_upload_core_with_source(
        request,
        Some("fixture".into()),
    ));
    let started = Instant::now();
    while !agent2ssh::sftp_transfer::cancel_transfer(&transfer_id) {
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "the supplied transfer ID never became cancellable"
        );
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    let other = run("echo independent-exec").await;
    assert_eq!(other.stdout.trim(), "independent-exec");
    let result = transfer.await.unwrap();
    assert!(result.is_err(), "the named transfer must be cancelled");
    assert!(
        !agent2ssh::sftp_transfer::cancel_transfer(&transfer_id),
        "finished transfer must unregister its ID"
    );
    if agent2ssh::core::sftp_stat_core("fixture", &remote, Some(5))
        .await
        .is_ok()
    {
        agent2ssh::core::sftp_remove_file_core("fixture", &remote, Some(5))
            .await
            .unwrap();
    }
    let after = run("echo after-cancel").await;
    assert_eq!(after.stdout.trim(), "after-cancel");
    assert_eq!(rig.proxy.accepted(), 1);
}

#[tokio::test]
#[serial_test::serial]
async fn sftp_does_not_borrow_a_connection_after_the_host_destination_changes() {
    let Some(rig) = Rig::new("sftp-profile") else {
        return;
    };
    let target = target().unwrap();
    connect_host("fixture").await.unwrap();
    let second = Proxy::start(&target.host, target.port);
    let path = rig.dir.join("hosts.json");
    let mut config: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    config["hosts"][0]["port"] = serde_json::json!(second.port);
    std::fs::write(&path, serde_json::to_vec_pretty(&config).unwrap()).unwrap();
    agent2ssh::core::sftp_stat_core("fixture", "/tmp", Some(5))
        .await
        .unwrap();
    assert_eq!(
        rig.proxy.accepted(),
        1,
        "old profile's retained connection must not be borrowed"
    );
    assert_eq!(
        second.accepted(),
        1,
        "SFTP must dial the edited destination"
    );
    connect_host("fixture").await.unwrap();
    agent2ssh::core::sftp_stat_core("fixture", "/tmp", Some(5))
        .await
        .unwrap();
    assert_eq!(
        second.accepted(),
        2,
        "explicit reconnect retains the edited destination for subsequent SFTP"
    );
}

#[tokio::test]
#[serial_test::serial]
async fn an_abandoned_sftp_caller_still_records_the_dispatched_transfer() {
    let Some(rig) = Rig::new("sftp-caller-abort") else {
        return;
    };
    connect_host("fixture").await.unwrap();
    let local = rig.dir.join("synthetic-abandoned-upload");
    std::fs::File::create(&local)
        .unwrap()
        .set_len(16 * 1024 * 1024)
        .unwrap();
    let remote = format!("/tmp/a2s-review-abort-{}", uuid::Uuid::new_v4());
    let id = uuid::Uuid::new_v4().to_string();
    let request = agent2ssh::types::SftpUploadRequest {
        host: "fixture".into(),
        local_path: local.to_string_lossy().into_owned(),
        remote_path: remote.clone(),
        resume: false,
        transfer_id: Some(id.clone()),
    };
    let request_task = tokio::spawn(agent2ssh::core::sftp_upload_core_with_source(
        request,
        Some("fixture-abandoned".into()),
    ));
    let start = Instant::now();
    while agent2ssh::sftp_transfer::active_count() == 0 {
        assert!(start.elapsed() < Duration::from_secs(5));
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    request_task.abort();
    let _ = request_task.await;
    agent2ssh::sftp_transfer::cancel_transfer(&id);
    loop {
        let audit = std::fs::read_to_string(rig.dir.join("audit.jsonl")).unwrap_or_default();
        let records = audit
            .lines()
            .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
            .filter(|record| {
                record["source"] == "fixture-abandoned" && record["action"] == "sftp_upload"
            })
            .count();
        if records == 1 {
            break;
        }
        assert!(
            start.elapsed() < Duration::from_secs(10),
            "dispatched transfer lost its audit when the caller exited"
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(agent2ssh::sftp_transfer::active_count(), 0);
    if agent2ssh::core::sftp_stat_core("fixture", &remote, Some(5))
        .await
        .is_ok()
    {
        agent2ssh::core::sftp_remove_file_core("fixture", &remote, Some(5))
            .await
            .unwrap();
    }
    assert_eq!(
        run("echo after-abandoned-transfer").await.stdout.trim(),
        "after-abandoned-transfer"
    );
    assert_eq!(rig.proxy.accepted(), 1);
}

#[tokio::test]
#[serial_test::serial]
async fn resumed_download_cancellation_preserves_final_file_and_same_destination_serializes() {
    let Some(rig) = Rig::new("sftp-download-publish") else {
        return;
    };
    connect_host("fixture").await.unwrap();
    let local = rig.dir.join("full-source");
    let payload = (0..2 * 1024 * 1024)
        .map(|i| (i % 251) as u8)
        .collect::<Vec<_>>();
    std::fs::write(&local, &payload).unwrap();
    let remote = format!("/tmp/a2s-review-download-{}", uuid::Uuid::new_v4());
    let upload = agent2ssh::types::SftpUploadRequest {
        host: "fixture".into(),
        local_path: local.to_string_lossy().into_owned(),
        remote_path: remote.clone(),
        resume: false,
        transfer_id: None,
    };
    agent2ssh::core::sftp_upload_core(upload).await.unwrap();
    let destination = rig.dir.join("final-downloaded");
    let prefix = &payload[..64 * 1024];
    std::fs::write(&destination, prefix).unwrap();
    let id = uuid::Uuid::new_v4().to_string();
    let request = agent2ssh::types::SftpDownloadRequest {
        host: "fixture".into(),
        remote_path: remote.clone(),
        local_path: destination.to_string_lossy().into_owned(),
        resume: true,
        transfer_id: Some(id.clone()),
        max_mb: Some(3),
    };
    let task = tokio::spawn(agent2ssh::core::sftp_download_core(request.clone()));
    let started = Instant::now();
    while !agent2ssh::sftp_transfer::cancel_transfer(&id) {
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "download never registered"
        );
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    assert!(task.await.unwrap().is_err());
    assert_eq!(std::fs::read(&destination).unwrap(), prefix);
    let mut request = request;
    request.transfer_id = None;
    agent2ssh::core::sftp_download_core(request.clone())
        .await
        .unwrap();
    assert_eq!(std::fs::read(&destination).unwrap(), payload);
    request.resume = false;
    let alias = rig.dir.join(".").join("final-downloaded");
    let other = agent2ssh::types::SftpDownloadRequest {
        local_path: alias.to_string_lossy().into_owned(),
        ..request.clone()
    };
    let (first, second) = tokio::join!(
        agent2ssh::core::sftp_download_core(request),
        agent2ssh::core::sftp_download_core(other)
    );
    first.unwrap();
    second.unwrap();
    assert_eq!(std::fs::read(&destination).unwrap(), payload);
    agent2ssh::core::sftp_remove_file_core("fixture", &remote, Some(5))
        .await
        .unwrap();
    assert_eq!(rig.proxy.accepted(), 1);
}

#[tokio::test]
#[serial_test::serial]
async fn ordinary_sftp_resume_refuses_a_prefix_that_does_not_match_the_source() {
    let Some(rig) = Rig::new("sftp-resume-prefix") else {
        return;
    };
    connect_host("fixture").await.unwrap();
    let remote = format!("/tmp/a2s-resume-prefix-{}", uuid::Uuid::new_v4());
    let work = rig.dir.join("resume");
    std::fs::create_dir_all(&work).unwrap();
    let source = work.join("source");
    let seed = work.join("seed");
    let check = work.join("check");
    std::fs::write(&source, b"abcdef").unwrap();
    let upload = |local: &std::path::Path, resume: bool| agent2ssh::types::SftpUploadRequest {
        host: "fixture".into(),
        local_path: local.to_string_lossy().into_owned(),
        remote_path: remote.clone(),
        resume,
        transfer_id: None,
    };
    let download = |local: &std::path::Path, resume: bool| agent2ssh::types::SftpDownloadRequest {
        host: "fixture".into(),
        remote_path: remote.clone(),
        local_path: local.to_string_lossy().into_owned(),
        resume,
        transfer_id: None,
        max_mb: Some(5),
    };
    let upload_seed = |bytes: &[u8]| {
        std::fs::write(&seed, bytes).unwrap();
        agent2ssh::core::sftp_upload_core(upload(&seed, false))
    };

    // Upload resume: same-length remote OLD must not be appended to.
    upload_seed(b"OLD").await.unwrap();
    let error = agent2ssh::core::sftp_upload_core(upload(&source, true))
        .await
        .expect_err("resume must refuse a mismatched remote prefix");
    assert!(
        format!("{error:#}").contains("content conflict"),
        "{error:#}"
    );
    let _ = std::fs::remove_file(&check);
    agent2ssh::core::sftp_download_core(download(&check, false))
        .await
        .unwrap();
    assert_eq!(
        std::fs::read(&check).unwrap(),
        b"OLD",
        "a refused upload resume must leave the remote file untouched"
    );

    // Upload resume with the exact prefix completes the file.
    upload_seed(b"abc").await.unwrap();
    let resumed = agent2ssh::core::sftp_upload_core(upload(&source, true))
        .await
        .unwrap();
    assert_eq!(resumed.bytes, 6);
    let _ = std::fs::remove_file(&check);
    agent2ssh::core::sftp_download_core(download(&check, false))
        .await
        .unwrap();
    assert_eq!(std::fs::read(&check).unwrap(), b"abcdef");

    // Download resume: only the staging file owned by this transfer id is adopted.
    let target = work.join("downloaded");
    let part = work.join(".a2s-dl-t-download-part.part");
    let download_owned = |local: &std::path::Path| {
        let mut req = download(local, true);
        req.transfer_id = Some("t-download-part".into());
        agent2ssh::core::sftp_download_core(req)
    };
    std::fs::write(&part, b"OLD").unwrap();
    let error = download_owned(&target)
        .await
        .expect_err("resume must refuse a mismatched local prefix");
    assert!(
        format!("{error:#}").contains("content conflict"),
        "{error:#}"
    );
    assert_eq!(std::fs::read(&part).unwrap(), b"OLD");
    assert!(!target.exists());

    // Download resume with the exact owned staging prefix publishes the whole file.
    std::fs::write(&part, b"abc").unwrap();
    download_owned(&target).await.unwrap();
    assert_eq!(std::fs::read(&target).unwrap(), b"abcdef");
    assert!(!part.exists());

    // A neighbour's {target}.part is never adopted, overwritten or moved.
    let neighbor = work.join("neighbor");
    let neighbor_part = work.join("neighbor.part");
    std::fs::write(&neighbor_part, b"important").unwrap();
    agent2ssh::core::sftp_download_core(download(&neighbor, false))
        .await
        .unwrap();
    assert_eq!(std::fs::read(&neighbor).unwrap(), b"abcdef");
    assert_eq!(std::fs::read(&neighbor_part).unwrap(), b"important");
    let _ = std::fs::remove_file(&neighbor);

    // Download resume falling back to the final file: OLD is refused and kept.
    std::fs::write(&target, b"OLD").unwrap();
    let error = agent2ssh::core::sftp_download_core(download(&target, true))
        .await
        .expect_err("resume must refuse a mismatched final-file prefix");
    assert!(
        format!("{error:#}").contains("content conflict"),
        "{error:#}"
    );
    assert_eq!(std::fs::read(&target).unwrap(), b"OLD");
    assert!(
        !part.exists(),
        "the staged copy must not survive a refused resume"
    );

    // Matching final-file prefix is resumed and published.
    std::fs::write(&target, b"abc").unwrap();
    agent2ssh::core::sftp_download_core(download(&target, true))
        .await
        .unwrap();
    assert_eq!(std::fs::read(&target).unwrap(), b"abcdef");
    assert!(!part.exists());

    agent2ssh::core::sftp_remove_file_core("fixture", &remote, Some(5))
        .await
        .unwrap();
    assert_eq!(rig.proxy.accepted(), 1);
}

#[tokio::test]
#[serial_test::serial]
async fn ordinary_sftp_download_refuses_to_replace_the_target_when_remote_shrinks() {
    let Some(rig) = Rig::new("sftp-download-shrink") else {
        return;
    };
    connect_host("fixture").await.unwrap();
    let remote = format!("/tmp/a2s-shrink-{}", uuid::Uuid::new_v4());
    let target = rig.dir.join("shrink-target");
    let baseline = b"pre-existing local baseline";
    let mut caught_mid_read = false;
    for _ in 0..4 {
        let dd = run(&format!(
            "dd if=/dev/urandom of={remote} bs=1m count=64 2>/dev/null"
        ))
        .await;
        assert_eq!(dd.exit_code, Some(0), "{}", dd.stderr);
        std::fs::write(&target, baseline).unwrap();
        let transfer_id = format!("shrink-{}", uuid::Uuid::new_v4());
        let staging = rig.dir.join(format!(".a2s-dl-{transfer_id}.part"));
        let result_task = tokio::spawn(agent2ssh::core::sftp_download_core(
            agent2ssh::types::SftpDownloadRequest {
                host: "fixture".into(),
                remote_path: remote.clone(),
                local_path: target.to_string_lossy().into_owned(),
                resume: false,
                transfer_id: Some(transfer_id),
                max_mb: Some(128),
            },
        ));
        let started = Instant::now();
        while started.elapsed() < Duration::from_secs(5) {
            if std::fs::metadata(&staging)
                .map(|m| m.len() > 0)
                .unwrap_or(false)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
        let cut = run(&format!("truncate -s 0 {remote}")).await;
        assert_eq!(cut.exit_code, Some(0), "{}", cut.stderr);
        let outcome = result_task.await.unwrap();
        match outcome {
            Err(error) => {
                let message = format!("{error:#}");
                assert!(message.contains("incomplete"), "{message}");
                assert_eq!(
                    std::fs::read(&target).unwrap(),
                    baseline,
                    "a refused incomplete download must keep the pre-existing destination"
                );
                caught_mid_read = true;
                break;
            }
            Ok(_) => {
                // The 64 MiB finished before `truncate` landed; retry with a fresh source.
                continue;
            }
        }
    }
    assert!(
        caught_mid_read,
        "expected at least one download to observe the mid-read truncation"
    );
    agent2ssh::core::sftp_remove_file_core("fixture", &remote, Some(5))
        .await
        .unwrap();
}

#[tokio::test]
#[serial_test::serial]
async fn blocked_stdin_delivery_does_not_hide_output_or_stop_the_deadline() {
    let Some(_rig) = Rig::new("blocked-stdin") else {
        return;
    };
    connect_host("fixture").await.unwrap();
    let mut req = request("printf ready; sleep 20", 2);
    // More than the SSH channel window. The remote command never reads stdin.
    req.stdin = Some("x".repeat(8 * 1024 * 1024));
    let started = Instant::now();
    let error = exec_ssh_core(req)
        .await
        .expect_err("command should time out");
    let timeout = error.downcast_ref::<ExecTimedOut>().expect("typed timeout");
    assert_eq!(timeout.stdout, "ready");
    assert!(!timeout.process_stopped);
    assert!(started.elapsed() < Duration::from_secs(7), "{started:?}");
    assert_eq!(run("printf after").await.stdout, "after");
}

#[tokio::test]
#[serial_test::serial]
async fn stopping_a_command_with_blocked_stdin_keeps_its_partial_output() {
    use agent2ssh::embedded_ssh::ExecObserver;
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    };

    struct Observer {
        ready: AtomicBool,
        stop: AtomicBool,
    }
    impl ExecObserver for Observer {
        fn begin_dispatch(&self) -> bool {
            !self.stop_requested()
        }
        fn stop_requested(&self) -> bool {
            self.stop.load(Ordering::Acquire)
        }
        fn output(&self, stderr: bool, bytes: &[u8]) {
            if !stderr && !bytes.is_empty() {
                self.ready.store(true, Ordering::Release);
            }
        }
    }
    let Some(_rig) = Rig::new("cancel-stdin") else {
        return;
    };
    connect_host("fixture").await.unwrap();
    let observer = Arc::new(Observer {
        ready: AtomicBool::new(false),
        stop: AtomicBool::new(false),
    });
    let mut req = request("printf ready; sleep 20", 25);
    req.stdin = Some("x".repeat(8 * 1024 * 1024));
    let capture = tokio::spawn(agent2ssh::core::exec_ssh_core_observed(
        req,
        agent2ssh::ws_drain::ShutdownToken::new(),
        observer.clone(),
    ));
    let deadline = Instant::now() + Duration::from_secs(5);
    while !observer.ready.load(Ordering::Acquire) {
        assert!(Instant::now() < deadline, "output was blocked behind stdin");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let stopped = Instant::now();
    observer.stop.store(true, Ordering::Release);
    let error = capture.await.unwrap().expect_err("task should be stopped");
    let failure = error
        .downcast_ref::<agent2ssh::ExecFailure>()
        .expect("typed cancellation");
    assert_eq!(failure.stdout, "ready");
    assert!(failure.cancelled);
    assert!(failure.process_stopped);
    assert!(!failure.outcome_unknown);
    assert!(stopped.elapsed() < Duration::from_secs(7));
    assert_eq!(
        run("printf another-channel").await.stdout,
        "another-channel"
    );
}
