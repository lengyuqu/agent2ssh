#![cfg(feature = "daemon")]

mod common;
use common::daemon::TestDaemon;
use serde_json::Value;
use std::process::Command;

#[test]
fn unknown_harness_setup_and_reports_round_trip() {
    let daemon = TestDaemon::start("guided");
    let http = daemon.client();
    let url = daemon.url("/integrations/guided");
    let read = || -> Value {
        http.get(&url)
            .bearer_auth(&daemon.token)
            .send()
            .unwrap()
            .error_for_status()
            .unwrap()
            .json()
            .unwrap()
    };
    let cli = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
            .env("AGENT2SSH_CONFIG_DIR", &daemon.dir)
            .arg("integrate")
            .args(args)
            .output()
            .unwrap()
    };
    assert_eq!(http.get(&url).send().unwrap().status(), 401);
    let initial = read();
    assert_eq!(initial["reports"], serde_json::json!([]));
    let prompts = &initial["prompts"];
    for kind in ["mcp", "skill", "both"] {
        let text = prompts[kind].as_str().unwrap();
        assert_eq!(text.contains("tools/list"), kind != "skill");
        assert_eq!(
            text.contains("integrate skill install --dir"),
            kind != "mcp"
        );
        assert!(!text.contains("integrate report"));
        assert!(!text.contains(&daemon.token));
        assert_eq!(
            text.contains("AGENT2SSH_BINDING_KEY=__AGENT2SSH_BIND_<id>__"),
            kind != "skill"
        );
        assert_eq!(text.contains("ssh_load_tools"), kind != "skill");
        let out = cli(&["prompt", kind, "--lang", "zh", "--with-report"]);
        assert!(out.status.success(), "{:?}", out.stderr);
        assert_eq!(
            String::from_utf8(out.stdout).unwrap().trim(),
            format!("{text}\n\n{}", prompts["report"].as_str().unwrap())
        );
    }
    let en = cli(&["prompt", "both"]);
    assert!(String::from_utf8(en.stdout)
        .unwrap()
        .contains("Set up Agent2SSH"));
    assert!(!cli(&["report", "../invalid", "skill", "verified"])
        .status
        .success());
    assert!(!cli(&["report", "new-app", "mcp", "maybe"]).status.success());
    let skill = daemon.dir.join("other app").join("agent2ssh");
    let dir = skill.to_str().unwrap();
    assert!(cli(&["skill", "install", "--dir", dir]).status.success());
    assert!(skill.join("references").is_dir());
    assert!(cli(&["report", "new-app", "mcp", "configured"])
        .status
        .success());
    let old = read();
    let forget = |r: &Value| {
        http.delete(format!("{url}/{}", r["receipt"].as_str().unwrap()))
            .bearer_auth(&daemon.token)
            .send()
            .unwrap()
            .status()
    };
    assert!(cli(&["report", "new-app", "skill", "verified"])
        .status
        .success());
    assert!(cli(&["report", "new-app", "mcp", "failed"])
        .status
        .success());
    assert_eq!(forget(&old["reports"][0]), 409);
    let current = read();
    let rows = current["reports"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0]["status"], "failed");
    assert_eq!(rows[1]["kind"], "skill");
    assert_eq!(forget(&rows[1]), 200);
    assert!(skill.join("SKILL.md").is_file());
    assert_eq!(read()["reports"].as_array().unwrap().len(), 1);
    assert!(cli(&["forget", rows[0]["receipt"].as_str().unwrap()])
        .status
        .success());
    assert_eq!(read()["reports"], serde_json::json!([]));
    std::fs::write(daemon.dir.join("integration_reports.json"), "{").unwrap();
    let broken = read();
    assert!(broken["report_error"].is_string());
    assert_eq!(&broken["prompts"], prompts);
}

#[test]
fn guided_binding_works_for_a_real_mcp_call_without_a_client_adapter() {
    use common::daemon::McpSession;
    use std::process::Stdio;
    let daemon = TestDaemon::start("guided-bind");
    let config = daemon.dir.join("private config.json");
    let marker = "__AGENT2SSH_BIND_my-app__";
    let original = serde_json::json!({
        "untouched": ["keep"],
        "env": { "AGENT2SSH_SOURCE": "guided-my-app", "AGENT2SSH_BINDING_KEY": marker }
    })
    .to_string();
    let bind = || {
        Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
            .env("AGENT2SSH_CONFIG_DIR", &daemon.dir)
            .args(["integrate", "bind", "my-app", "--config"])
            .arg(&config)
            .output()
            .unwrap()
    };
    std::fs::write(&config, format!("{original}\n{original}")).unwrap();
    assert!(!bind().status.success());
    std::fs::write(&config, &original).unwrap();
    let output = bind();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let filled = std::fs::read_to_string(&config).unwrap();
    let data: Value = serde_json::from_str(&filled).unwrap();
    let key = data["env"]["AGENT2SSH_BINDING_KEY"].as_str().unwrap();
    assert!(key.len() == 64 && filled.replace(key, marker) == original);
    assert!(!String::from_utf8_lossy(&output.stdout).contains(key));
    assert!(!String::from_utf8_lossy(&output.stderr).contains(key));
    assert!(!bind().status.success());
    assert!(std::fs::read_to_string(&config).unwrap() == filled);
    let call = |binding: &str| {
        let mut child = Command::new(env!("CARGO_BIN_EXE_agent2ssh-mcp"))
            .env("AGENT2SSH_CONFIG_DIR", &daemon.dir)
            .env("AGENT2SSH_DAEMON_ADDR", &daemon.addr)
            .env(
                "AGENT2SSH_SOURCE",
                data["env"]["AGENT2SSH_SOURCE"].as_str().unwrap(),
            )
            .env("AGENT2SSH_BINDING_KEY", binding)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut session = McpSession {
            stdin: child.stdin.take(),
            stdout: std::io::BufReader::new(child.stdout.take().unwrap()),
            child,
        };
        session.call(1, "ssh_load_tools", serde_json::json!({}));
        session.next_response()
    };
    assert_eq!(call(marker)["result"]["isError"], true);
    let verified = call(key);
    assert!(verified["result"]["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("core"));
    assert_ne!(verified["result"]["isError"], true);
}
