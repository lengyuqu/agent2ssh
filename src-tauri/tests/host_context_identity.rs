//! Exercise the installed binding resolver through real host writers. Worker
//! processes set their config and credential environment before the library
//! initializes either cache.

use std::{
    fs,
    path::Path,
    process::{Command, Stdio},
    time::{Duration, Instant},
};

use agent2ssh::{
    config_repair, core, embedded_ssh,
    host_context::{
        identity::{
            confirm_route, initialize, resolve_many, suspended_route_token, visible_profiles,
            with_current, with_current_batch, LocalBindings,
        },
        BindingResolver, ConnectionBinding, HostContextErrorCode as Code,
    },
    netcatty_import::{import_netcatty_core, ImportOptions},
    secrets, store,
    types::{HostProfile, ProxyProfile, ProxyProtocol},
    webdav_sync,
};
use serde_json::Value;

const ALIAS: &str = "fixture";
const MARK: &str = "_host_context";
const LEGACY: &str = include_str!("fixtures/host_context_identity/legacy-hosts.json");
const NETCATTY: &str = include_str!("fixtures/host_context_identity/netcatty.json");
const WORKER: &str = "AGENT2SSH_HM02_STORAGE_WORKER";
const FIRST_PASSWORD: &str = "HM02-SYNTHETIC-LOGIN-BEFORE";
const NEXT_PASSWORD: &str = "HM02-SYNTHETIC-LOGIN-AFTER";

fn profile(alias: &str) -> HostProfile {
    core::list_hosts_core()
        .unwrap()
        .into_iter()
        .find(|host| host.name == alias)
        .unwrap()
}

fn live(alias: &str) -> ConnectionBinding {
    LocalBindings.resolve_binding(alias).unwrap()
}

fn binding_error(alias: &str, code: Code) {
    assert_eq!(LocalBindings.resolve_binding(alias).unwrap_err().code, code);
}

fn stale(binding: &ConnectionBinding, host: Option<&str>) {
    let error = with_current::<()>(binding, host, |_| panic!("a stale binding entered storage"))
        .unwrap_err();
    assert_eq!(error.code, Code::BindingConflict);
}

fn disk(path: &Path) -> Value {
    serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
}

fn worker(stage: &str, dir: &Path) -> Command {
    let mut cmd = Command::new(std::env::current_exe().unwrap());
    cmd.args(["--exact", "storage_worker", "--ignored", "--nocapture"])
        .env(WORKER, stage)
        .env("AGENT2SSH_CONFIG_DIR", dir)
        .env("AGENT2SSH_DAEMON_ADDR", "127.0.0.1:0")
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .env_remove("DYLD_INSERT_LIBRARIES");
    cmd
}

fn in_worker(stage: &str, dir: &Path) {
    let out = worker(stage, dir).output().unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    for marker in [FIRST_PASSWORD, NEXT_PASSWORD] {
        assert!(!stdout.contains(marker) && !stderr.contains(marker));
    }
    assert!(out.status.success(), "{stage}\n{stdout}\n{stderr}");
    assert!(stdout.contains(&format!("worker completed: {stage}")));
}

fn isolated(stage: &str) {
    let dir = tempfile::tempdir().unwrap();
    in_worker(stage, dir.path());
}

#[test]
fn legacy_reads_are_read_only_and_native_edits_preserve_a_binding() {
    isolated("lifecycle");
}

#[test]
fn credentials_rename_and_migration_leave_the_paired_store_consistent() {
    isolated("credentials");
}

#[test]
fn reverting_an_address_account_or_port_does_not_restore_a_previous_binding() {
    isolated("destinations");
}

#[test]
fn proxy_and_jump_changes_suspend_dependents_until_route_confirmation() {
    isolated("routes");
}

#[test]
fn native_trust_changes_do_not_revive_bindings_when_keys_are_reimported() {
    isolated("trust");
}

#[test]
fn supported_replacements_do_not_reuse_foreign_or_historical_bindings() {
    let source = tempfile::tempdir().unwrap();
    let destination = tempfile::tempdir().unwrap();
    in_worker("export", source.path());
    for name in ["hosts.json", "team.json"] {
        fs::copy(source.path().join(name), destination.path().join(name)).unwrap();
    }
    let dir = destination.path().join("host_context");
    fs::create_dir(&dir).unwrap();
    fs::copy(
        source.path().join("host_context/bindings.json"),
        dir.join("bindings.json"),
    )
    .unwrap();
    in_worker("import", destination.path());
}

#[test]
fn exact_paired_restore_does_not_reactivate_a_local_marker() {
    isolated("paired-restore");
}

#[test]
fn copied_and_duplicate_markers_never_resolve_by_alias_alone() {
    isolated("duplicate");
}

#[test]
fn damaged_binding_store_cannot_remove_credentials_before_a_failed_host_write() {
    isolated("broken-bindings");
}

#[test]
fn prepared_directory_ahead_of_hosts_is_safe_and_recovery_can_publish_the_prepared_pair() {
    isolated("prepared");
}

#[test]
fn binding_check_and_content_closure_serialize_across_processes() {
    isolated("concurrency");
}

#[test]
#[ignore = "invoked by the parent storage tests with an isolated config directory"]
fn storage_worker() {
    let stage = std::env::var(WORKER).expect("run through a parent storage test");
    let dir = store::config_dir().unwrap();
    let hosts = dir.join("hosts.json");
    match stage.as_str() {
        "lifecycle" => lifecycle(&dir, &hosts),
        "credentials" => credentials(&dir, &hosts),
        "destinations" => destinations(),
        "routes" => routes(),
        "trust" => trust(&dir),
        "export" => export(&dir, &hosts),
        "import" => import(&dir, &hosts),
        "paired-restore" => paired_restore(&hosts),
        "duplicate" => duplicate(&hosts),
        "broken-bindings" => broken_bindings(&dir, &hosts),
        "prepared" => prepared(&dir, &hosts),
        "concurrency" => concurrency(&dir),
        "hold" => hold(&dir),
        "replace" => replace(&dir),
        _ => panic!("unknown worker stage"),
    }
    println!("worker completed: {stage}");
}

fn fixture() -> HostProfile {
    serde_json::from_value(serde_json::from_str::<Value>(LEGACY).unwrap()["hosts"][0].clone())
        .unwrap()
}

fn new_host() -> ConnectionBinding {
    core::write_host_core(None, None, fixture()).unwrap();
    live(ALIAS)
}

fn lifecycle(dir: &Path, hosts: &Path) {
    let mut legacy: Value = serde_json::from_str(LEGACY).unwrap();
    legacy["future_option"] = Value::Bool(true);
    fs::write(hosts, serde_json::to_vec(&legacy).unwrap()).unwrap();
    let original = fs::read(hosts).unwrap();
    let listed = core::list_hosts_core().unwrap();
    assert_eq!(visible_profiles().unwrap(), listed);
    binding_error(ALIAS, Code::Unbound);
    assert_eq!(fs::read(hosts).unwrap(), original);
    assert!(!dir.join("host_context").exists());

    initialize().unwrap();
    let first = live(ALIAS);
    assert_eq!(core::list_hosts_core().unwrap(), listed);
    assert!(!serde_json::to_string(&listed).unwrap().contains(MARK));
    assert!(disk(hosts)["future_option"].as_bool().unwrap());
    let migrated = fs::read(hosts).unwrap();
    initialize().unwrap();
    assert_eq!(fs::read(hosts).unwrap(), migrated);
    assert!(core::write_host_core(None, None, profile(ALIAS)).is_err());
    assert_eq!(live(ALIAS), first);

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(dir.join("host_context"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o700
        );
    }
    assert_eq!(
        with_current_batch(&[first.clone()], |path| Ok(path.to_owned())).unwrap(),
        dir.canonicalize().unwrap().join("host_context")
    );
    let batch = resolve_many(&[ALIAS.into(), "absent".into(), ALIAS.into()]).unwrap();
    assert_eq!(batch[0].as_ref().unwrap(), &first);
    assert_eq!(batch[1].as_ref().unwrap_err().code, Code::NotFound);
    assert_eq!(batch[2].as_ref().unwrap(), &first);

    let renamed = HostProfile {
        name: "renamed".into(),
        user: Some(" fixture-user ".into()),
        port: Some(22),
        tags: vec!["fixture-tag".into()],
        ..profile(ALIAS)
    };
    core::write_host_core(Some(ALIAS), None, renamed).unwrap();
    assert_eq!(live("renamed"), first);
    stale(&first, Some(ALIAS));
    with_current(&first, Some("renamed"), |_| Ok(())).unwrap();

    // Represent a legacy program's full public serialization, dropping all
    // unknown fields. Ordinary reads leave the newer binding detached.
    fs::write(
        hosts,
        serde_json::to_vec(&store::load_config().unwrap()).unwrap(),
    )
    .unwrap();
    binding_error("renamed", Code::Unbound);
    stale(&first, None);
    assert!(disk(hosts)["hosts"][0].get(MARK).is_none());
    core::update_host_core("renamed", profile("renamed")).unwrap();
    assert_ne!(live("renamed").connection_id, first.connection_id);

    core::remove_host_core("renamed").unwrap();
    binding_error("renamed", Code::NotFound);
    let rebuilt = new_host();
    assert_ne!(rebuilt.connection_id, first.connection_id);
    stale(&first, None);
}

fn credentials(dir: &Path, hosts: &Path) {
    secrets::unlock_or_init("hm02-only-temporary-master").unwrap();
    let first = new_host();
    let original = HostProfile {
        password: Some(FIRST_PASSWORD.into()),
        ..profile(ALIAS)
    };
    core::update_host_core(ALIAS, original).unwrap();
    assert_eq!(live(ALIAS), first);
    assert_eq!(profile(ALIAS).password.as_deref(), Some(FIRST_PASSWORD));
    assert!(visible_profiles().unwrap()[0].password.is_none());
    let next = HostProfile {
        name: "credential-renamed".into(),
        password: Some(NEXT_PASSWORD.into()),
        key_path: Some("/synthetic/key".into()),
        ..profile(ALIAS)
    };
    core::update_host_core(ALIAS, next).unwrap();
    assert_eq!(live("credential-renamed"), first);
    assert_eq!(
        profile("credential-renamed").password.as_deref(),
        Some(NEXT_PASSWORD)
    );
    assert!(!fs::read_to_string(hosts).unwrap().contains(NEXT_PASSWORD));
    let encrypted = fs::read(dir.join("secrets.enc")).unwrap();
    let mut legacy = disk(hosts);
    legacy["hosts"][0].as_object_mut().unwrap().remove(MARK);
    fs::write(hosts, serde_json::to_vec(&legacy).unwrap()).unwrap();
    initialize().unwrap();
    assert_eq!(fs::read(dir.join("secrets.enc")).unwrap(), encrypted);
    assert_eq!(
        disk(hosts)["secrets_generation"],
        legacy["secrets_generation"]
    );
    assert_eq!(
        disk(hosts)["hosts"][0]["password"],
        legacy["hosts"][0]["password"]
    );
    assert_ne!(
        live("credential-renamed").connection_id,
        first.connection_id
    );
}

fn destinations() {
    let original = fixture();
    let mut current = new_host();
    for changed in [
        HostProfile {
            host: "new-address.invalid".into(),
            ..original.clone()
        },
        HostProfile {
            port: Some(2222),
            ..original.clone()
        },
        HostProfile {
            user: Some("new-account".into()),
            ..original.clone()
        },
        HostProfile {
            user: None,
            ..original.clone()
        },
    ] {
        core::update_host_core(ALIAS, changed).unwrap();
        let next = live(ALIAS);
        assert_ne!(next.connection_id, current.connection_id);
        stale(&current, None);
        core::update_host_core(ALIAS, original.clone()).unwrap();
        current = live(ALIAS);
        assert_ne!(current.connection_id, next.connection_id);
        stale(&next, Some(ALIAS));
    }
}

fn routes() {
    let baseline_proxy = ProxyProfile {
        id: "proxy".into(),
        name: "display".into(),
        protocol: ProxyProtocol::Socks5,
        host: "proxy.invalid".into(),
        port: 1080,
        username: Some("proxy-user".into()),
        password: None,
    };
    core::save_proxy_core(baseline_proxy.clone()).unwrap();
    let jump = HostProfile {
        name: "jump".into(),
        host: "jump.invalid".into(),
        proxy_id: Some("proxy".into()),
        ..fixture()
    };
    core::add_host_core(jump).unwrap();
    let destination = HostProfile {
        jump_host: Some("jump".into()),
        ..fixture()
    };
    core::add_host_core(destination).unwrap();
    let first = live(ALIAS);
    let jump_binding = live("jump");
    core::update_host_core(
        "jump",
        HostProfile {
            name: "new-jump".into(),
            ..profile("jump")
        },
    )
    .unwrap();
    assert_eq!(profile(ALIAS).jump_host.as_deref(), Some("new-jump"));
    assert_eq!(live("new-jump"), jump_binding);
    assert_eq!(live(ALIAS), first);

    core::save_proxy_core(ProxyProfile {
        name: "new display".into(),
        ..baseline_proxy.clone()
    })
    .unwrap();
    assert_eq!(live(ALIAS), first);
    core::save_proxy_core(ProxyProfile {
        port: 1081,
        ..baseline_proxy.clone()
    })
    .unwrap();
    binding_error(ALIAS, Code::BindingSuspended);
    binding_error("new-jump", Code::BindingSuspended);
    stale(&first, Some(ALIAS));
    let review = suspended_route_token(ALIAS).unwrap();
    core::save_proxy_core(baseline_proxy).unwrap();
    assert_eq!(
        confirm_route(ALIAS, &review).unwrap_err().code,
        Code::BindingConflict
    );
    binding_error(ALIAS, Code::BindingSuspended);

    let confirmed = confirm_route(ALIAS, &suspended_route_token(ALIAS).unwrap()).unwrap();
    assert_eq!(confirmed.connection_id, first.connection_id);
    assert_ne!(confirmed.binding, first.binding);
    stale(&first, None);
    assert_eq!(live(ALIAS), confirmed);

    core::remove_host_core("new-jump").unwrap();
    binding_error(ALIAS, Code::BindingSuspended);
    assert_eq!(
        suspended_route_token(ALIAS).unwrap_err().code,
        Code::BindingSuspended
    );
    core::add_host_core(HostProfile {
        name: "new-jump".into(),
        host: "jump.invalid".into(),
        proxy_id: Some("proxy".into()),
        ..fixture()
    })
    .unwrap();
    assert_ne!(live("new-jump").connection_id, jump_binding.connection_id);
    binding_error(ALIAS, Code::BindingSuspended);
}

fn trust(dir: &Path) {
    let first = new_host();
    let path = dir.join("ssh-known-hosts-fixture");
    fs::write(
        &path,
        "target.invalid ssh-ed25519 SG0wMi1zeW50aGV0aWM= fixture\n",
    )
    .unwrap();
    assert_eq!(
        embedded_ssh::import_known_hosts_from_ssh(path.to_str())
            .unwrap()
            .imported,
        1
    );
    binding_error(ALIAS, Code::BindingSuspended);
    let confirmed = confirm_route(ALIAS, &suspended_route_token(ALIAS).unwrap()).unwrap();
    assert_eq!(confirmed.connection_id, first.connection_id);
    assert_ne!(confirmed.binding, first.binding);

    assert!(embedded_ssh::remove_known_host_core(ALIAS).unwrap());
    binding_error(ALIAS, Code::BindingSuspended);
    assert_eq!(
        embedded_ssh::import_known_hosts_from_ssh(path.to_str())
            .unwrap()
            .imported,
        1
    );
    binding_error(ALIAS, Code::BindingSuspended);
    stale(&confirmed, None);
    let restored = confirm_route(ALIAS, &suspended_route_token(ALIAS).unwrap()).unwrap();
    assert_eq!(restored.connection_id, first.connection_id);
    assert_ne!(restored.binding, confirmed.binding);
}

fn export(dir: &Path, hosts: &Path) {
    new_host();
    let portable = webdav_sync::collect_sync_files().unwrap();
    assert_eq!(
        portable
            .iter()
            .map(|file| file.path.as_str())
            .collect::<Vec<_>>(),
        ["host-context.v1.json", "hosts.json"]
    );
    assert!(disk(hosts)["hosts"][0][MARK].is_object());
    let team = serde_json::to_vec(&core::export_team_config().unwrap()).unwrap();
    assert!(!String::from_utf8_lossy(&team).contains(MARK));
    fs::write(dir.join("team.json"), team).unwrap();
}

fn import(dir: &Path, hosts: &Path) {
    let foreign = fs::read_to_string(hosts).unwrap();
    let foreign_id = disk(hosts)["hosts"][0][MARK]["connection_id"]
        .as_str()
        .unwrap()
        .to_owned();
    binding_error(ALIAS, Code::BindingSuspended);
    initialize().unwrap();
    let adopted = live(ALIAS);
    assert_ne!(foreign_id, adopted.connection_id);
    let mut team =
        serde_json::from_slice::<core::TeamConfigExport>(&fs::read(dir.join("team.json")).unwrap())
            .unwrap();
    assert_eq!(core::import_team_config(&team).unwrap().hosts_skipped, 1);
    assert_eq!(live(ALIAS), adopted);
    team.hosts[0].role = Some("externally replaced".into());
    assert_eq!(core::import_team_config(&team).unwrap().hosts_updated, 1);
    let local = live(ALIAS);
    assert_ne!(local.connection_id, adopted.connection_id);

    let snapshot = webdav_sync::create_named_snapshot("before-template").unwrap();
    webdav_sync::apply_config_template(&[("hosts.json".into(), foreign.clone())]).unwrap();
    assert_eq!(fs::read_to_string(hosts).unwrap(), foreign);
    binding_error(ALIAS, Code::BindingSuspended);
    webdav_sync::restore_config_snapshot(&snapshot.id).unwrap();
    assert_eq!(live(ALIAS).connection_id, local.connection_id);
    assert_ne!(live(ALIAS).binding, local.binding);
    stale(&local, None);
    initialize().unwrap();

    let path = dir.join("netcatty.json");
    fs::write(&path, NETCATTY).unwrap();
    let before = fs::read(hosts).unwrap();
    let options = ImportOptions {
        skip_credentials: true,
        dry_run: true,
        ..Default::default()
    };
    import_netcatty_core(&path, &options).unwrap();
    assert_eq!(fs::read(hosts).unwrap(), before);
    let report = import_netcatty_core(
        &path,
        &ImportOptions {
            dry_run: false,
            ..options
        },
    )
    .unwrap();
    let copy = report.hosts_imported.first().unwrap();
    assert_ne!(copy, ALIAS);
    assert_ne!(live(copy).connection_id, live(ALIAS).connection_id);
    assert_eq!(profile(copy).host, "other-target.invalid");
}

fn paired_restore(hosts: &Path) {
    secrets::unlock_or_init("hm02-only-temporary-master").unwrap();
    let first = new_host();
    core::update_host_core(
        ALIAS,
        HostProfile {
            password: Some(FIRST_PASSWORD.into()),
            ..profile(ALIAS)
        },
    )
    .unwrap();
    assert_eq!(live(ALIAS), first);
    let original = fs::read(hosts).unwrap();
    let index = config_repair::list_pairs().unwrap().last().unwrap().index;
    // Restore the exact configuration currently associated with the binding.
    let preview = config_repair::restore_preview(index).unwrap();
    config_repair::apply_restore(&preview).unwrap();
    assert_eq!(fs::read(hosts).unwrap(), original);
    binding_error(ALIAS, Code::BindingSuspended);
    stale(&first, Some(ALIAS));
    initialize().unwrap();
    assert_ne!(live(ALIAS).connection_id, first.connection_id);
    assert_eq!(profile(ALIAS).password.as_deref(), Some(FIRST_PASSWORD));
}

fn duplicate(hosts: &Path) {
    let first = new_host();
    let mut raw = disk(hosts);
    let mut forged = raw["hosts"][0].clone();
    forged["name"] = Value::String("copied".into());
    // Even a partially malformed copy of the same ID invalidates both claims.
    forged[MARK].as_object_mut().unwrap().remove("epoch");
    raw["hosts"].as_array_mut().unwrap().push(forged);
    fs::write(hosts, serde_json::to_vec(&raw).unwrap()).unwrap();
    binding_error("copied", Code::BindingSuspended);
    binding_error(ALIAS, Code::BindingSuspended);
    stale(&first, None);
    initialize().unwrap();
    assert_ne!(live(ALIAS).connection_id, first.connection_id);
    assert_ne!(live("copied").connection_id, live(ALIAS).connection_id);
}

fn broken_bindings(dir: &Path, hosts: &Path) {
    secrets::unlock_or_init("hm02-only-temporary-master").unwrap();
    let first = new_host();
    core::add_host_core(HostProfile {
        name: "remove-me".into(),
        password: Some(FIRST_PASSWORD.into()),
        ..fixture()
    })
    .unwrap();
    let remove_me = live("remove-me");
    let storage = dir.join("host_context");
    let directory = storage.join("bindings.json");
    let old_directory = fs::read(&directory).unwrap();
    let old_hosts = fs::read(hosts).unwrap();
    let damaged = b"{broken binding directory";
    fs::write(&directory, damaged).unwrap();
    binding_error(ALIAS, Code::DataUnavailable);
    assert_eq!(fs::read(&directory).unwrap(), damaged);

    // Obstruct namespace retirement. A failed legacy delete must leave its
    // credential in place as well as leaving the original hosts file intact.
    let reset = dir.join(".host-context-namespace");
    fs::create_dir(&reset).unwrap();
    assert!(core::remove_host_core("remove-me").is_err());
    assert_eq!(fs::read(hosts).unwrap(), old_hosts);
    assert_eq!(
        profile("remove-me").password.as_deref(),
        Some(FIRST_PASSWORD)
    );
    assert_eq!(
        secrets::get_secret(&secrets::host_account("remove-me")).as_deref(),
        Some(FIRST_PASSWORD)
    );
    fs::remove_dir(&reset).unwrap();

    // The malformed metadata is now recoverable without touching the
    // existing credential mechanism or the retained diagnostic bytes.
    core::remove_host_core("remove-me").unwrap();
    assert!(secrets::get_secret(&secrets::host_account("remove-me")).is_none());
    binding_error("remove-me", Code::NotFound);
    let archived = fs::read_dir(&storage)
        .unwrap()
        .filter_map(Result::ok)
        .find(|entry| {
            entry
                .file_name()
                .to_string_lossy()
                .starts_with("bindings.quarantine-")
        })
        .expect("damaged directory was not retained");
    assert_eq!(fs::read(archived.path()).unwrap(), damaged);
    stale(&first, None);
    stale(&remove_me, None);

    core::update_host_core(
        ALIAS,
        HostProfile {
            role: Some("after-recovery".into()),
            ..profile(ALIAS)
        },
    )
    .unwrap();
    let fresh = live(ALIAS);
    assert_ne!(fresh.connection_id, first.connection_id);

    // Even restoring both old files with matching bytes cannot cross the
    // durable namespace boundary. The new service can initialize again.
    fs::write(&directory, old_directory).unwrap();
    fs::write(hosts, old_hosts).unwrap();
    binding_error(ALIAS, Code::BindingSuspended);
    stale(&first, Some(ALIAS));
    initialize().unwrap();
    assert_ne!(live(ALIAS).connection_id, first.connection_id);
}

fn prepared(dir: &Path, hosts: &Path) {
    use agent2ssh::store_commit::{self, CommitLog};
    secrets::unlock_or_init("hm02-only-temporary-master").unwrap();
    let before = new_host();
    let old_bytes = fs::read(hosts).unwrap();
    core::update_host_core(
        ALIAS,
        HostProfile {
            host: "prepared.invalid".into(),
            password: Some(FIRST_PASSWORD.into()),
            ..profile(ALIAS)
        },
    )
    .unwrap();
    let published = live(ALIAS);
    let prepared_bytes = fs::read(hosts).unwrap();
    let tmp_name = "hosts.json.tmp.synthetic";
    fs::write(dir.join(tmp_name), &prepared_bytes).unwrap();
    fs::write(hosts, &old_bytes).unwrap();
    // This simulates the real publish order between preparing the binding
    // directory and replaying the already durable credential pair.
    store_commit::begin(&CommitLog {
        version: 1,
        hosts_sha256: store_commit::sha256_bytes(&prepared_bytes),
        secrets_sha256: store_commit::sha256_file(&dir.join("secrets.enc"))
            .unwrap()
            .unwrap(),
        secrets_generation: disk(&dir.join(tmp_name))["secrets_generation"]
            .as_u64()
            .unwrap(),
        tmp_name: tmp_name.into(),
    })
    .unwrap();
    stale(&before, None);
    stale(&published, None);
    assert_eq!(fs::read(hosts).unwrap(), old_bytes);
    initialize().unwrap();
    assert_eq!(fs::read(hosts).unwrap(), prepared_bytes);
    assert_eq!(live(ALIAS), published);
    stale(&before, None);
}

fn wait_for(path: &Path) {
    let start = Instant::now();
    while !path.exists() {
        assert!(
            start.elapsed() < Duration::from_secs(10),
            "missing {}",
            path.display()
        );
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn concurrency(dir: &Path) {
    let before = new_host();
    let holder = worker("hold", dir)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    wait_for(&dir.join("holding"));
    let writer = worker("replace", dir)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    wait_for(&dir.join("writing"));
    std::thread::sleep(Duration::from_millis(120));
    assert!(!dir.join("done").exists());
    fs::write(dir.join("release"), "").unwrap();
    for child in [holder, writer] {
        let output = child.wait_with_output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    assert!(dir.join("done").exists());
    stale(&before, Some(ALIAS));
    assert_ne!(live(ALIAS).connection_id, before.connection_id);
}

fn hold(dir: &Path) {
    let binding = live(ALIAS);
    with_current(&binding, Some(ALIAS), |path| {
        assert_eq!(path, dir.canonicalize().unwrap().join("host_context"));
        fs::write(dir.join("holding"), "").unwrap();
        wait_for(&dir.join("release"));
        Ok(())
    })
    .unwrap();
}

fn replace(dir: &Path) {
    fs::write(dir.join("writing"), "").unwrap();
    core::update_host_core(
        ALIAS,
        HostProfile {
            host: "replacement.invalid".into(),
            ..profile(ALIAS)
        },
    )
    .unwrap();
    fs::write(dir.join("done"), "").unwrap();
}
