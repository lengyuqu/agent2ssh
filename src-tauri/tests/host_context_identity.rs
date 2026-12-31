//! G0 disk compatibility probes and executable binding decisions. The test-only
//! encoder models a proposed field. No production writer knows how to emit it.

#[path = "../src/host_context/identity.rs"]
mod identity;

use std::{fs, path::Path, process::Command};

use agent2ssh::{
    config_pair, config_repair, core,
    netcatty_import::{import_netcatty_core, ImportOptions},
    secrets, store,
    types::{AppConfig, HostProfile, ProxyProfile, ProxyProtocol},
    webdav_sync,
};
use identity::{BindingError, Directory, DiskMark, ResolvedBinding, Route, SaveIntent, MARK_FIELD};
use serde_json::{json, Value};
use uuid::Uuid;

const ALIAS: &str = "fixture";
const LEGACY: &str = include_str!("fixtures/host_context_identity/legacy-hosts.json");
const NETCATTY: &str = include_str!("fixtures/host_context_identity/netcatty.json");
const WORKER: &str = "AGENT2SSH_HM02_STORAGE_WORKER";
const FIRST_PASSWORD: &str = "HM02-SYNTHETIC-LOGIN-BEFORE";
const NEXT_PASSWORD: &str = "HM02-SYNTHETIC-LOGIN-AFTER";

fn host(config: &AppConfig, alias: &str) -> HostProfile {
    config
        .hosts
        .iter()
        .find(|host| host.name == alias)
        .unwrap()
        .clone()
}

fn raw(config: &AppConfig) -> Value {
    serde_json::to_value(config).unwrap()
}

fn mark(disk: &mut Value, alias: &str, marker: DiskMark) {
    let host = disk["hosts"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|host| host["name"] == alias)
        .unwrap();
    host[MARK_FIELD] = serde_json::to_value(marker).unwrap();
}

fn simple_route(config: &AppConfig, alias: &str) -> Route {
    Route::capture(config, alias, |_| None, |_| Ok(None)).unwrap()
}

fn bind(
    dir: &mut Directory,
    previous: Option<(&Value, &str)>,
    next_disk: &mut Value,
    alias: &str,
    route: Route,
    intent: SaveIntent,
) -> DiskMark {
    let marker = dir.save(previous, alias, route, intent).unwrap();
    mark(next_disk, alias, marker);
    marker
}

fn direct_fixture() -> (Directory, AppConfig, Value, ResolvedBinding) {
    let mut dir = Directory::new();
    let config: AppConfig = serde_json::from_str(LEGACY).unwrap();
    let mut disk: Value = serde_json::from_str(LEGACY).unwrap();
    let route = simple_route(&config, ALIAS);
    bind(
        &mut dir,
        None,
        &mut disk,
        ALIAS,
        route.clone(),
        SaveIntent::Create,
    );
    let binding = dir.resolve(&disk, ALIAS, &route, None).unwrap();
    (dir, config, disk, binding)
}

#[test]
fn primary_destination_changes_issue_new_ids_even_if_changed_back() {
    let dir = tempfile::tempdir().unwrap();
    in_worker("destination", dir.path());
}

fn disk_destination_changes(path: &Path) {
    let changes: [(&str, fn(&mut HostProfile)); 3] = [
        ("user", |host| host.user = Some("other-user".into())),
        ("address", |host| host.host = "other-target.invalid".into()),
        ("port", |host| host.port = Some(2222)),
    ];
    for (field, change) in changes {
        let (mut dir, original, before, old) = direct_fixture();
        write_hosts(path, &before);
        let mut edited = host(&store::load_config().unwrap(), ALIAS);
        change(&mut edited);
        core::write_host_core(Some(ALIAS), None, edited).unwrap();
        let config = store::load_config().unwrap();
        let route = simple_route(&config, ALIAS);
        let mut after = read_hosts(path);
        assert!(after["hosts"][0].get(MARK_FIELD).is_none());
        bind(
            &mut dir,
            Some((&before, ALIAS)),
            &mut after,
            ALIAS,
            route.clone(),
            SaveIntent::Edit,
        );
        let new = dir.resolve(&after, ALIAS, &route, None).unwrap();
        assert_ne!(new.connection_id, old.connection_id, "{field}");
        assert_eq!(
            dir.resolve(&after, ALIAS, &route, Some(old.binding)),
            Err(BindingError::Conflict),
            "{field}"
        );
        let old_route = simple_route(&original, ALIAS);
        assert_eq!(
            dir.resolve(&before, ALIAS, &old_route, None),
            Err(BindingError::Suspended),
            "{field}"
        );
        write_hosts(path, &after);
        core::write_host_core(Some(ALIAS), None, host(&original, ALIAS)).unwrap();
        let mut reverted = read_hosts(path);
        assert_eq!(
            simple_route(&store::load_config().unwrap(), ALIAS),
            old_route
        );
        bind(
            &mut dir,
            Some((&after, ALIAS)),
            &mut reverted,
            ALIAS,
            old_route.clone(),
            SaveIntent::Edit,
        );
        let third = dir.resolve(&reverted, ALIAS, &old_route, None).unwrap();
        assert_ne!(third.connection_id, old.connection_id, "{field}");
        assert_ne!(third.connection_id, new.connection_id, "{field}");
    }
}

#[test]
fn same_endpoint_distinct_profiles_and_aliased_duplicate_claims_stay_separate() {
    let (mut dir, mut config, disk, original) = direct_fixture();
    let mut other_host = host(&config, ALIAS);
    other_host.name = "copy".into();
    config.hosts.push(other_host);
    let mut copy = disk.clone();
    let mut copied_host = copy["hosts"][0].clone();
    copied_host["name"] = json!("copy");
    copy["hosts"].as_array_mut().unwrap().push(copied_host);
    let primary = simple_route(&config, ALIAS);
    let copied_route = simple_route(&config, "copy");
    assert_eq!(
        dir.resolve(&copy, "copy", &copied_route, None),
        Err(BindingError::Suspended)
    );
    assert_eq!(
        dir.resolve(&copy, ALIAS, &primary, None),
        Err(BindingError::Suspended)
    );
    copy["hosts"][1][MARK_FIELD]["epoch"] = json!("invalid-epoch");
    assert_eq!(
        dir.resolve(&copy, ALIAS, &primary, Some(original.binding)),
        Err(BindingError::Conflict)
    );
    bind(
        &mut dir,
        None,
        &mut copy,
        "copy",
        copied_route.clone(),
        SaveIntent::Create,
    );
    let copied = dir.resolve(&copy, "copy", &copied_route, None).unwrap();
    assert_ne!(copied.connection_id, original.connection_id);
    assert_eq!(dir.resolve(&copy, ALIAS, &primary, None).unwrap(), original);
    assert_eq!(
        dir.resolve(&copy, "copy", &copied_route, Some(original.binding)),
        Err(BindingError::Conflict)
    );

    let mut duplicate_alias = copy.clone();
    duplicate_alias["hosts"][1]["name"] = json!(ALIAS);
    assert_eq!(
        dir.resolve(&duplicate_alias, ALIAS, &primary, None),
        Err(BindingError::Suspended)
    );
}

#[test]
fn route_changes_suspend_and_confirmation_reuses_only_content_id() {
    let (mut dir, mut config, mut disk, _) = direct_fixture();
    config.hosts[0].jump_host = Some("bastion".into());
    config.hosts[0].proxy_id = Some("proxy".into());
    let mut bastion = host(&config, ALIAS);
    bastion.name = "bastion".into();
    bastion.host = "bastion.invalid".into();
    bastion.jump_host = None;
    bastion.proxy_id = None;
    config.hosts.push(bastion);
    config.proxies.push(ProxyProfile {
        id: "proxy".into(),
        name: "display name".into(),
        protocol: ProxyProtocol::Socks5,
        host: "proxy.invalid".into(),
        port: 1080,
        username: Some("proxy-user".into()),
        password: Some(FIRST_PASSWORD.into()),
    });
    disk["hosts"]
        .as_array_mut()
        .unwrap()
        .push(json!(config.hosts[1]));
    let bastion_route = simple_route(&config, "bastion");
    let marker = bind(
        &mut dir,
        None,
        &mut disk,
        "bastion",
        bastion_route.clone(),
        SaveIntent::Create,
    );
    let bastion_id = dir
        .resolve(&disk, "bastion", &bastion_route, None)
        .unwrap()
        .connection_id;
    let trust = Uuid::new_v4();
    let route_for = |config: &AppConfig, trust_epoch| {
        Route::capture(
            config,
            ALIAS,
            |alias| matches!(alias, "bastion" | "renamed-bastion").then_some(bastion_id),
            |_| Ok(Some(trust_epoch)),
        )
        .unwrap()
    };
    let original_route = route_for(&config, trust);
    disk["hosts"][0] = json!(config.hosts[0]);
    bind(
        &mut dir,
        None,
        &mut disk,
        ALIAS,
        original_route.clone(),
        SaveIntent::Replace,
    );
    let original = dir.resolve(&disk, ALIAS, &original_route, None).unwrap();

    let mut renamed = config.clone();
    renamed.hosts[0].jump_host = Some("renamed-bastion".into());
    renamed.hosts[1].name = "renamed-bastion".into();
    renamed.hosts[1].password = Some(NEXT_PASSWORD.into());
    renamed.hosts[1].key_path = Some("fixture-key-path-marker".into());
    renamed.hosts[1].passphrase = Some(FIRST_PASSWORD.into());
    renamed.proxies[0].name = "renamed proxy".into();
    renamed.proxies[0].password = Some(NEXT_PASSWORD.into());
    let route = route_for(&renamed, trust);
    let mut next = raw(&renamed);
    bind(
        &mut dir,
        Some((&disk, "bastion")),
        &mut next,
        "renamed-bastion",
        simple_route(&renamed, "renamed-bastion"),
        SaveIntent::Edit,
    );
    assert_eq!(next["hosts"][1][MARK_FIELD], json!(marker));
    bind(
        &mut dir,
        Some((&disk, ALIAS)),
        &mut next,
        ALIAS,
        route.clone(),
        SaveIntent::Edit,
    );
    assert_eq!(dir.resolve(&next, ALIAS, &route, None).unwrap(), original);

    let mut changed_proxy = renamed.clone();
    changed_proxy.proxies[0].port = 1081;
    let mut changed_jump = renamed.clone();
    changed_jump.hosts[1].host = "second-bastion.invalid".into();
    let mut changed_proxy_user = renamed.clone();
    changed_proxy_user.proxies[0].username = Some("second-proxy-user".into());
    let mut changed_proxy_protocol = renamed.clone();
    changed_proxy_protocol.proxies[0].protocol = ProxyProtocol::Http;
    let mut missing = renamed.clone();
    missing.hosts.pop();
    let mut cycle = renamed.clone();
    cycle.hosts[1].jump_host = Some(ALIAS.into());
    let mut repeated_proxy = renamed.clone();
    repeated_proxy.proxies.push(renamed.proxies[0].clone());
    let different_jump_id = Route::capture(
        &renamed,
        ALIAS,
        |_| Some(Uuid::new_v4()),
        |_| Ok(Some(trust)),
    )
    .unwrap();
    let trust_unreadable = Route::capture(
        &renamed,
        ALIAS,
        |_| Some(bastion_id),
        |_| Err(BindingError::Suspended),
    )
    .unwrap();
    for changed_route in [
        route_for(&changed_proxy, trust),
        route_for(&changed_jump, trust),
        route_for(&changed_proxy_user, trust),
        route_for(&changed_proxy_protocol, trust),
        route_for(&renamed, Uuid::new_v4()),
        route_for(&missing, trust),
        route_for(&cycle, trust),
        route_for(&repeated_proxy, trust),
        different_jump_id,
        trust_unreadable,
    ] {
        assert_eq!(
            dir.resolve(&next, ALIAS, &changed_route, None),
            Err(BindingError::Suspended)
        );
        assert_eq!(
            dir.resolve(&next, ALIAS, &changed_route, Some(original.binding)),
            Err(BindingError::Conflict)
        );
    }

    let unknown_route = route_for(&missing, trust);
    assert_eq!(
        dir.save(
            Some((&next, ALIAS)),
            ALIAS,
            unknown_route,
            SaveIntent::ConfirmRoute
        ),
        Err(BindingError::Suspended)
    );
    let new_route = route_for(&changed_proxy, trust);
    let mut suspended = next.clone();
    let new_mark = dir
        .reconcile_route(&next, ALIAS, new_route.clone())
        .unwrap();
    mark(&mut suspended, ALIAS, new_mark);
    assert_eq!(
        dir.resolve(&suspended, ALIAS, &new_route, None),
        Err(BindingError::Suspended)
    );

    let mut returned = next.clone();
    let new_mark = dir
        .reconcile_route(&suspended, ALIAS, original_route.clone())
        .unwrap();
    mark(&mut returned, ALIAS, new_mark);
    assert_eq!(
        dir.resolve(&returned, ALIAS, &original_route, None),
        Err(BindingError::Suspended)
    );
    let mut confirmed = returned.clone();
    bind(
        &mut dir,
        Some((&returned, ALIAS)),
        &mut confirmed,
        ALIAS,
        original_route.clone(),
        SaveIntent::ConfirmRoute,
    );
    let current = dir
        .resolve(&confirmed, ALIAS, &original_route, None)
        .unwrap();
    assert_eq!(current.connection_id, original.connection_id);
    assert_ne!(current.binding, original.binding);
    assert_eq!(
        dir.resolve(&next, ALIAS, &original_route, None),
        Err(BindingError::Suspended)
    );
    let directory_data = serde_json::to_string(&dir).unwrap();
    for marker in [FIRST_PASSWORD, NEXT_PASSWORD, "fixture-key-path-marker"] {
        assert!(!directory_data.contains(marker));
    }
}

#[test]
fn create_conflict_and_explicit_replacement_have_different_meaning() {
    let (mut dir, config, disk, original) = direct_fixture();
    let route = simple_route(&config, ALIAS);
    assert_eq!(
        dir.save(
            Some((&disk, ALIAS)),
            ALIAS,
            route.clone(),
            SaveIntent::Create
        ),
        Err(BindingError::Conflict)
    );
    assert_eq!(dir.resolve(&disk, ALIAS, &route, None).unwrap(), original);
    let mut replaced = disk.clone();
    bind(
        &mut dir,
        Some((&disk, ALIAS)),
        &mut replaced,
        ALIAS,
        route.clone(),
        SaveIntent::Replace,
    );
    let current = dir.resolve(&replaced, ALIAS, &route, None).unwrap();
    assert_ne!(current.connection_id, original.connection_id);
    assert_eq!(
        dir.resolve(&replaced, ALIAS, &route, Some(original.binding)),
        Err(BindingError::Conflict)
    );
}

#[test]
fn partial_directory_and_host_publications_fail_closed() {
    let (mut dir, mut config, old_disk, old) = direct_fixture();
    let original_route = simple_route(&config, ALIAS);
    let previous_directory = serde_json::to_vec(&dir).unwrap();
    config.hosts[0].name = "renamed".into();
    let mut next_disk = raw(&config);
    bind(
        &mut dir,
        Some((&old_disk, ALIAS)),
        &mut next_disk,
        "renamed",
        original_route.clone(),
        SaveIntent::Edit,
    );
    let next_directory = serde_json::to_vec(&dir).unwrap();
    let before: Directory = serde_json::from_slice(&previous_directory).unwrap();
    let after: Directory = serde_json::from_slice(&next_directory).unwrap();
    assert_eq!(
        before.resolve(&next_disk, "renamed", &original_route, None),
        Err(BindingError::Suspended)
    );
    assert_eq!(
        after.resolve(&old_disk, ALIAS, &original_route, Some(old.binding)),
        Err(BindingError::Conflict)
    );
    assert_eq!(
        after
            .resolve(&next_disk, "renamed", &original_route, Some(old.binding))
            .unwrap(),
        old
    );
}

fn read_hosts(path: &Path) -> Value {
    serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
}

fn write_hosts(path: &Path, disk: &Value) {
    fs::write(path, serde_json::to_vec(disk).unwrap()).unwrap();
    store::refresh_resolved_credentials();
}

fn in_worker(stage: &str, dir: &Path) {
    let out = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "storage_worker", "--ignored", "--nocapture"])
        .env(WORKER, stage)
        .env("AGENT2SSH_CONFIG_DIR", dir)
        .env("AGENT2SSH_DAEMON_ADDR", "127.0.0.1:0")
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .env_remove("DYLD_INSERT_LIBRARIES")
        .output()
        .unwrap();
    for marker in [FIRST_PASSWORD, NEXT_PASSWORD] {
        assert!(!String::from_utf8_lossy(&out.stdout).contains(marker));
        assert!(!String::from_utf8_lossy(&out.stderr).contains(marker));
    }
    assert!(
        out.status.success(),
        "{stage}\n{}\n{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(String::from_utf8_lossy(&out.stdout).contains(&format!("worker completed: {stage}")));
}

#[test]
fn legacy_load_write_edit_and_remove_use_real_host_storage() {
    let dir = tempfile::tempdir().unwrap();
    in_worker("lifecycle", dir.path());
}

#[test]
fn import_copy_template_and_named_restore_use_two_real_config_dirs() {
    let source = tempfile::tempdir().unwrap();
    let destination = tempfile::tempdir().unwrap();
    in_worker("exports", source.path());
    fs::copy(
        source.path().join("hosts.json"),
        destination.path().join("foreign.json"),
    )
    .unwrap();
    fs::copy(
        source.path().join("team.json"),
        destination.path().join("team.json"),
    )
    .unwrap();
    in_worker("imports", destination.path());
}

#[test]
fn paired_restore_can_restore_candidate_marker_bytes_but_has_no_local_binding_authority() {
    let dir = tempfile::tempdir().unwrap();
    in_worker("pairs", dir.path());
}

#[test]
#[ignore = "invoked by the parent storage tests with an isolated config directory"]
fn storage_worker() {
    let stage = std::env::var(WORKER).expect("run through a parent storage test");
    let dir = store::config_dir().unwrap();
    let hosts_path = dir.join("hosts.json");
    match stage.as_str() {
        "lifecycle" => disk_lifecycle(&hosts_path),
        "destination" => disk_destination_changes(&hosts_path),
        "proxy-rollback" => disk_proxy_rollback(&hosts_path),
        "exports" => disk_exports(&dir, &hosts_path),
        "imports" => disk_imports(&dir, &hosts_path),
        "pairs" => disk_paired_restore(&hosts_path),
        _ => panic!("unknown worker stage"),
    }
    println!("worker completed: {stage}");
}

fn disk_lifecycle(path: &Path) {
    fs::write(path, LEGACY).unwrap();
    let legacy_config = store::load_config().unwrap();
    let legacy = read_hosts(path);
    assert_eq!(core::list_hosts_core().unwrap(), legacy_config.hosts);
    assert_eq!(fs::read_to_string(path).unwrap(), LEGACY);
    let mut dir = Directory::new();
    let route = simple_route(&legacy_config, ALIAS);
    assert_eq!(
        dir.resolve(&legacy, ALIAS, &route, None),
        Err(BindingError::Unbound)
    );
    let mut with_mark = legacy.clone();
    bind(
        &mut dir,
        Some((&legacy, ALIAS)),
        &mut with_mark,
        ALIAS,
        route.clone(),
        SaveIntent::Edit,
    );
    let first = dir.resolve(&with_mark, ALIAS, &route, None).unwrap();
    write_hosts(path, &with_mark);
    assert_eq!(store::load_config().unwrap().hosts, legacy_config.hosts);
    assert_eq!(read_hosts(path), with_mark);

    let same_host = host(&legacy_config, ALIAS);
    let error = core::write_host_core(None, None, same_host.clone()).unwrap_err();
    assert!(matches!(
        error.downcast_ref(),
        Some(core::HostWriteError::Conflict(_))
    ));
    assert_eq!(read_hosts(path), with_mark);
    let mut rejected = same_host.clone();
    rejected.host.clear();
    assert!(core::update_host_core(ALIAS, rejected).is_err());
    assert_eq!(read_hosts(path), with_mark);

    // A real legacy writer reads the extension and then strips it on save.
    store::save_config(&store::load_config().unwrap()).unwrap();
    let rewritten = read_hosts(path);
    assert!(rewritten["hosts"][0].get(MARK_FIELD).is_none());
    assert_eq!(
        dir.resolve(&rewritten, ALIAS, &route, None),
        Err(BindingError::Unbound)
    );
    assert_eq!(
        dir.resolve(&rewritten, ALIAS, &route, Some(first.binding)),
        Err(BindingError::Conflict)
    );
    let mut migrated = rewritten.clone();
    bind(
        &mut dir,
        Some((&rewritten, ALIAS)),
        &mut migrated,
        ALIAS,
        route.clone(),
        SaveIntent::Edit,
    );
    let migrated_binding = dir.resolve(&migrated, ALIAS, &route, None).unwrap();
    assert_ne!(migrated_binding.connection_id, first.connection_id);
    write_hosts(path, &migrated);

    // The baseline writer drops the simulated field. The explicit old alias
    // and new output feed the prototype; no production carry-forward is implied.
    let mut renamed = same_host;
    renamed.name = "renamed".into();
    renamed.tags = vec!["fixture-grouping".into()];
    renamed.user = Some(" fixture-user ".into());
    renamed.port = Some(22);
    core::write_host_core(Some(ALIAS), None, renamed).unwrap();
    let mut after = read_hosts(path);
    assert_eq!(after["hosts"][0]["name"], json!("renamed"));
    assert!(after["hosts"][0].get(MARK_FIELD).is_none());
    let renamed_route = simple_route(&store::load_config().unwrap(), "renamed");
    bind(
        &mut dir,
        Some((&migrated, ALIAS)),
        &mut after,
        "renamed",
        renamed_route.clone(),
        SaveIntent::Edit,
    );
    assert_eq!(
        dir.resolve(&after, "renamed", &renamed_route, None)
            .unwrap(),
        migrated_binding
    );
    assert_eq!(
        dir.resolve(&after, ALIAS, &route, Some(migrated_binding.binding)),
        Err(BindingError::Conflict)
    );
    write_hosts(path, &after);

    secrets::unlock_with_intent("hm02-fixture-master", secrets::UnlockIntent::Initialize).unwrap();
    let mut rotated = host(&store::load_config().unwrap(), "renamed");
    rotated.password = Some(FIRST_PASSWORD.into());
    core::update_host_core("renamed", rotated.clone()).unwrap();
    let mut password_before = read_hosts(path);
    let previous_secret = password_before["hosts"][0]["password"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(secrets::is_secret_ref(&previous_secret));
    bind(
        &mut dir,
        Some((&after, "renamed")),
        &mut password_before,
        "renamed",
        renamed_route.clone(),
        SaveIntent::Edit,
    );
    write_hosts(path, &password_before);
    rotated.password = Some(NEXT_PASSWORD.into());
    core::update_host_core("renamed", rotated).unwrap();
    let mut password_after = read_hosts(path);
    let current_secret = password_after["hosts"][0]["password"].as_str().unwrap();
    assert!(secrets::is_secret_ref(current_secret));
    assert_ne!(previous_secret, current_secret);
    let rotated_route = simple_route(&store::load_config().unwrap(), "renamed");
    bind(
        &mut dir,
        Some((&password_before, "renamed")),
        &mut password_after,
        "renamed",
        rotated_route.clone(),
        SaveIntent::Edit,
    );
    assert_eq!(
        dir.resolve(&password_after, "renamed", &rotated_route, None)
            .unwrap(),
        migrated_binding
    );
    write_hosts(path, &password_after);

    let mut new_profile = host(&store::load_config().unwrap(), "renamed");
    new_profile.password = None;
    core::remove_host_core("renamed").unwrap();
    dir.remove("renamed");
    assert!(store::load_config().unwrap().hosts.is_empty());
    core::write_host_core(None, None, new_profile).unwrap();
    let mut recreated = read_hosts(path);
    bind(
        &mut dir,
        None,
        &mut recreated,
        "renamed",
        rotated_route.clone(),
        SaveIntent::Create,
    );
    let new = dir
        .resolve(&recreated, "renamed", &rotated_route, None)
        .unwrap();
    assert_ne!(new.connection_id, migrated_binding.connection_id);
    assert_eq!(
        dir.resolve(
            &recreated,
            "renamed",
            &rotated_route,
            Some(migrated_binding.binding)
        ),
        Err(BindingError::Conflict)
    );
    assert_eq!(
        dir.resolve(&password_after, "renamed", &rotated_route, None),
        Err(BindingError::Suspended)
    );
}

fn disk_exports(config_dir: &Path, path: &Path) {
    let (dir, _, disk, _) = direct_fixture();
    write_hosts(path, &disk);
    let local_dir = config_dir.join("host_context");
    fs::create_dir(&local_dir).unwrap();
    fs::write(
        local_dir.join("identity.json"),
        serde_json::to_vec(&dir).unwrap(),
    )
    .unwrap();
    let files = webdav_sync::collect_sync_files().unwrap();
    assert_eq!(files.len(), 1);
    assert_eq!(files[0].path, "hosts.json");
    assert_eq!(
        files[0].sha256,
        agent2ssh::store_commit::sha256_file(path).unwrap().unwrap()
    );
    let export = serde_json::to_vec(&core::export_team_config().unwrap()).unwrap();
    assert!(!String::from_utf8_lossy(&export).contains(MARK_FIELD));
    fs::write(config_dir.join("team.json"), export).unwrap();
}

fn disk_imports(config_dir: &Path, path: &Path) {
    let foreign = fs::read_to_string(config_dir.join("foreign.json")).unwrap();
    let foreign_disk: Value = serde_json::from_str(&foreign).unwrap();
    let team = serde_json::from_slice(&fs::read(config_dir.join("team.json")).unwrap()).unwrap();
    assert_eq!(core::import_team_config(&team).unwrap().hosts_added, 1);
    assert!(read_hosts(path)["hosts"][0].get(MARK_FIELD).is_none());
    let local_config = store::load_config().unwrap();
    let local_route = simple_route(&local_config, ALIAS);
    let mut dir = Directory::new();
    let mut local = read_hosts(path);
    assert_eq!(
        dir.resolve(&foreign_disk, ALIAS, &local_route, None),
        Err(BindingError::Suspended)
    );
    bind(
        &mut dir,
        None,
        &mut local,
        ALIAS,
        local_route.clone(),
        SaveIntent::Create,
    );
    let local_binding = dir.resolve(&local, ALIAS, &local_route, None).unwrap();
    assert_ne!(
        local["hosts"][0][MARK_FIELD]["connection_id"],
        foreign_disk["hosts"][0][MARK_FIELD]["connection_id"]
    );
    write_hosts(path, &local);
    let snapshot = webdav_sync::create_named_snapshot("hm02-local-mark").unwrap();
    webdav_sync::apply_config_template(&[("hosts.json".into(), foreign.clone())]).unwrap();
    assert_eq!(fs::read_to_string(path).unwrap(), foreign);
    assert_eq!(store::load_config().unwrap().hosts, local_config.hosts);
    assert_eq!(
        dir.resolve(
            &foreign_disk,
            ALIAS,
            &local_route,
            Some(local_binding.binding)
        ),
        Err(BindingError::Conflict)
    );

    // Simulate a required G1 restore notification before invoking the real file restore.
    dir.invalidate_for_restore();
    webdav_sync::restore_config_snapshot(&snapshot.id).unwrap();
    let restored = read_hosts(path);
    assert_eq!(restored, local);
    assert_eq!(
        dir.resolve(&restored, ALIAS, &local_route, Some(local_binding.binding)),
        Err(BindingError::Conflict)
    );
    assert_eq!(
        dir.resolve(&restored, ALIAS, &local_route, None),
        Err(BindingError::Suspended)
    );

    let import_path = config_dir.join("netcatty.json");
    fs::write(&import_path, NETCATTY).unwrap();
    let options = ImportOptions {
        skip_credentials: true,
        dry_run: true,
        ..Default::default()
    };
    import_netcatty_core(&import_path, &options).unwrap();
    assert_eq!(read_hosts(path), restored);
    import_netcatty_core(
        &import_path,
        &ImportOptions {
            dry_run: false,
            ..options
        },
    )
    .unwrap();
    let mapped = store::load_config().unwrap();
    assert_eq!(mapped.hosts.len(), 2);
    let copy_alias = mapped
        .hosts
        .iter()
        .find(|host| host.name != ALIAS)
        .unwrap()
        .name
        .clone();
    assert_eq!(host(&mapped, ALIAS).host, "target.invalid");
    assert_eq!(host(&mapped, &copy_alias).host, "other-target.invalid");
    let mut imported = read_hosts(path);
    assert!(imported["hosts"]
        .as_array()
        .unwrap()
        .iter()
        .all(|entry| entry.get(MARK_FIELD).is_none()));
    let copy_route = simple_route(&mapped, &copy_alias);
    bind(
        &mut dir,
        None,
        &mut imported,
        &copy_alias,
        copy_route.clone(),
        SaveIntent::Create,
    );
    let copy_binding = dir
        .resolve(&imported, &copy_alias, &copy_route, None)
        .unwrap();
    assert_ne!(copy_binding.connection_id, local_binding.connection_id);
    assert_eq!(
        dir.resolve(
            &imported,
            &copy_alias,
            &copy_route,
            Some(local_binding.binding)
        ),
        Err(BindingError::Conflict)
    );
}

fn disk_paired_restore(path: &Path) {
    fs::write(path, LEGACY).unwrap();
    secrets::unlock_with_intent("hm02-fixture-master", secrets::UnlockIntent::Initialize).unwrap();
    let mut new = host(&store::load_config().unwrap(), ALIAS);
    new.password = Some(FIRST_PASSWORD.into());
    core::update_host_core(ALIAS, new).unwrap();
    let config = store::load_config().unwrap();
    let route = simple_route(&config, ALIAS);
    let mut dir = Directory::new();
    let mut paired = read_hosts(path);
    bind(
        &mut dir,
        None,
        &mut paired,
        ALIAS,
        route.clone(),
        SaveIntent::Create,
    );
    let old = dir.resolve(&paired, ALIAS, &route, None).unwrap();
    write_hosts(path, &paired);
    config_pair::record_current_pair();
    let expected_pair = config_repair::list_pairs().unwrap().last().unwrap().index;
    let original_bytes = fs::read(path).unwrap();

    let mut without = paired.clone();
    without["hosts"][0]
        .as_object_mut()
        .unwrap()
        .remove(MARK_FIELD);
    write_hosts(path, &without);
    assert_eq!(
        dir.resolve(&without, ALIAS, &route, None),
        Err(BindingError::Unbound)
    );
    let preview = config_repair::restore_preview(expected_pair).unwrap();
    assert!(preview.hashes_match);
    config_repair::apply_restore(&preview).unwrap();
    assert_eq!(fs::read(path).unwrap(), original_bytes);
    assert_eq!(
        host(&store::load_config().unwrap(), ALIAS).host,
        "target.invalid"
    );
    // The baseline restore alone revives a marker. G1 must invalidate the local
    // directory under lock before publishing bytes, including an exact rollback.
    let restored = read_hosts(path);
    assert_eq!(dir.resolve(&restored, ALIAS, &route, None).unwrap(), old);
    dir.invalidate_for_restore();
    assert_eq!(
        dir.resolve(&restored, ALIAS, &route, Some(old.binding)),
        Err(BindingError::Conflict)
    );
    assert_eq!(
        dir.resolve(&restored, ALIAS, &route, None),
        Err(BindingError::Suspended)
    );
}

#[test]
fn proxy_save_and_revert_requires_a_dependent_binding_update() {
    let dir = tempfile::tempdir().unwrap();
    in_worker("proxy-rollback", dir.path());
}

fn disk_proxy_rollback(path: &Path) {
    fs::write(path, LEGACY).unwrap();
    let proxy = ProxyProfile {
        id: "fixture-proxy".into(),
        name: "fixture proxy".into(),
        protocol: ProxyProtocol::Http,
        host: "proxy.invalid".into(),
        port: 8080,
        username: None,
        password: None,
    };
    core::save_proxy_core(proxy.clone()).unwrap();
    let mut target = host(&store::load_config().unwrap(), ALIAS);
    target.proxy_id = Some(proxy.id.clone());
    core::write_host_core(Some(ALIAS), None, target.clone()).unwrap();
    let mut dir = Directory::new();
    let mut before = read_hosts(path);
    let route_before = simple_route(&store::load_config().unwrap(), ALIAS);
    let initial_mark = bind(
        &mut dir,
        None,
        &mut before,
        ALIAS,
        route_before.clone(),
        SaveIntent::Create,
    );
    let initial = dir.resolve(&before, ALIAS, &route_before, None).unwrap();
    write_hosts(path, &before);
    let mut moved = proxy.clone();
    moved.port += 1;
    core::save_proxy_core(moved).unwrap();
    let mut changed = read_hosts(path);
    let changed_config = store::load_config().unwrap();
    let changed_route = simple_route(&changed_config, ALIAS);
    assert_eq!(host(&changed_config, ALIAS), target);
    assert_ne!(changed_route, route_before);
    assert!(changed["hosts"][0].get(MARK_FIELD).is_none());
    mark(&mut changed, ALIAS, initial_mark);
    assert_eq!(
        dir.resolve(&changed, ALIAS, &changed_route, Some(initial.binding)),
        Err(BindingError::Conflict)
    );
    let changed_mark = dir
        .reconcile_route(&before, ALIAS, changed_route.clone())
        .unwrap();
    mark(&mut changed, ALIAS, changed_mark);
    write_hosts(path, &changed);
    assert_eq!(
        dir.resolve(&changed, ALIAS, &changed_route, None),
        Err(BindingError::Suspended)
    );

    core::save_proxy_core(proxy).unwrap();
    let mut reverted = read_hosts(path);
    let reverted_route = simple_route(&store::load_config().unwrap(), ALIAS);
    assert_eq!(reverted_route, route_before);
    let reverted_mark = dir
        .reconcile_route(&changed, ALIAS, reverted_route.clone())
        .unwrap();
    mark(&mut reverted, ALIAS, reverted_mark);
    assert_eq!(
        dir.resolve(&reverted, ALIAS, &reverted_route, Some(initial.binding)),
        Err(BindingError::Conflict)
    );
    assert_eq!(
        dir.resolve(&before, ALIAS, &reverted_route, None),
        Err(BindingError::Suspended)
    );
}
