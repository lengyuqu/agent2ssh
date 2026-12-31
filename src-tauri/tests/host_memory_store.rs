//! HM-04 storage tests. Every case is re-executed against a private synthetic
//! configuration. Worker processes use the same production identity and store.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::thread;
use std::time::{Duration, Instant};

use agent2ssh::core::{add_host_core, remove_host_core, update_host_core};
use agent2ssh::host_context::identity::{initialize, LocalBindings};
use agent2ssh::host_context::memory::LocalMemory;
use agent2ssh::host_context::*;
use agent2ssh::types::HostProfile;

const HOST: &str = "memory-lab";
const OTHER: &str = "memory-other";
const STORE: &str = "host_context/memory-v1.json";
const CASE: &str = "A2S_HM04_CASE";

fn command(test: &str, directory: &Path) -> Command {
    let mut child = Command::new(std::env::current_exe().unwrap());
    child
        .args(["--exact", test, "--nocapture"])
        .env("AGENT2SSH_CONFIG_DIR", directory)
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .env("AGENT2SSH_DAEMON_ADDR", "127.0.0.1:0");
    child
}

fn rerun_isolated(test: &str) -> bool {
    if std::env::var(CASE).as_deref() == Ok(test) {
        return false;
    }
    let directory = tempfile::tempdir().unwrap();
    let result = command(test, directory.path())
        .env(CASE, test)
        .output()
        .unwrap();
    assert!(
        result.status.success(),
        "{}\n{}",
        String::from_utf8_lossy(&result.stdout),
        String::from_utf8_lossy(&result.stderr)
    );
    true
}

fn subject() -> WriteSubject {
    WriteSubject("memory-test-agent".to_owned())
}

fn profile(name: &str) -> HostProfile {
    HostProfile {
        name: name.into(),
        host: "192.0.2.12".into(),
        user: Some("synthetic-memory".into()),
        group: "default".into(),
        ..HostProfile::default()
    }
}

fn seed(host: &str) -> ConnectionBinding {
    add_host_core(profile(host)).unwrap();
    initialize().unwrap();
    LocalBindings.resolve_binding(host).unwrap()
}

fn create(host: &str, binding: &ConnectionBinding, id: &str, body: &str) -> HostMemoryWriteRequest {
    HostMemoryWriteRequest::Create {
        host: host.into(),
        binding: binding.binding.clone(),
        scope: MemoryScope::Connection,
        request_id: id.into(),
        title: "服务笔记 Runbook".into(),
        body: body.into(),
        category: Some("运维".into()),
        tags: vec!["服务".into(), id.into()],
    }
}

fn replace(
    binding: &ConnectionBinding,
    receipt: &MemoryWriteReceipt,
    id: &str,
    body: &str,
) -> HostMemoryWriteRequest {
    HostMemoryWriteRequest::Replace {
        host: HOST.into(),
        binding: binding.binding.clone(),
        scope: MemoryScope::Connection,
        request_id: id.into(),
        entry_id: receipt.entry_id.clone(),
        expected_revision: receipt.revision.clone(),
        title: "修改后".into(),
        body: body.into(),
        category: None,
        tags: Vec::new(),
    }
}

fn lookup(host: &str, binding: &ConnectionBinding, id: &str) -> HostContextResult<WriteReceipt> {
    LocalMemory::default().lookup_receipt(
        &subject(),
        binding,
        &ReceiptLookupRequest {
            host: host.into(),
            operation: WriteOperation::MemoryWrite,
            request_id: id.into(),
        },
    )
}

fn search(host: &str, binding: &ConnectionBinding) -> MemorySearchRequest {
    MemorySearchRequest {
        host: host.into(),
        binding: binding.binding.clone(),
        scope: MemoryScope::Connection,
        query: String::new(),
        tags: Vec::new(),
        include_archived: false,
        limit: DEFAULT_PAGE_LIMIT,
        cursor: None,
    }
}

fn read(
    host: &str,
    binding: &ConnectionBinding,
    receipt: &MemoryWriteReceipt,
) -> MemoryReadRequest {
    MemoryReadRequest {
        host: host.into(),
        binding: binding.binding.clone(),
        scope: MemoryScope::Connection,
        entry_id: receipt.entry_id.clone(),
        revision: None,
    }
}

fn history(binding: &ConnectionBinding, receipt: &MemoryWriteReceipt) -> MemoryHistoryRequest {
    MemoryHistoryRequest {
        host: HOST.into(),
        binding: binding.binding.clone(),
        scope: MemoryScope::Connection,
        entry_id: receipt.entry_id.clone(),
        limit: DEFAULT_PAGE_LIMIT,
        cursor: None,
    }
}

fn code<T: std::fmt::Debug>(result: HostContextResult<T>) -> HostContextErrorCode {
    result.unwrap_err().code
}

#[test]
fn markdown_tags_sizes_and_search_cursor() {
    if rerun_isolated("markdown_tags_sizes_and_search_cursor") {
        return;
    }
    let binding = seed(HOST);
    let other = seed(OTHER);
    let config = agent2ssh::store::config_dir().unwrap();
    let hosts_before = fs::read(config.join("hosts.json")).unwrap();
    let credentials_before = fs::read(config.join("secrets.enc")).ok();
    let long = format!("{}\n# 服务日志\n第二行", "文".repeat(300));
    let first = LocalMemory::default()
        .write_memory(
            &subject(),
            &binding,
            &create(HOST, &binding, "first", &long),
        )
        .unwrap();
    let second = LocalMemory::default()
        .write_memory(
            &subject(),
            &binding,
            &create(HOST, &binding, "second", "第二条\n正文"),
        )
        .unwrap();
    LocalMemory::default()
        .write_memory(
            &subject(),
            &other,
            &create(OTHER, &other, "isolated", "独立连接"),
        )
        .unwrap();

    assert_eq!(
        LocalMemory::default()
            .read_memory(&binding, &read(HOST, &binding, &first))
            .unwrap()
            .body,
        long
    );
    assert_eq!(
        LocalMemory::default()
            .summaries(&[other.clone(), binding.clone()])
            .unwrap(),
        [
            HostMemorySummary { count: 1 },
            HostMemorySummary { count: 2 }
        ]
    );
    let by_title = MemorySearchRequest {
        query: "RUNBOOK".into(),
        ..search(HOST, &binding)
    };
    assert_eq!(
        LocalMemory::default()
            .search_memory(&binding, &by_title)
            .unwrap()
            .entries
            .len(),
        2
    );
    let query = MemorySearchRequest {
        query: "服务日志\n第二行".into(),
        tags: vec!["服务".into(), "first".into()],
        ..search(HOST, &binding)
    };
    let rows = LocalMemory::default()
        .search_memory(&binding, &query)
        .unwrap()
        .entries;
    assert_eq!(rows[0].entry_id, first.entry_id);
    assert!(rows[0].summary.contains("服务日志\n第二行"));
    assert!(rows[0].summary.chars().count() <= MAX_SUMMARY_CHARS);
    let by_id = read(OTHER, &other, &first);
    assert_eq!(
        code(LocalMemory::default().read_memory(&other, &by_id)),
        HostContextErrorCode::NotFound
    );

    let mut request = MemorySearchRequest {
        limit: 1,
        ..search(HOST, &binding)
    };
    let page = LocalMemory::default()
        .search_for_subject(&subject(), &binding, &request)
        .unwrap();
    assert_eq!(page.entries[0].entry_id, second.entry_id);
    request.cursor = page.next_cursor;
    let next = LocalMemory::default()
        .search_for_subject(&subject(), &binding, &request)
        .unwrap();
    assert_eq!(next.entries[0].entry_id, first.entry_id);
    assert_eq!(next.entries[0].summary.chars().count(), MAX_SUMMARY_CHARS);
    assert!(next.next_cursor.is_none());
    assert_eq!(
        code(LocalMemory::default().search_for_subject(
            &WriteSubject("different".into()),
            &binding,
            &request
        )),
        HostContextErrorCode::InvalidRequest
    );
    let wrong_source = MemorySearchRequest {
        host: OTHER.into(),
        binding: other.binding.clone(),
        ..request.clone()
    };
    assert_eq!(
        code(LocalMemory::default().search_for_subject(&subject(), &other, &wrong_source)),
        HostContextErrorCode::InvalidRequest
    );
    let wrong_filter = MemorySearchRequest {
        tags: vec!["first".into()],
        ..request.clone()
    };
    assert_eq!(
        code(LocalMemory::default().search_for_subject(&subject(), &binding, &wrong_filter)),
        HostContextErrorCode::InvalidRequest
    );
    request.cursor.as_mut().unwrap().replace_range(..1, "!");
    assert_eq!(
        code(LocalMemory::default().search_for_subject(&subject(), &binding, &request)),
        HostContextErrorCode::InvalidRequest
    );
    request.limit = MAX_PAGE_LIMIT + 1;
    assert_eq!(
        code(LocalMemory::default().search_for_subject(&subject(), &binding, &request)),
        HostContextErrorCode::InvalidRequest
    );

    let limit = "界".repeat(MAX_BODY_BYTES / 3) + "xy";
    assert_eq!(limit.len(), MAX_BODY_BYTES);
    LocalMemory::default()
        .write_memory(
            &subject(),
            &binding,
            &create(HOST, &binding, "at-limit", &limit),
        )
        .unwrap();
    let oversized = limit + "z";
    assert_eq!(
        code(LocalMemory::default().write_memory(
            &subject(),
            &binding,
            &create(HOST, &binding, "oversized", &oversized)
        )),
        HostContextErrorCode::LimitExceeded
    );
    assert_eq!(fs::read(config.join("hosts.json")).unwrap(), hosts_before);
    assert_eq!(
        fs::read(config.join("secrets.enc")).ok(),
        credentials_before
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(config.join(STORE))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
    }
}

#[test]
fn revisions_pin_archive_and_restore() {
    if rerun_isolated("revisions_pin_archive_and_restore") {
        return;
    }
    let binding = seed(HOST);
    let original = LocalMemory::default()
        .write_memory(
            &subject(),
            &binding,
            &create(HOST, &binding, "create", "原始正文"),
        )
        .unwrap();
    let edited = LocalMemory::default()
        .write_memory(
            &subject(),
            &binding,
            &replace(&binding, &original, "edit", "更新正文"),
        )
        .unwrap();
    let after_edit = LocalMemory::default()
        .read_memory(&binding, &read(HOST, &binding, &edited))
        .unwrap();
    assert_eq!(after_edit.body, "更新正文");
    assert!(after_edit.category.is_none() && after_edit.tags.is_empty());
    let unchanged = LocalMemory::default()
        .write_memory(
            &subject(),
            &binding,
            &replace(&binding, &edited, "same-value", "更新正文"),
        )
        .unwrap();
    assert_eq!(unchanged.outcome, WriteOutcome::Unchanged);
    assert_eq!(unchanged.revision, edited.revision);

    let change = |receipt: &MemoryWriteReceipt, id: &str, pinned| MemoryPinChange {
        entry_id: receipt.entry_id.clone(),
        expected_revision: receipt.revision.clone(),
        request_id: id.into(),
        pinned,
    };
    let pinned = LocalMemory::default()
        .set_memory_pin(&subject(), &binding, &change(&edited, "pin", true))
        .unwrap();
    assert_ne!(pinned.revision, edited.revision);
    assert_eq!(
        lookup(HOST, &binding, "pin").unwrap(),
        WriteReceipt::MemoryWrite(pinned.clone())
    );
    assert_eq!(
        LocalMemory::default()
            .set_memory_pin(&subject(), &binding, &change(&edited, "pin", true))
            .unwrap(),
        pinned
    );
    assert!(
        LocalMemory::default()
            .read_memory(&binding, &read(HOST, &binding, &pinned))
            .unwrap()
            .pinned
    );
    let archive = |receipt: &MemoryWriteReceipt, id: &str| HostMemoryWriteRequest::Archive {
        host: HOST.into(),
        binding: binding.binding.clone(),
        scope: MemoryScope::Connection,
        request_id: id.into(),
        entry_id: receipt.entry_id.clone(),
        expected_revision: receipt.revision.clone(),
    };
    let restore = |receipt: &MemoryWriteReceipt, id: &str| HostMemoryWriteRequest::Restore {
        host: HOST.into(),
        binding: binding.binding.clone(),
        scope: MemoryScope::Connection,
        request_id: id.into(),
        entry_id: receipt.entry_id.clone(),
        expected_revision: receipt.revision.clone(),
        restore_revision: original.revision.clone(),
    };
    for denied in [
        replace(&binding, &pinned, "rewrite", "禁止覆盖"),
        archive(&pinned, "archive"),
        restore(&pinned, "restore"),
    ] {
        assert_eq!(
            code(LocalMemory::default().write_memory(&subject(), &binding, &denied)),
            HostContextErrorCode::PinnedEntry
        );
    }
    let unpinned = LocalMemory::default()
        .set_memory_pin(&subject(), &binding, &change(&pinned, "unpin", false))
        .unwrap();
    let archived = LocalMemory::default()
        .write_memory(&subject(), &binding, &archive(&unpinned, "archive"))
        .unwrap();
    assert_eq!(
        LocalMemory::default()
            .memory_summary(&binding)
            .unwrap()
            .count,
        0
    );
    assert!(LocalMemory::default()
        .search_memory(&binding, &search(HOST, &binding))
        .unwrap()
        .entries
        .is_empty());
    let all = MemorySearchRequest {
        include_archived: true,
        ..search(HOST, &binding)
    };
    assert!(
        LocalMemory::default()
            .search_memory(&binding, &all)
            .unwrap()
            .entries[0]
            .archived
    );

    let restored = LocalMemory::default()
        .write_memory(&subject(), &binding, &restore(&archived, "restore"))
        .unwrap();
    let now = LocalMemory::default()
        .read_memory(&binding, &read(HOST, &binding, &restored))
        .unwrap();
    assert_eq!(now.body, "原始正文");
    assert_eq!(now.category.as_deref(), Some("运维"));
    assert_eq!(now.tags, ["服务", "create"]);
    assert!(!now.archived && !now.pinned);
    assert_ne!(now.revision, original.revision);
    let old = MemoryReadRequest {
        revision: Some(edited.revision.clone()),
        ..read(HOST, &binding, &edited)
    };
    assert_eq!(
        LocalMemory::default().read_memory(&binding, &old).unwrap(),
        after_edit
    );

    let mut request = MemoryHistoryRequest {
        limit: 2,
        ..history(&binding, &original)
    };
    let history_page = |request: &MemoryHistoryRequest| {
        LocalMemory::default()
            .history_for_subject(&subject(), &binding, request)
            .unwrap()
    };
    let first = history_page(&request);
    assert_eq!(first.revisions[0].revision, restored.revision);
    assert_eq!(first.revisions[1].revision, archived.revision);
    request.cursor = first.next_cursor;
    assert_eq!(
        code(LocalMemory::default().history_for_subject(
            &WriteSubject("another".into()),
            &binding,
            &request
        )),
        HostContextErrorCode::InvalidRequest
    );
    let second = history_page(&request);
    assert_eq!(second.revisions[0].revision, unpinned.revision);
    assert_eq!(second.revisions[1].revision, pinned.revision);
    request.cursor = second.next_cursor;
    let third = history_page(&request);
    assert_eq!(third.revisions[0].revision, edited.revision);
    assert_eq!(third.revisions[1].revision, original.revision);
    assert!(third.next_cursor.is_none());
}

#[test]
fn receipts_survive_restart_and_renames_but_follow_exact_binding() {
    if rerun_isolated("receipts_survive_restart_and_renames_but_follow_exact_binding") {
        return;
    }
    let config = agent2ssh::store::config_dir().unwrap();
    let old = seed(HOST);
    let other = seed(OTHER);
    let first_request = create(HOST, &old, "lost", "只写一次");
    let first = LocalMemory::default()
        .write_memory(&subject(), &old, &first_request)
        .unwrap();
    let newer = LocalMemory::default()
        .write_memory(
            &subject(),
            &old,
            &replace(&old, &first, "advance", "修改后"),
        )
        .unwrap();
    assert_eq!(
        spawn_lookup(&config, HOST, "lost", false).finish().unwrap(),
        WriteReceipt::MemoryWrite(first.clone())
    );
    assert_eq!(
        LocalMemory::default()
            .write_memory(&subject(), &old, &first_request)
            .unwrap(),
        first
    );
    assert_eq!(
        LocalMemory::default()
            .read_memory(&old, &read(HOST, &old, &first))
            .unwrap()
            .revision,
        newer.revision
    );

    let conflict = create(HOST, &old, "lost", "不同内容");
    assert_eq!(
        code(LocalMemory::default().write_memory(&subject(), &old, &conflict)),
        HostContextErrorCode::RequestIdConflict
    );
    assert_eq!(
        code(lookup(OTHER, &other, "lost")),
        HostContextErrorCode::ResultUnknown
    );
    let other_conflict = create(OTHER, &other, "lost", "另一个连接");
    assert_eq!(
        code(LocalMemory::default().write_memory(&subject(), &other, &other_conflict)),
        HostContextErrorCode::RequestIdConflict
    );
    assert_eq!(
        LocalMemory::default().memory_summary(&other).unwrap().count,
        0
    );
    let wrong_subject = WriteSubject("different-agent".into());
    let lookup_request = ReceiptLookupRequest {
        host: HOST.into(),
        operation: WriteOperation::MemoryWrite,
        request_id: "lost".into(),
    };
    assert_eq!(
        code(LocalMemory::default().lookup_receipt(&wrong_subject, &old, &lookup_request)),
        HostContextErrorCode::ResultUnknown
    );
    assert_eq!(
        LocalMemory::default()
            .write_memory(&wrong_subject, &other, &other_conflict)
            .unwrap()
            .outcome,
        WriteOutcome::Applied
    );

    const RENAMED: &str = "memory-renamed";
    update_host_core(HOST, profile(RENAMED)).unwrap();
    assert_eq!(LocalBindings.resolve_binding(RENAMED).unwrap(), old);
    assert_eq!(
        lookup(RENAMED, &old, "lost").unwrap(),
        WriteReceipt::MemoryWrite(first.clone())
    );
    let renamed_request = create(RENAMED, &old, "lost", "只写一次");
    assert_eq!(
        LocalMemory::default()
            .write_memory(&subject(), &old, &renamed_request)
            .unwrap(),
        first
    );
    assert_eq!(
        code(LocalMemory::default().write_memory(&subject(), &old, &first_request)),
        HostContextErrorCode::BindingConflict
    );
    remove_host_core(RENAMED).unwrap();
    let new = seed(HOST);
    assert_ne!(new, old);
    assert_eq!(
        code(LocalMemory::default().write_memory(&subject(), &old, &first_request)),
        HostContextErrorCode::BindingConflict
    );
    assert_eq!(
        code(lookup(HOST, &new, "lost")),
        HostContextErrorCode::ResultUnknown
    );
    assert_eq!(
        code(LocalMemory::default().write_memory(
            &subject(),
            &new,
            &create(HOST, &new, "lost", "另一个绑定")
        )),
        HostContextErrorCode::RequestIdConflict
    );
    assert_eq!(
        code(LocalMemory::default().read_memory(&new, &read(HOST, &new, &first))),
        HostContextErrorCode::NotFound
    );
    assert_eq!(
        LocalMemory::default().memory_summary(&new).unwrap().count,
        0
    );
    assert_eq!(
        code(LocalMemory::default().summaries(&[new, old])),
        HostContextErrorCode::BindingConflict
    );

    let second_service = tempfile::tempdir().unwrap();
    assert_eq!(
        code(spawn_lookup(second_service.path(), HOST, "lost", true).finish()),
        HostContextErrorCode::ResultUnknown
    );
    let isolated = spawn_worker(
        second_service.path(),
        WorkerAction::Create {
            host: HOST.into(),
            id: "lost".into(),
            body: "独立服务".into(),
        },
        None,
        None,
    )
    .finish()
    .unwrap();
    assert_ne!(isolated, WriteReceipt::MemoryWrite(first));
    assert_eq!(
        spawn_lookup(second_service.path(), HOST, "lost", false)
            .finish()
            .unwrap(),
        isolated
    );
}

#[test]
fn independent_processes_preserve_distinct_edits_and_reject_same_revision() {
    if rerun_isolated("independent_processes_preserve_distinct_edits_and_reject_same_revision") {
        return;
    }
    let config = agent2ssh::store::config_dir().unwrap();
    let binding = seed(HOST);
    let a = LocalMemory::default()
        .write_memory(
            &subject(),
            &binding,
            &create(HOST, &binding, "first", "alpha"),
        )
        .unwrap();
    let b = LocalMemory::default()
        .write_memory(
            &subject(),
            &binding,
            &create(HOST, &binding, "second", "beta"),
        )
        .unwrap();
    let first_gate = config.join("first.gate");
    let a_edit = spawn_worker(
        &config,
        WorkerAction::Write(replace(&binding, &a, "a-edit", "A")),
        Some(&first_gate),
        None,
    );
    let b_edit = spawn_worker(
        &config,
        WorkerAction::Write(replace(&binding, &b, "b-edit", "B")),
        Some(&first_gate),
        None,
    );
    a_edit.wait_ready();
    b_edit.wait_ready();
    fs::write(first_gate, []).unwrap();
    let WriteReceipt::MemoryWrite(a_new) = a_edit.finish().unwrap() else {
        panic!("memory receipt")
    };
    let WriteReceipt::MemoryWrite(b_new) = b_edit.finish().unwrap() else {
        panic!("memory receipt")
    };
    assert_eq!(
        LocalMemory::default()
            .read_memory(&binding, &read(HOST, &binding, &a))
            .unwrap()
            .revision,
        a_new.revision
    );
    assert_eq!(
        LocalMemory::default()
            .read_memory(&binding, &read(HOST, &binding, &b))
            .unwrap()
            .revision,
        b_new.revision
    );

    let second_gate = config.join("second.gate");
    let left = spawn_worker(
        &config,
        WorkerAction::Write(replace(&binding, &a_new, "left", "左")),
        Some(&second_gate),
        None,
    );
    let right = spawn_worker(
        &config,
        WorkerAction::Write(replace(&binding, &a_new, "right", "右")),
        Some(&second_gate),
        None,
    );
    left.wait_ready();
    right.wait_ready();
    fs::write(second_gate, []).unwrap();
    let (winner, conflict) = match (left.finish(), right.finish()) {
        (Ok(winner), Err(conflict)) | (Err(conflict), Ok(winner)) => (winner, conflict),
        outcome => panic!("one winner and one conflict expected, got {outcome:?}"),
    };
    let WriteReceipt::MemoryWrite(winner) = winner else {
        panic!("memory receipt")
    };
    assert_eq!(conflict.code, HostContextErrorCode::RevisionConflict);
    assert_eq!(
        conflict.current_revision.as_deref(),
        Some(winner.revision.as_str())
    );
    assert_eq!(
        LocalMemory::default()
            .memory_history(&binding, &history(&binding, &a))
            .unwrap()
            .revisions
            .len(),
        3
    );
}

#[test]
fn corrupt_file_never_becomes_empty_or_gets_overwritten() {
    if rerun_isolated("corrupt_file_never_becomes_empty_or_gets_overwritten") {
        return;
    }
    let config = agent2ssh::store::config_dir().unwrap();
    let binding = seed(HOST);
    let request = create(HOST, &binding, "known", "需完整保留");
    let prior = LocalMemory::default()
        .write_memory(&subject(), &binding, &request)
        .unwrap();
    let path = config.join(STORE);
    let original = fs::read(&path).unwrap();
    // A killed writer can leave a partial temporary file beside the snapshot.
    fs::write(path.with_file_name(".memory-v1.json.tmp-abandoned"), b"{").unwrap();
    assert_eq!(
        LocalMemory::default()
            .memory_summary(&binding)
            .unwrap()
            .count,
        1
    );
    assert_eq!(
        lookup(HOST, &binding, "known").unwrap(),
        WriteReceipt::MemoryWrite(prior)
    );
    // A damaged authoritative file fails explicitly; even a known ID cannot
    // be replayed from it or silently cause the full file to be overwritten.
    let broken = b"{\"receipts\":";
    fs::write(&path, broken).unwrap();
    assert_eq!(
        code(LocalMemory::default().memory_summary(&binding)),
        HostContextErrorCode::DataUnavailable
    );
    assert_eq!(
        code(LocalMemory::default().write_memory(&subject(), &binding, &request)),
        HostContextErrorCode::DataUnavailable
    );
    assert_eq!(
        code(lookup(HOST, &binding, "known")),
        HostContextErrorCode::ResultUnknown
    );
    assert_eq!(fs::read(&path).unwrap(), broken);
    fs::write(&path, original).unwrap();
    assert_eq!(
        LocalMemory::default()
            .memory_summary(&binding)
            .unwrap()
            .count,
        1
    );
}

#[derive(serde::Serialize, serde::Deserialize)]
enum WorkerAction {
    Write(HostMemoryWriteRequest),
    Lookup {
        host: String,
        id: String,
        seed_host: bool,
    },
    Create {
        host: String,
        id: String,
        body: String,
    },
}

fn spawn_lookup(config: &Path, host: &str, id: &str, seed_host: bool) -> Worker {
    spawn_worker(
        config,
        WorkerAction::Lookup {
            host: host.into(),
            id: id.into(),
            seed_host,
        },
        None,
        None,
    )
}

fn spawn_worker(
    config: &Path,
    action: WorkerAction,
    gate: Option<&Path>,
    #[allow(unused_variables)] hook: Option<(&Path, &str)>,
) -> Worker {
    let exchange = tempfile::tempdir().unwrap();
    fs::write(
        exchange.path().join("request"),
        serde_json::to_vec(&action).unwrap(),
    )
    .unwrap();
    let mut command = command("memory_worker", config);
    command
        .arg("--ignored")
        .env("A2S_HM04_EXCHANGE", exchange.path());
    if let Some(gate) = gate {
        command.env("A2S_HM04_GATE", gate);
    }
    #[cfg(target_os = "macos")]
    if let Some((library, stage)) = hook {
        command
            .env("DYLD_INSERT_LIBRARIES", library)
            .env("A2S_HM04_CRASH_STAGE", stage);
    }
    Worker {
        child: command.spawn().unwrap(),
        exchange,
    }
}

struct Worker {
    child: Child,
    exchange: tempfile::TempDir,
}

impl Worker {
    fn wait_ready(&self) {
        wait_for_file(&self.exchange.path().join("ready"));
    }

    fn finish(mut self) -> HostContextResult<WriteReceipt> {
        assert!(self.child.wait().unwrap().success());
        serde_json::from_slice(&fs::read(self.exchange.path().join("answer")).unwrap()).unwrap()
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn wait_for_file(path: &Path) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !path.exists() {
        assert!(
            Instant::now() < deadline,
            "timed out waiting for {}",
            path.display()
        );
        thread::sleep(Duration::from_millis(5));
    }
}

#[test]
#[ignore = "spawned by isolated parent cases"]
fn memory_worker() {
    let exchange = PathBuf::from(std::env::var_os("A2S_HM04_EXCHANGE").unwrap());
    let action: WorkerAction =
        serde_json::from_slice(&fs::read(exchange.join("request")).unwrap()).unwrap();
    let result = match action {
        WorkerAction::Write(request) => {
            let binding = LocalBindings.resolve_binding(request.host()).unwrap();
            fs::write(exchange.join("ready"), []).unwrap();
            if let Some(gate) = std::env::var_os("A2S_HM04_GATE") {
                wait_for_file(Path::new(&gate));
            }
            LocalMemory::default()
                .write_memory(&subject(), &binding, &request)
                .map(WriteReceipt::MemoryWrite)
        }
        WorkerAction::Lookup {
            host,
            id,
            seed_host,
        } => {
            let binding = if seed_host {
                seed(&host)
            } else {
                LocalBindings.resolve_binding(&host).unwrap()
            };
            lookup(&host, &binding, &id)
        }
        WorkerAction::Create { host, id, body } => {
            let binding = LocalBindings.resolve_binding(&host).unwrap();
            LocalMemory::default()
                .write_memory(&subject(), &binding, &create(&host, &binding, &id, &body))
                .map(WriteReceipt::MemoryWrite)
        }
    };
    fs::write(
        exchange.join("answer"),
        serde_json::to_vec(&result).unwrap(),
    )
    .unwrap();
}

#[cfg(target_os = "macos")]
#[test]
fn killing_writer_at_publication_keeps_revision_and_receipt_together() {
    if rerun_isolated("killing_writer_at_publication_keeps_revision_and_receipt_together") {
        return;
    }
    let config = agent2ssh::store::config_dir().unwrap();
    let hook = config.join("memory-crash.dylib");
    assert!(Command::new("clang")
        .args(["-dynamiclib", "-o"])
        .arg(&hook)
        .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/host_memory_crash_hook.c"))
        .status()
        .unwrap()
        .success());
    let binding = seed(HOST);
    let original = LocalMemory::default()
        .write_memory(
            &subject(),
            &binding,
            &create(HOST, &binding, "old", "旧正文"),
        )
        .unwrap();
    let change = replace(&binding, &original, "killed", "新正文");

    for stage in ["before", "after"] {
        let mut worker = spawn_worker(
            &config,
            WorkerAction::Write(change.clone()),
            None,
            Some((&hook, stage)),
        );
        wait_for_file(&worker.exchange.path().join("staged"));
        worker.child.kill().unwrap();
        assert!(!worker.child.wait().unwrap().success());
        assert!(!worker.exchange.path().join("answer").exists());
        let receipt = spawn_lookup(&config, HOST, "killed", false).finish();
        let visible = LocalMemory::default()
            .read_memory(&binding, &read(HOST, &binding, &original))
            .unwrap();
        if stage == "before" {
            assert_eq!(code(receipt), HostContextErrorCode::ResultUnknown);
            assert_eq!(visible.revision, original.revision);
            assert_eq!(visible.body, "旧正文");
        } else {
            let WriteReceipt::MemoryWrite(receipt) = receipt.unwrap() else {
                panic!("memory receipt")
            };
            assert_eq!(visible.revision, receipt.revision);
            assert_eq!(visible.body, "新正文");
            assert_eq!(
                LocalMemory::default()
                    .write_memory(&subject(), &binding, &change)
                    .unwrap(),
                receipt
            );
        }
    }
    assert_eq!(
        LocalMemory::default()
            .memory_history(&binding, &history(&binding, &original))
            .unwrap()
            .revisions
            .len(),
        2
    );
}
