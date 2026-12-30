//! Wire-level login regressions on private loopback SSH peers and a test home.
#![cfg(unix)]

use std::borrow::Cow;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use agent2ssh::embedded_ssh::{
    connect_embedded_ssh_with_config, passphrase_cache_get, passphrase_cache_set,
    set_prompt_waiter, spawn_terminal_bound, TerminalCommand, TerminalEvent,
};
use agent2ssh::prompt_waiter::PromptWaiter;
use agent2ssh::types::{AppConfig, HostProfile};
use russh::keys::{Algorithm, PrivateKey, PublicKey};
use russh::server::{Auth, Handler};
use russh::{MethodKind, MethodSet};
use serial_test::serial;

const PASSWORD: &str = "synthetic-account-password";
const PASSPHRASE: &str = "synthetic-private-key-passphrase";
const ANSWER: &str = "synthetic-challenge-answer";
const CONFIG_ENV: &str = agent2ssh::store::CONFIG_DIR_ENV;
const OPTIONS: [&str; 4] = ["HOME", "SSH_AUTH_SOCK", CONFIG_ENV, "AGENT2SSH_DAEMON_ADDR"];

struct IsolatedClient {
    dir: tempfile::TempDir,
    saved_env: Vec<(&'static str, Option<std::ffi::OsString>)>,
    agent: Option<Child>,
}

impl IsolatedClient {
    fn new() -> Self {
        let dir = tempfile::Builder::new()
            .prefix("a2s-auth02-")
            .tempdir_in("/tmp")
            .unwrap();
        let saved_env = OPTIONS
            .into_iter()
            .map(|name| (name, std::env::var_os(name)))
            .collect();
        std::env::set_var("HOME", dir.path());
        std::env::remove_var("SSH_AUTH_SOCK");
        std::env::set_var(CONFIG_ENV, dir.path().join("config"));
        std::env::set_var("AGENT2SSH_DAEMON_ADDR", "127.0.0.1:1");
        std::fs::create_dir(dir.path().join(".ssh")).unwrap();
        Self {
            dir,
            saved_env,
            agent: None,
        }
    }

    fn key(
        &self,
        filename: &str,
        algorithm: Algorithm,
        passphrase: Option<&str>,
    ) -> (PathBuf, PublicKey) {
        let path = self.dir.path().join(filename);
        let mut key =
            PrivateKey::random(&mut rand_core::UnwrapErr(getrandom::SysRng), algorithm).unwrap();
        if let Some(passphrase) = passphrase {
            key = key
                .encrypt(&mut rand_core::UnwrapErr(getrandom::SysRng), passphrase)
                .unwrap();
        }
        key.write_openssh_file(&path, russh::keys::ssh_key::LineEnding::LF)
            .unwrap();
        (path, key.public_key().clone())
    }

    fn agent_with(&mut self, path: &Path) {
        let socket = self.dir.path().join("agent.sock");
        self.agent = Some(
            Command::new("ssh-agent")
                .args(["-D", "-a"])
                .arg(&socket)
                .env_remove("SSH_AUTH_SOCK")
                .env_remove("SSH_AGENT_PID")
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .expect("the Unix fixture needs ssh-agent"),
        );
        let deadline = Instant::now() + Duration::from_secs(3);
        while !socket.exists() {
            assert!(
                Instant::now() < deadline,
                "the isolated ssh-agent did not start"
            );
            thread::sleep(Duration::from_millis(10));
        }
        assert!(Command::new("ssh-add")
            .env("SSH_AUTH_SOCK", &socket)
            .env_remove("SSH_AGENT_PID")
            .arg(path)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success());
        std::env::set_var("SSH_AUTH_SOCK", socket);
    }
}

impl Drop for IsolatedClient {
    fn drop(&mut self) {
        if let Some(mut agent) = self.agent.take() {
            let _ = agent.kill();
            let _ = agent.wait();
        }
        for (name, value) in self.saved_env.drain(..) {
            match value {
                Some(value) => std::env::set_var(name, value),
                None => std::env::remove_var(name),
            }
        }
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Next {
    Accept,
    Reject,
    RefuseKey,
    LegacyRsa,
    Password,
    Keyboard,
    Disconnect,
    Stall,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Attempt {
    None,
    Key(russh::keys::ssh_key::Fingerprint),
    Password(bool),
    KeyboardStart,
    KeyboardResponse(bool),
}

struct Peer {
    methods: MethodSet,
    keys: Vec<PublicKey>,
    next: Next,
    password: Next,
    prompt: &'static str,
    auth_none_delay: Duration,
    attempts: Arc<Mutex<Vec<Attempt>>>,
}

impl Handler for Peer {
    type Error = russh::Error;

    async fn auth_none(&mut self, _: &str) -> Result<Auth, Self::Error> {
        self.attempts.lock().unwrap().push(Attempt::None);
        tokio::time::sleep(self.auth_none_delay).await;
        Ok(Auth::reject())
    }

    async fn auth_publickey_offered(
        &mut self,
        _: &str,
        key: russh::server::PublicKeyOffer<'_>,
    ) -> Result<Auth, Self::Error> {
        let fingerprint = key.public_key.fingerprint(russh::keys::HashAlg::Sha256);
        self.attempts
            .lock()
            .unwrap()
            .push(Attempt::Key(fingerprint));
        Ok(Auth::Accept)
    }

    async fn auth_publickey(
        &mut self,
        _: &str,
        key: russh::server::VerifiedPublicKey<'_>,
    ) -> Result<Auth, Self::Error> {
        if !self
            .keys
            .iter()
            .any(|expected| expected.key_data() == key.public_key.key_data())
        {
            return Ok(Auth::reject());
        }
        match self.next {
            Next::Accept => Ok(Auth::Accept),
            Next::Password => Ok(require(MethodKind::Password, true)),
            Next::Keyboard => Ok(require(MethodKind::KeyboardInteractive, true)),
            Next::Disconnect => Err(russh::Error::Disconnect),
            Next::Stall => std::future::pending().await,
            Next::Reject => Ok(Auth::reject()),
            Next::RefuseKey => Ok(require(MethodKind::Password, false)),
            Next::LegacyRsa => Ok(if *key.algorithm == (Algorithm::Rsa { hash: None }) {
                Auth::Accept
            } else {
                Auth::reject()
            }),
        }
    }

    async fn auth_password(&mut self, _: &str, credential: &str) -> Result<Auth, Self::Error> {
        self.attempts
            .lock()
            .unwrap()
            .push(Attempt::Password(credential == PASSWORD));
        match self.password {
            Next::Keyboard => Ok(require(MethodKind::KeyboardInteractive, false)),
            _ if credential == PASSWORD => Ok(Auth::Accept),
            _ => Ok(Auth::reject()),
        }
    }

    async fn auth_keyboard_interactive<'a>(
        &'a mut self,
        _: &str,
        _: &str,
        response: Option<russh::server::Response<'a>>,
    ) -> Result<Auth, Self::Error> {
        let Some(mut response) = response else {
            self.attempts.lock().unwrap().push(Attempt::KeyboardStart);
            return Ok(Auth::Partial {
                name: Cow::Borrowed("auth02 challenge"),
                instructions: Cow::Borrowed(""),
                prompts: Cow::Owned(vec![(Cow::Borrowed(self.prompt), false)]),
            });
        };
        let correct = response
            .next()
            .is_some_and(|answer| answer.as_ref() == ANSWER.as_bytes());
        self.attempts
            .lock()
            .unwrap()
            .push(Attempt::KeyboardResponse(correct));
        Ok(if correct {
            Auth::Accept
        } else {
            Auth::reject()
        })
    }
}

fn require(method: MethodKind, partial_success: bool) -> Auth {
    Auth::Reject {
        proceed_with_methods: Some(MethodSet::from([method].as_slice())),
        partial_success,
    }
}

struct Fixture {
    port: u16,
    attempts: Arc<Mutex<Vec<Attempt>>>,
    _runtime: tokio::runtime::Runtime,
}

impl Fixture {
    fn start(
        methods: &[MethodKind],
        keys: Vec<PublicKey>,
        next: Next,
        password: Next,
        delay: Duration,
    ) -> Self {
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let listener = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
        listener.set_nonblocking(true).unwrap();
        let port = listener.local_addr().unwrap().port();
        let attempts = Arc::new(Mutex::new(Vec::new()));
        let peer = Peer {
            methods: MethodSet::from(methods),
            keys,
            next,
            password,
            prompt: if password == Next::Keyboard {
                "Password:"
            } else {
                "One-time password:"
            },
            auth_none_delay: delay,
            attempts: attempts.clone(),
        };
        runtime.spawn(async move {
            let listener = tokio::net::TcpListener::from_std(listener).unwrap();
            let (stream, _) = listener.accept().await.unwrap();
            let config = russh::server::Config {
                keys: vec![PrivateKey::random(
                    &mut rand_core::UnwrapErr(getrandom::SysRng),
                    Algorithm::Ed25519,
                )
                .unwrap()],
                methods: peer.methods.clone(),
                auth_rejection_time: Duration::ZERO,
                auth_rejection_time_initial: Some(Duration::ZERO),
                ..Default::default()
            };
            if let Ok(session) = russh::server::run_stream(Arc::new(config), stream, peer).await {
                let _ = session.await;
            }
        });
        Self {
            port,
            attempts,
            _runtime: runtime,
        }
    }

    fn host(&self, key: Option<&Path>, password: Option<&str>) -> HostProfile {
        host("auth02-protocol", self.port, "fixture", key, password)
    }

    fn check(&self, attempts: &[Attempt]) {
        assert_eq!(*self.attempts.lock().unwrap(), attempts);
    }
}

fn host(
    name: &str,
    port: u16,
    user: &str,
    key: Option<&Path>,
    password: Option<&str>,
) -> HostProfile {
    HostProfile {
        name: name.to_owned(),
        host: "127.0.0.1".into(),
        port: Some(port),
        user: Some(user.into()),
        key_path: key.map(|path| path.to_str().unwrap().into()),
        password: password.map(str::to_owned),
        ..HostProfile::default()
    }
}

fn fingerprint(key: &PublicKey) -> Attempt {
    Attempt::Key(key.fingerprint(russh::keys::HashAlg::Sha256))
}

fn connect(host: &HostProfile, duration: u64) -> anyhow::Result<agent2ssh::transport::Session> {
    connect_embedded_ssh_with_config(host, duration, &AppConfig::default())
}

fn error(host: &HostProfile, duration: u64) -> String {
    match connect(host, duration) {
        Ok(_) => panic!("fixture unexpectedly authenticated"),
        Err(error) => format!("{error:#}"),
    }
}

#[test]
#[serial]
fn explicit_then_agent_then_default_without_duplicate_offers() {
    let mut local = IsolatedClient::new();
    let (explicit_path, explicit) = local.key("explicit", Algorithm::Ed25519, None);
    let (default_path, default) = local.key(".ssh/id_ed25519", Algorithm::Ed25519, None);
    local.agent_with(&default_path);
    let methods = [MethodKind::PublicKey, MethodKind::Password];

    let fixture = Fixture::start(
        &methods,
        vec![explicit.clone(), default.clone()],
        Next::Accept,
        Next::Accept,
        Duration::ZERO,
    );
    connect(&fixture.host(Some(&explicit_path), Some(PASSWORD)), 5).unwrap();
    fixture.check(&[Attempt::None, fingerprint(&explicit)]);

    let fixture = Fixture::start(
        &methods,
        vec![default.clone()],
        Next::Accept,
        Next::Accept,
        Duration::ZERO,
    );
    connect(&fixture.host(Some(&explicit_path), Some(PASSWORD)), 5).unwrap();
    fixture.check(&[Attempt::None, fingerprint(&explicit), fingerprint(&default)]);

    let fixture = Fixture::start(&methods, vec![], Next::Accept, Next::Accept, Duration::ZERO);
    connect(&fixture.host(Some(&default_path), Some(PASSWORD)), 5).unwrap();
    fixture.check(&[
        Attempt::None,
        fingerprint(&default),
        Attempt::Password(true),
    ]);

    std::env::remove_var("SSH_AUTH_SOCK");
    let fixture = Fixture::start(
        &methods,
        vec![default.clone()],
        Next::Accept,
        Next::Accept,
        Duration::ZERO,
    );
    connect(
        &fixture.host(Some(&local.dir.path().join("missing")), Some(PASSWORD)),
        5,
    )
    .unwrap();
    fixture.check(&[Attempt::None, fingerprint(&default)]);
}

#[test]
#[serial]
fn server_controls_password_fallback_and_a_valid_key_ignores_password_state() {
    let local = IsolatedClient::new();
    let (key_path, key) = local.key("encrypted", Algorithm::Ed25519, Some(PASSPHRASE));
    let methods = [MethodKind::PublicKey, MethodKind::Password];
    for password in [None, Some("wrong"), Some("$agent2ssh-secret$")] {
        let fixture = Fixture::start(
            &methods,
            vec![key.clone()],
            Next::Accept,
            Next::Accept,
            Duration::ZERO,
        );
        let mut host = fixture.host(Some(&key_path), password);
        host.passphrase = Some(PASSPHRASE.into());
        connect(&host, 5).unwrap();
        fixture.check(&[Attempt::None, fingerprint(&key)]);
    }

    let fixture = Fixture::start(
        &[MethodKind::PublicKey],
        vec![],
        Next::Accept,
        Next::Accept,
        Duration::ZERO,
    );
    let mut host = fixture.host(Some(&key_path), Some(PASSWORD));
    host.passphrase = Some(PASSPHRASE.into());
    assert!(error(&host, 5).contains("server allows [publickey]"));
    fixture.check(&[Attempt::None, fingerprint(&key)]);

    let fixture = Fixture::start(
        &[MethodKind::Password],
        vec![key],
        Next::Accept,
        Next::Accept,
        Duration::ZERO,
    );
    let mut host = fixture.host(Some(&key_path), None);
    host.passphrase = Some(PASSPHRASE.into());
    assert!(error(&host, 5).contains("SSH password is missing"));
    fixture.check(&[Attempt::None]);
}

fn prompts() -> &'static PromptWaiter {
    static WAITER: OnceLock<PromptWaiter> = OnceLock::new();
    WAITER.get_or_init(|| {
        let waiter = PromptWaiter::new();
        set_prompt_waiter(waiter.clone());
        waiter
    })
}

fn finish_challenge(cancel: bool) -> thread::JoinHandle<()> {
    let waiter = prompts().clone();
    thread::spawn(move || {
        let runtime = tokio::runtime::Runtime::new().unwrap();
        runtime.block_on(async {
            let deadline = Instant::now() + Duration::from_secs(3);
            let nonce = loop {
                if let Some(nonce) = waiter.pending_nonces().await.into_iter().next() {
                    break nonce;
                }
                assert!(
                    Instant::now() < deadline,
                    "expected a challenge for the operator"
                );
                tokio::time::sleep(Duration::from_millis(10)).await;
            };
            if cancel {
                waiter.cancel(&nonce).await.unwrap();
            } else {
                waiter.respond(&nonce, ANSWER.into()).await.unwrap();
            }
        });
    })
}

#[test]
#[serial]
fn an_accepted_factor_advances_without_retry_and_cancellation_ends_the_connection() {
    let local = IsolatedClient::new();
    let (key_path, rsa) = local.key("key", Algorithm::Rsa { hash: None }, None);
    let (later_path, later) = local.key("agent", Algorithm::Ed25519, None);
    let methods = [MethodKind::PublicKey, MethodKind::Password];
    let fixture = Fixture::start(
        &methods,
        vec![rsa.clone()],
        Next::Password,
        Next::Accept,
        Duration::ZERO,
    );
    let host = fixture.host(Some(&key_path), Some(PASSWORD));
    passphrase_cache_set("host:auth02-protocol", "synthetic-cache");
    connect(&host, 5).unwrap();
    fixture.check(&[Attempt::None, fingerprint(&rsa), Attempt::Password(true)]);
    assert!(passphrase_cache_get("host:auth02-protocol").is_some());

    let fixture = Fixture::start(
        &methods,
        vec![rsa.clone()],
        Next::RefuseKey,
        Next::Accept,
        Duration::ZERO,
    );
    connect(&fixture.host(Some(&key_path), Some(PASSWORD)), 5).unwrap();
    fixture.check(&[Attempt::None, fingerprint(&rsa), Attempt::Password(true)]);

    let fixture = Fixture::start(
        &methods,
        vec![rsa.clone()],
        Next::LegacyRsa,
        Next::Accept,
        Duration::ZERO,
    );
    let session = connect(&fixture.host(Some(&key_path), Some(PASSWORD)), 5).unwrap();
    assert!(session.used_legacy_sha1_signature());
    fixture.check(&[Attempt::None, fingerprint(&rsa), fingerprint(&rsa)]);

    for cancel in [false, true] {
        let fixture = Fixture::start(
            &[
                MethodKind::PublicKey,
                MethodKind::KeyboardInteractive,
                MethodKind::Password,
            ],
            vec![later.clone()],
            Next::Keyboard,
            Next::Accept,
            Duration::ZERO,
        );
        let operator = finish_challenge(cancel);
        let host = fixture.host(Some(&later_path), Some(PASSWORD));
        if cancel {
            assert!(error(&host, 5).contains("challenge was cancelled"));
        } else {
            connect(&host, 5).unwrap();
        }
        operator.join().unwrap();
        let mut attempts = vec![Attempt::None, fingerprint(&later), Attempt::KeyboardStart];
        if !cancel {
            attempts.push(Attempt::KeyboardResponse(true));
        }
        fixture.check(&attempts);
    }

    let fixture = Fixture::start(&methods, vec![], Next::Reject, Next::Accept, Duration::ZERO);
    connect(&fixture.host(Some(&later_path), Some(PASSWORD)), 5).unwrap();
    fixture.check(&[Attempt::None, fingerprint(&later), Attempt::Password(true)]);
    assert!(passphrase_cache_get("host:auth02-protocol").is_none());
}

#[test]
#[serial]
fn rejected_password_is_not_replayed_to_a_keyboard_password_prompt() {
    let _local = IsolatedClient::new();
    let fixture = Fixture::start(
        &[MethodKind::Password, MethodKind::KeyboardInteractive],
        vec![],
        Next::Accept,
        Next::Keyboard,
        Duration::ZERO,
    );
    let operator = finish_challenge(false);
    connect(&fixture.host(None, Some(PASSWORD)), 5).unwrap();
    operator.join().unwrap();
    fixture.check(&[
        Attempt::None,
        Attempt::Password(true),
        Attempt::KeyboardStart,
        Attempt::KeyboardResponse(true),
    ]);
}

#[test]
#[serial]
fn an_agent_signing_refusal_does_not_send_the_password() {
    use std::os::unix::net::UnixListener;

    fn packet(stream: &mut impl Read) -> Vec<u8> {
        let mut length = [0; 4];
        stream.read_exact(&mut length).unwrap();
        let mut payload = vec![0; u32::from_be_bytes(length) as usize];
        stream.read_exact(&mut payload).unwrap();
        payload
    }

    let local = IsolatedClient::new();
    let (_, key) = local.key("identity", Algorithm::Ed25519, None);
    let socket = local.dir.path().join("refusing-agent.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    std::env::set_var("SSH_AUTH_SOCK", socket);
    let blob = key.to_bytes().unwrap();
    let agent = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        // SSH_AGENTC_REQUEST_IDENTITIES -> SSH_AGENT_IDENTITIES_ANSWER.
        assert_eq!(packet(&mut stream), [11]);
        let mut reply = vec![12];
        reply.extend(1_u32.to_be_bytes());
        reply.extend((blob.len() as u32).to_be_bytes());
        reply.extend(blob);
        reply.extend(0_u32.to_be_bytes());
        stream
            .write_all(&(reply.len() as u32).to_be_bytes())
            .unwrap();
        stream.write_all(&reply).unwrap();
        // SSH_AGENTC_SIGN_REQUEST -> SSH_AGENT_FAILURE (confirmation denied).
        assert_eq!(packet(&mut stream)[0], 13);
        stream.write_all(&[0, 0, 0, 1, 5]).unwrap();
    });
    let fixture = Fixture::start(
        &[MethodKind::PublicKey, MethodKind::Password],
        vec![key.clone()],
        Next::Accept,
        Next::Accept,
        Duration::ZERO,
    );
    let message = error(&fixture.host(None, Some(PASSWORD)), 5);
    assert!(
        message.contains("the SSH agent could not sign"),
        "{message}"
    );
    agent.join().unwrap();
    fixture.check(&[Attempt::None, fingerprint(&key)]);
}

#[test]
#[serial]
fn keyboard_interactive_without_a_waiter_reports_the_missing_user_response() {
    const CHILD: &str = "AGENT2SSH_AUTH02_NO_WAITER_CHILD";
    if std::env::var_os(CHILD).is_none() {
        // No other test can have initialized the process-wide prompt waiter.
        assert!(Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "keyboard_interactive_without_a_waiter_reports_the_missing_user_response"
            ])
            .env(CHILD, "1")
            .status()
            .unwrap()
            .success());
        return;
    }
    let _local = IsolatedClient::new();
    let fixture = Fixture::start(
        &[MethodKind::KeyboardInteractive],
        vec![],
        Next::Accept,
        Next::Accept,
        Duration::ZERO,
    );
    let mut host = fixture.host(None, None);
    host.passphrase = Some(PASSPHRASE.into());
    assert!(error(&host, 5).contains("requires an answer from the daemon"));
    fixture.check(&[Attempt::None, Attempt::KeyboardStart]);
}

#[test]
#[serial]
fn timeout_and_disconnect_do_not_send_a_password() {
    let local = IsolatedClient::new();
    let (key_path, key) = local.key("key", Algorithm::Ed25519, None);
    let methods = [MethodKind::PublicKey, MethodKind::Password];
    let fixture = Fixture::start(
        &methods,
        vec![key.clone()],
        Next::Stall,
        Next::Accept,
        Duration::from_millis(550),
    );
    let started = Instant::now();
    assert!(error(&fixture.host(Some(&key_path), Some(PASSWORD)), 1).contains("timed out"));
    assert!(
        started.elapsed() < Duration::from_millis(1450),
        "the method got its own budget"
    );
    fixture.check(&[Attempt::None, fingerprint(&key)]);

    let fixture = Fixture::start(
        &methods,
        vec![key.clone()],
        Next::Disconnect,
        Next::Accept,
        Duration::ZERO,
    );
    assert!(error(&fixture.host(Some(&key_path), Some(PASSWORD)), 5).contains("closed"));
    fixture.check(&[Attempt::None, fingerprint(&key)]);
}

#[test]
#[serial]
fn host_key_mismatch_sends_no_authentication_request() {
    let local = IsolatedClient::new();
    let fixture = Fixture::start(
        &[MethodKind::Password],
        vec![],
        Next::Accept,
        Next::Accept,
        Duration::ZERO,
    );
    let host = fixture.host(None, Some(PASSWORD));
    let address = format!("127.0.0.1:{}", fixture.port);
    let config = local.dir.path().join("config");
    std::fs::create_dir(&config).unwrap();
    std::fs::write(
        config.join("known_hosts.json"),
        serde_json::json!({
            format!("{address}|ssh-ed25519"): {
                "host": host.name,
                "address": address,
                "host_key_algorithm": "ssh-ed25519",
                "fingerprint_sha256": "SHA256:synthetic-previous-pin",
                "first_seen_unix": 1,
                "last_seen_unix": 1,
            }
        })
        .to_string(),
    )
    .unwrap();
    assert!(error(&host, 5).contains("SSH host fingerprint changed"));
    fixture.check(&[]);
}

#[test]
#[serial]
fn real_openssh_key_login_terminal_sftp_and_fresh_reconnect() {
    let key = std::env::var_os("AGENT2SSH_TEST_SSH_KEY");
    let port = std::env::var("AGENT2SSH_TEST_SSH_PORT").ok();
    let required = std::env::var("AGENT2SSH_TEST_REQUIRE_SSH").as_deref() == Ok("1");
    let (Some(key), Some(port)) = (key, port) else {
        assert!(
            !required,
            "this OpenSSH regression needs the fixture port and key"
        );
        eprintln!("SKIP OpenSSH surface test: no fixture port/key");
        return;
    };
    let user = std::env::var("AGENT2SSH_TEST_SSH_USER").unwrap_or_else(|_| "tester".into());
    let _local = IsolatedClient::new();
    let host = host(
        "auth02-openssh",
        port.parse().unwrap(),
        &user,
        Some(Path::new(&key)),
        Some("$agent2ssh-secret$"),
    );

    for _ in 0..2 {
        let session = connect(&host, 8).unwrap();
        let mut channel = session.channel_session().unwrap();
        channel.exec("printf AUTH02_EXEC_OK").unwrap();
        let mut output = String::new();
        channel.read_to_string(&mut output).unwrap();
        assert_eq!(output, "AUTH02_EXEC_OK");
        let sftp = session.sftp().unwrap();
        let path = PathBuf::from(format!("auth02-{}", uuid::Uuid::new_v4()));
        {
            let mut file = sftp.create(&path).unwrap();
            file.write_all(b"auth02-sftp").unwrap();
        }
        let mut actual = String::new();
        sftp.open(&path)
            .unwrap()
            .read_to_string(&mut actual)
            .unwrap();
        sftp.unlink(&path).unwrap();
        assert_eq!(actual, "auth02-sftp");
    }

    let (commands, events) = spawn_terminal_bound(host, 80, 24, None, Some(AppConfig::default()));
    match events.recv_timeout(Duration::from_secs(8)).unwrap() {
        TerminalEvent::Connected(info) => assert_eq!(info.auth_method, "publickey_file"),
        event => panic!("expected successful new terminal authentication, got {event:?}"),
    }
    commands
        .send(TerminalCommand::Input(
            b"printf 'AUTH02_%s_RESULT\\n' PTY\n".to_vec(),
        ))
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(8);
    let mut buffer = Vec::new();
    loop {
        match events
            .recv_timeout(deadline.saturating_duration_since(Instant::now()))
            .unwrap()
        {
            TerminalEvent::Output(bytes) => {
                buffer.extend(bytes);
                if buffer
                    .windows(b"AUTH02_PTY_RESULT".len())
                    .any(|w| w == b"AUTH02_PTY_RESULT")
                {
                    break;
                }
            }
            event => panic!("terminal closed before returning command output: {event:?}"),
        }
    }
    commands.send(TerminalCommand::Close).unwrap();
    while let TerminalEvent::Output(_) = events.recv_timeout(Duration::from_secs(8)).unwrap() {}
}
