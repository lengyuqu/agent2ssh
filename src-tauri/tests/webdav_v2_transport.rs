use std::time::Duration;

use agent2ssh::webdav_v2::contract::{
    BackupId, CommitId, ConditionalWrites, ConfigSpaceId, ContractError, DatasetId, ExpectedTarget,
    OperationId, PackageKind, RemoteHead, RemoteProgress, ServiceInstanceId, BACKUP_DIRECTORY,
    ENVELOPE_MAGIC, HEAD_FILENAME, MAX_PACKAGE_BYTES,
};
use agent2ssh::webdav_v2::remote::{
    PackageIdentity, PreparedPublication, PublicationIntent, PublicationRecord, Remote,
};
use serde::{Deserialize, Serialize};

mod fixture {
    use std::collections::{HashMap, HashSet};
    use std::io;
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{TcpListener, TcpStream};
    use tokio::sync::Barrier;
    use tokio::task::JoinHandle;

    use super::{BackupId, ExpectedTarget, ServiceInstanceId, BACKUP_DIRECTORY, HEAD_FILENAME};

    const HEAD: &str = "/dav/dataset-v2/test/head.a2ssh-v2";
    const COLLECTION: &str = "/dav/dataset-v2/test/";

    #[derive(Clone, Copy, Default)]
    pub enum Tags {
        #[default]
        Strong,
        None,
        Weak,
        Duplicate,
    }

    #[derive(Clone, Copy, Default)]
    pub enum PutFault {
        #[default]
        None,
        ShortWrite,
        DropBeforeStore,
        DropAfterStore,
        TimeoutAfterStore,
        Redirect,
        RemoveBeforeConditionalPut,
    }

    #[derive(Default)]
    pub struct Behavior {
        pub tags: Tags,
        pub ignore_create_condition: bool,
        pub ignore_replace_condition: bool,
        pub reject_conditions: bool,
        pub deny_read: bool,
        pub deny_probe: bool,
        pub deny_head_put: bool,
        pub head_fault: PutFault,
        pub backup_fault: PutFault,
        pub race_head_puts: bool,
        pub require_basic_auth: bool,
        pub stream_get: bool,
    }

    #[derive(Debug)]
    pub struct Call {
        pub method: String,
        pub path: String,
        pub if_match: Option<String>,
        pub if_none_match: Option<String>,
    }

    struct Object {
        bytes: Vec<u8>,
        tag: String,
    }

    #[derive(Default)]
    struct State {
        calls: Vec<Call>,
        objects: HashMap<String, Object>,
        collections: HashSet<String>,
        revision: usize,
        behavior: Behavior,
    }

    impl State {
        fn write(&mut self, path: String, bytes: Vec<u8>) {
            self.revision += 1;
            self.objects.insert(
                path,
                Object {
                    bytes,
                    tag: format!("\"rev-{}\"", self.revision),
                },
            );
        }
    }

    pub struct Dav {
        base_url: String,
        state: Arc<Mutex<State>>,
        listener_task: JoinHandle<()>,
    }

    impl Dav {
        pub async fn start(behavior: Behavior) -> Self {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let base_url = format!("http://{}/dav/", listener.local_addr().unwrap());
            let state = Arc::new(Mutex::new(State {
                behavior,
                collections: HashSet::from(["/dav/".to_string()]),
                ..State::default()
            }));
            let server_state = state.clone();
            let race = Arc::new(Barrier::new(2));
            let listener_task = tokio::spawn(async move {
                while let Ok((socket, _)) = listener.accept().await {
                    tokio::spawn(serve(socket, server_state.clone(), race.clone()));
                }
            });
            Self {
                base_url,
                state,
                listener_task,
            }
        }

        pub fn target(&self) -> ExpectedTarget {
            ExpectedTarget {
                service_id: "synthetic-stub".to_owned(),
                service_instance_id: ServiceInstanceId::new(),
                url: self.base_url.clone(),
                username: String::new(),
                remote_path: format!("dataset-v2/test/{HEAD_FILENAME}"),
                enabled: true,
            }
        }

        pub fn backup_path(backup: BackupId) -> String {
            format!(
                "{COLLECTION}{BACKUP_DIRECTORY}/{}.a2ssh-v2",
                backup.as_uuid()
            )
        }

        pub fn seed_head(&self, bytes: Vec<u8>) {
            let mut state = self.state.lock().unwrap();
            state
                .collections
                .extend(["/dav/dataset-v2/".to_string(), COLLECTION.to_string()]);
            state.write(HEAD.to_owned(), bytes);
        }

        pub fn remove_head(&self) {
            self.state.lock().unwrap().objects.remove(HEAD);
        }

        pub fn head_bytes(&self) -> Option<Vec<u8>> {
            self.state
                .lock()
                .unwrap()
                .objects
                .get(HEAD)
                .map(|object| object.bytes.clone())
        }

        pub fn enable_race(&self) {
            self.state.lock().unwrap().behavior.race_head_puts = true;
        }

        pub fn drain_calls(&self) -> Vec<Call> {
            std::mem::take(&mut self.state.lock().unwrap().calls)
        }

        pub fn head_puts(&self) -> usize {
            self.state
                .lock()
                .unwrap()
                .calls
                .iter()
                .filter(|call| call.method == "PUT" && call.path == HEAD)
                .count()
        }
    }

    impl Drop for Dav {
        fn drop(&mut self) {
            self.listener_task.abort();
        }
    }

    struct Request {
        method: String,
        path: String,
        headers: HashMap<String, String>,
        bytes: Vec<u8>,
    }

    async fn read_request(socket: &mut TcpStream) -> io::Result<Request> {
        let mut reader = BufReader::new(socket);
        let mut line = String::new();
        reader.read_line(&mut line).await?;
        let mut fields = line.split_whitespace();
        let method = fields.next().unwrap_or_default().to_owned();
        let path = fields.next().unwrap_or_default().to_owned();
        let mut headers = HashMap::new();
        loop {
            line.clear();
            if reader.read_line(&mut line).await? == 0 || line == "\r\n" {
                break;
            }
            if let Some((name, value)) = line.split_once(':') {
                headers.insert(name.to_ascii_lowercase(), value.trim().to_owned());
            }
        }
        let size = headers
            .get("content-length")
            .and_then(|n| n.parse().ok())
            .unwrap_or(0);
        let mut bytes = vec![0; size];
        reader.read_exact(&mut bytes).await?;
        Ok(Request {
            method,
            path,
            headers,
            bytes,
        })
    }

    #[derive(Default)]
    struct Response {
        status: u16,
        headers: String,
        bytes: Vec<u8>,
        delay: Duration,
        omit_length: bool,
    }

    impl Response {
        fn status(status: u16) -> Self {
            Self {
                status,
                ..Self::default()
            }
        }
    }

    async fn serve(mut socket: TcpStream, state: Arc<Mutex<State>>, race: Arc<Barrier>) {
        let Ok(request) = read_request(&mut socket).await else {
            return;
        };
        let wait = {
            let mut state = state.lock().unwrap();
            state.calls.push(Call {
                method: request.method.clone(),
                path: request.path.clone(),
                if_match: request.headers.get("if-match").cloned(),
                if_none_match: request.headers.get("if-none-match").cloned(),
            });
            state.behavior.race_head_puts && request.path == HEAD && request.method == "PUT"
        };
        if wait {
            race.wait().await;
        }
        let response = respond(&mut state.lock().unwrap(), request);
        if response.status == 0 {
            return;
        }
        if !response.delay.is_zero() {
            tokio::time::sleep(response.delay).await;
        }
        let content_length = if response.omit_length {
            String::new()
        } else {
            format!("Content-Length: {}\r\n", response.bytes.len())
        };
        let head = format!(
            "HTTP/1.1 {} fixture\r\nConnection: close\r\n{content_length}{}\r\n",
            response.status, response.headers,
        );
        let _ = socket.write_all(head.as_bytes()).await;
        let _ = socket.write_all(&response.bytes).await;
    }

    fn respond(state: &mut State, request: Request) -> Response {
        let Request {
            method,
            path,
            headers,
            mut bytes,
        } = request;
        if state.behavior.require_basic_auth
            && headers.get("authorization").map(String::as_str)
                != Some("Basic Zml4dHVyZTpzeW50aGV0aWM=")
        {
            return Response::status(401);
        }
        match method.as_str() {
            "MKCOL" => {
                if state.collections.insert(path) {
                    Response::status(201)
                } else {
                    Response::status(405)
                }
            }
            "GET" => {
                if state.behavior.deny_read {
                    return Response::status(403);
                }
                let Some(object) = state.objects.get(&path) else {
                    return Response::status(404);
                };
                let headers = match state.behavior.tags {
                    Tags::Strong => format!("ETag: {}\r\n", object.tag),
                    Tags::None => String::new(),
                    Tags::Weak => format!("ETag: W/{}\r\n", object.tag),
                    Tags::Duplicate => format!("ETag: {}\r\nETag: \"other\"\r\n", object.tag),
                };
                Response {
                    status: 200,
                    headers,
                    bytes: object.bytes.clone(),
                    omit_length: state.behavior.stream_get,
                    ..Response::default()
                }
            }
            "PUT" => {
                let parent = path.rsplit_once('/').unwrap().0;
                if !state.collections.contains(&format!("{parent}/")) {
                    return Response::status(409);
                }
                if path == HEAD && state.behavior.deny_head_put
                    || path.contains(".a2ssh-v2-probe-") && state.behavior.deny_probe
                {
                    return Response::status(403);
                }
                if state.behavior.reject_conditions
                    && (headers.contains_key("if-none-match") || headers.contains_key("if-match"))
                {
                    return Response::status(501);
                }
                if path == HEAD
                    && matches!(
                        state.behavior.head_fault,
                        PutFault::RemoveBeforeConditionalPut
                    )
                {
                    state.objects.remove(&path);
                }
                let old = state.objects.get(&path);
                if !state.behavior.ignore_create_condition
                    && headers.contains_key("if-none-match")
                    && old.is_some()
                    || !state.behavior.ignore_replace_condition
                        && headers
                            .get("if-match")
                            .is_some_and(|tag| old.is_none_or(|object| tag != &object.tag))
                {
                    return Response::status(412);
                }
                let status = if old.is_some() { 204 } else { 201 };
                let fault = if path == HEAD {
                    state.behavior.head_fault
                } else if path.contains("/backups/") {
                    state.behavior.backup_fault
                } else {
                    PutFault::None
                };
                match fault {
                    PutFault::DropBeforeStore => return Response::default(),
                    PutFault::ShortWrite => bytes.truncate(bytes.len() / 2),
                    PutFault::Redirect => {
                        return Response {
                            status: 307,
                            headers: "Location: /dav/redirected\r\n".to_owned(),
                            ..Response::default()
                        };
                    }
                    _ => {}
                }
                state.write(path, bytes);
                match fault {
                    PutFault::DropAfterStore => Response::default(),
                    PutFault::TimeoutAfterStore => Response {
                        status,
                        delay: Duration::from_secs(2),
                        ..Response::default()
                    },
                    _ => Response::status(status),
                }
            }
            "DELETE" if path.contains(".a2ssh-v2-probe-") => {
                state.objects.remove(&path);
                Response::status(204)
            }
            _ => Response::status(405),
        }
    }
}

use fixture::{Behavior, Dav, PutFault, Tags};

#[derive(Serialize, Deserialize)]
struct FixturePackage {
    kind: PackageKind,
    identity: PackageIdentity,
    representation: u32,
}

fn identity(dataset_id: DatasetId) -> PackageIdentity {
    PackageIdentity {
        dataset_id,
        commit_id: CommitId::new(),
        operation_id: OperationId::new(),
    }
}

fn encode(kind: PackageKind, identity: PackageIdentity, representation: u32) -> Vec<u8> {
    let mut bytes = ENVELOPE_MAGIC.to_vec();
    bytes.extend(
        serde_json::to_vec(&FixturePackage {
            kind,
            identity,
            representation,
        })
        .unwrap(),
    );
    bytes
}

fn verify(
    bytes: &[u8],
    kind: PackageKind,
    expected_dataset: Option<DatasetId>,
) -> Result<PackageIdentity, ContractError> {
    let bytes = bytes
        .strip_prefix(ENVELOPE_MAGIC)
        .ok_or(ContractError::InvalidPackage)?;
    let package: FixturePackage =
        serde_json::from_slice(bytes).map_err(|_| ContractError::AuthenticationFailed)?;
    if kind != package.kind {
        return Err(ContractError::InvalidPackage);
    }
    if expected_dataset.is_some_and(|expected| expected != package.identity.dataset_id) {
        return Err(ContractError::TargetChanged);
    }
    Ok(package.identity)
}

fn bind(server: &Dav) -> Remote {
    let target = server.target();
    Remote::bind(
        &target,
        &target,
        ConfigSpaceId::new(),
        None,
        Duration::from_secs(2),
    )
    .unwrap()
}

fn prepare_head(
    remote: &Remote,
    prior: RemoteHead,
    candidate: PackageIdentity,
) -> PreparedPublication {
    remote
        .prepare_publication(
            candidate.operation_id,
            PublicationIntent::Head(prior),
            encode(PackageKind::SyncHead {}, candidate, 1),
            &verify,
        )
        .unwrap()
}

fn verified_head(identity: PackageIdentity) -> RemoteProgress {
    RemoteProgress::VerifiedHead {
        commit_id: identity.commit_id,
    }
}

fn unknown(identity: PackageIdentity, backup: Option<BackupId>) -> RemoteProgress {
    RemoteProgress::OutcomeUnknown {
        candidate_commit_id: identity.commit_id,
        candidate_backup_id: backup,
    }
}

#[tokio::test]
async fn bind_checks_every_saved_target_field_before_network_use() {
    let server = Dav::start(Behavior::default()).await;
    let saved = server.target();
    let mut changes = Vec::new();
    let mut expected = saved.clone();
    expected.service_id.push_str("-other");
    changes.push(expected);
    let mut expected = saved.clone();
    expected.service_instance_id = ServiceInstanceId::new();
    changes.push(expected);
    let mut expected = saved.clone();
    expected.url.push_str("other/");
    changes.push(expected);
    let mut expected = saved.clone();
    expected.username = "other".to_owned();
    changes.push(expected);
    let mut expected = saved.clone();
    expected.remote_path = format!("dataset-v2/other/{HEAD_FILENAME}");
    changes.push(expected);
    let mut expected = saved.clone();
    expected.enabled = false;
    changes.push(expected);
    for changed in changes {
        assert_eq!(
            Remote::bind(
                &changed,
                &saved,
                ConfigSpaceId::new(),
                None,
                Duration::from_secs(1)
            )
            .err(),
            Some(ContractError::TargetChanged),
        );
    }
    assert!(server.drain_calls().is_empty());
}

#[tokio::test]
async fn creates_only_a_confirmed_empty_head_and_verifies_readback() {
    let server = Dav::start(Behavior::default()).await;
    let remote = bind(&server);
    assert_eq!(remote.probe().await.unwrap(), ConditionalWrites::Unverified);
    assert!(remote.read_head(None, &verify).await.unwrap().is_none());
    assert_eq!(server.head_puts(), 0);
    server.drain_calls();

    let candidate = identity(DatasetId::new());
    let prepared = prepare_head(&remote, RemoteHead::NewTarget, candidate);
    assert_eq!(
        remote.publish(prepared, &verify).await.unwrap(),
        verified_head(candidate)
    );
    assert_eq!(
        remote
            .read_head(Some(candidate.dataset_id), &verify)
            .await
            .unwrap()
            .unwrap()
            .identity,
        candidate
    );
    let calls = server.drain_calls();
    let head_writes: Vec<_> = calls
        .iter()
        .filter(|call| call.method == "PUT" && call.path.ends_with(HEAD_FILENAME))
        .collect();
    assert_eq!(head_writes.len(), 1);
    assert_eq!(head_writes[0].if_none_match.as_deref(), Some("*"));
    assert_eq!(head_writes[0].if_match, None);
    assert_eq!(
        calls
            .iter()
            .filter(|call| call.method == "DELETE" && call.path.contains(".a2ssh-v2-probe-"))
            .count(),
        1
    );
    assert_eq!(
        remote
            .publish(
                prepare_head(&remote, RemoteHead::NewTarget, identity(DatasetId::new())),
                &verify
            )
            .await,
        Err(ContractError::RemoteChanged),
    );
    assert_eq!(server.head_puts(), 0);
}

#[tokio::test]
async fn same_etag_competing_puts_only_publish_one_candidate() {
    let server = Dav::start(Behavior::default()).await;
    let original = identity(DatasetId::new());
    server.seed_head(encode(PackageKind::SyncHead {}, original, 1));
    let first = bind(&server);
    let second = bind(&server);
    let prior = first
        .read_head(Some(original.dataset_id), &verify)
        .await
        .unwrap()
        .unwrap()
        .head();
    let a = identity(original.dataset_id);
    let b = identity(original.dataset_id);
    let a_prepared = prepare_head(&first, prior.clone(), a);
    let b_prepared = prepare_head(&second, prior, b);
    server.enable_race();

    let (a_result, b_result) = tokio::join!(
        first.publish(a_prepared, &verify),
        second.publish(b_prepared, &verify)
    );
    let winner = match (a_result, b_result) {
        (Ok(result), Err(ContractError::RemoteChanged)) if result == verified_head(a) => a,
        (Err(ContractError::RemoteChanged), Ok(result)) if result == verified_head(b) => b,
        results => panic!("expected one confirmed write and one stale plan, got {results:?}"),
    };
    assert_eq!(
        server.head_bytes(),
        Some(encode(PackageKind::SyncHead {}, winner, 1))
    );
    let calls = server.drain_calls();
    let writes: Vec<_> = calls
        .iter()
        .filter(|call| call.method == "PUT" && call.path.ends_with(HEAD_FILENAME))
        .collect();
    assert_eq!(writes.len(), 2);
    assert_eq!(writes[0].if_match.as_deref(), Some("\"rev-1\""));
    assert_eq!(writes[0].if_match, writes[1].if_match);
    assert_eq!(writes[0].if_none_match, None);
    assert_eq!(writes[1].if_none_match, None);
}

#[tokio::test]
async fn weak_missing_and_duplicate_etags_allow_reads_and_backups() {
    for tags in [Tags::Weak, Tags::None, Tags::Duplicate] {
        let server = Dav::start(Behavior {
            tags,
            ..Behavior::default()
        })
        .await;
        let original = identity(DatasetId::new());
        let head_bytes = encode(PackageKind::SyncHead {}, original, 1);
        server.seed_head(head_bytes.clone());
        let remote = bind(&server);
        let observed = remote
            .read_head(Some(original.dataset_id), &verify)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(observed.identity, original);
        assert_eq!(observed.strong_etag, None);
        assert_eq!(
            remote.probe().await.unwrap(),
            ConditionalWrites::Unsupported
        );
        let candidate = identity(original.dataset_id);
        assert_eq!(
            remote
                .prepare_publication(
                    candidate.operation_id,
                    PublicationIntent::Head(observed.head()),
                    encode(PackageKind::SyncHead {}, candidate, 1),
                    &verify,
                )
                .err(),
            Some(ContractError::ConditionalWriteUnsupported),
        );

        let backup_id = BackupId::new();
        let kind = PackageKind::Backup { backup_id };
        let backup_bytes = encode(kind, original, 1);
        let operation_id = OperationId::new();
        let backup = remote
            .prepare_publication(
                operation_id,
                PublicationIntent::Backup(backup_id),
                backup_bytes.clone(),
                &verify,
            )
            .unwrap();
        assert_eq!(
            remote.publish(backup, &verify).await.unwrap(),
            RemoteProgress::VerifiedBackup {
                backup_id,
                commit_id: original.commit_id
            },
        );
        assert_eq!(
            remote
                .read_backup(backup_id, Some(original.dataset_id), &verify)
                .await
                .unwrap()
                .bytes,
            backup_bytes
        );
        let repeat = remote
            .prepare_publication(
                operation_id,
                PublicationIntent::Backup(backup_id),
                backup_bytes,
                &verify,
            )
            .unwrap();
        assert_eq!(
            remote.publish(repeat, &verify).await,
            Err(ContractError::RemoteChanged)
        );
        assert_eq!(server.head_puts(), 0);
        assert_eq!(server.head_bytes(), Some(head_bytes));
        assert_eq!(
            server
                .drain_calls()
                .iter()
                .filter(|call| call.method == "PUT" && call.path == Dav::backup_path(backup_id))
                .count(),
            1
        );
    }
}

#[tokio::test]
async fn independently_audits_both_conditions_before_a_head_put() {
    for (ignore_create_condition, ignore_replace_condition) in [(true, false), (false, true)] {
        let server = Dav::start(Behavior {
            ignore_create_condition,
            ignore_replace_condition,
            ..Behavior::default()
        })
        .await;
        let original = identity(DatasetId::new());
        let head_bytes = encode(PackageKind::SyncHead {}, original, 1);
        server.seed_head(head_bytes.clone());
        let remote = bind(&server);
        let observed = remote
            .read_head(Some(original.dataset_id), &verify)
            .await
            .unwrap()
            .unwrap();
        assert!(observed.strong_etag.is_some());
        assert_eq!(
            remote.probe().await.unwrap(),
            ConditionalWrites::Unsupported
        );
        assert_eq!(
            remote
                .publish(
                    prepare_head(&remote, observed.head(), identity(original.dataset_id)),
                    &verify
                )
                .await,
            Err(ContractError::ConditionalWriteUnsupported),
        );
        let backup_id = BackupId::new();
        let backup = remote
            .prepare_publication(
                OperationId::new(),
                PublicationIntent::Backup(backup_id),
                encode(PackageKind::Backup { backup_id }, original, 1),
                &verify,
            )
            .unwrap();
        assert_eq!(
            remote.publish(backup, &verify).await.unwrap(),
            RemoteProgress::VerifiedBackup {
                backup_id,
                commit_id: original.commit_id
            },
        );
        assert_eq!(server.head_puts(), 0);
        assert_eq!(server.head_bytes(), Some(head_bytes));
    }
}

#[tokio::test]
async fn a_server_rejecting_condition_headers_still_allows_one_fresh_backup() {
    let server = Dav::start(Behavior {
        reject_conditions: true,
        ..Behavior::default()
    })
    .await;
    let original = identity(DatasetId::new());
    let head_bytes = encode(PackageKind::SyncHead {}, original, 1);
    server.seed_head(head_bytes.clone());
    let remote = bind(&server);
    let prior = remote
        .read_head(Some(original.dataset_id), &verify)
        .await
        .unwrap()
        .unwrap()
        .head();
    assert_eq!(
        remote
            .publish(
                prepare_head(&remote, prior, identity(original.dataset_id)),
                &verify
            )
            .await,
        Err(ContractError::ConditionalWriteUnsupported),
    );

    let backup_id = BackupId::new();
    let backup_bytes = encode(PackageKind::Backup { backup_id }, original, 1);
    let prepare_backup = || {
        remote
            .prepare_publication(
                OperationId::new(),
                PublicationIntent::Backup(backup_id),
                backup_bytes.clone(),
                &verify,
            )
            .unwrap()
    };
    assert_eq!(
        remote.publish(prepare_backup(), &verify).await.unwrap(),
        RemoteProgress::VerifiedBackup {
            backup_id,
            commit_id: original.commit_id
        },
    );
    assert_eq!(
        remote.publish(prepare_backup(), &verify).await,
        Err(ContractError::RemoteChanged)
    );
    assert_eq!(
        remote
            .read_backup(backup_id, Some(original.dataset_id), &verify)
            .await
            .unwrap()
            .bytes,
        backup_bytes
    );
    assert_eq!(server.head_bytes(), Some(head_bytes));
    assert_eq!(server.head_puts(), 0);
    let calls = server.drain_calls();
    let writes: Vec<_> = calls
        .iter()
        .filter(|call| call.method == "PUT" && call.path == Dav::backup_path(backup_id))
        .collect();
    assert_eq!(writes.len(), 1);
    assert_eq!(writes[0].if_match, None);
    assert_eq!(writes[0].if_none_match, None);
}

#[tokio::test]
async fn prior_binding_refuses_missing_and_foreign_heads_without_any_put() {
    let server = Dav::start(Behavior::default()).await;
    let original = identity(DatasetId::new());
    server.seed_head(encode(PackageKind::SyncHead {}, original, 1));
    let remote = bind(&server);
    let prior = remote
        .read_head(Some(original.dataset_id), &verify)
        .await
        .unwrap()
        .unwrap()
        .head();
    let candidate = identity(original.dataset_id);

    server.remove_head();
    assert_eq!(
        remote
            .publish(prepare_head(&remote, prior.clone(), candidate), &verify)
            .await,
        Err(ContractError::RemoteMissing),
    );
    let foreign = identity(DatasetId::new());
    server.seed_head(encode(PackageKind::SyncHead {}, foreign, 1));
    assert_eq!(
        remote
            .publish(prepare_head(&remote, prior, candidate), &verify)
            .await,
        Err(ContractError::TargetChanged),
    );
    assert!(!server.drain_calls().iter().any(|call| call.method == "PUT"));
}

#[tokio::test]
async fn deletion_after_the_preflight_get_is_detected_without_recreating_the_head() {
    let server = Dav::start(Behavior {
        head_fault: PutFault::RemoveBeforeConditionalPut,
        ..Behavior::default()
    })
    .await;
    let original = identity(DatasetId::new());
    server.seed_head(encode(PackageKind::SyncHead {}, original, 1));
    let remote = bind(&server);
    let prior = remote
        .read_head(Some(original.dataset_id), &verify)
        .await
        .unwrap()
        .unwrap()
        .head();
    assert_eq!(
        remote
            .publish(
                prepare_head(&remote, prior, identity(original.dataset_id)),
                &verify
            )
            .await,
        Err(ContractError::RemoteMissing),
    );
    assert_eq!(server.head_puts(), 1);
    assert!(server.head_bytes().is_none());
}

#[tokio::test]
async fn maps_permission_failures_at_their_actual_http_boundary() {
    for behavior in [
        Behavior {
            deny_read: true,
            ..Behavior::default()
        },
        Behavior {
            deny_probe: true,
            ..Behavior::default()
        },
        Behavior {
            deny_head_put: true,
            ..Behavior::default()
        },
    ] {
        let expected_head_puts = usize::from(behavior.deny_head_put);
        let server = Dav::start(behavior).await;
        let candidate = identity(DatasetId::new());
        let remote = bind(&server);
        assert_eq!(
            remote
                .publish(
                    prepare_head(&remote, RemoteHead::NewTarget, candidate),
                    &verify
                )
                .await,
            Err(ContractError::AccessDenied),
        );
        assert_eq!(server.head_puts(), expected_head_puts);
        assert!(server.head_bytes().is_none());
    }
    let server = Dav::start(Behavior {
        require_basic_auth: true,
        ..Behavior::default()
    })
    .await;
    let mut target = server.target();
    target.username = "fixture".to_owned();
    let bind = |password| {
        Remote::bind(
            &target,
            &target,
            ConfigSpaceId::new(),
            password,
            Duration::from_secs(1),
        )
        .unwrap()
    };
    assert_eq!(
        bind(Some("bad")).read_head(None, &verify).await.err(),
        Some(ContractError::AccessDenied)
    );
    assert!(bind(Some("synthetic"))
        .read_head(None, &verify)
        .await
        .unwrap()
        .is_none());
    assert_eq!(server.head_puts(), 0);
}

#[tokio::test]
async fn short_writes_and_lost_replies_never_replay_the_put() {
    for (fault, resolves) in [
        (PutFault::ShortWrite, false),
        (PutFault::DropBeforeStore, false),
        (PutFault::DropAfterStore, true),
        (PutFault::TimeoutAfterStore, true),
        (PutFault::Redirect, false),
    ] {
        let server = Dav::start(Behavior {
            head_fault: fault,
            ..Behavior::default()
        })
        .await;
        let target = server.target();
        let space = ConfigSpaceId::new();
        let remote =
            Remote::bind(&target, &target, space, None, Duration::from_millis(500)).unwrap();
        let candidate = identity(DatasetId::new());
        let prepared = prepare_head(&remote, RemoteHead::NewTarget, candidate);
        let persisted = serde_json::to_vec(prepared.record()).unwrap();
        assert_eq!(
            remote.publish(prepared, &verify).await.unwrap(),
            unknown(candidate, None)
        );
        assert_eq!(server.head_puts(), 1);
        let sent = server.drain_calls();
        assert!(!sent.iter().any(|call| call.path == "/dav/redirected"));

        let receipt: PublicationRecord = serde_json::from_slice(&persisted).unwrap();
        let mut restarted = target.clone();
        restarted.service_instance_id = ServiceInstanceId::new();
        let remote =
            Remote::bind(&restarted, &restarted, space, None, Duration::from_secs(1)).unwrap();

        assert_eq!(
            remote
                .query_publication(OperationId::new(), &receipt, &verify)
                .await,
            Err(ContractError::OperationNotFound),
        );
        assert!(server.drain_calls().is_empty());
        assert_eq!(
            remote
                .query_publication(candidate.operation_id, &receipt, &verify)
                .await
                .unwrap(),
            if resolves {
                verified_head(candidate)
            } else {
                unknown(candidate, None)
            },
        );
        let query = server.drain_calls();
        assert_eq!(query.len(), 1);
        assert_eq!(query[0].method, "GET");
    }
}

#[tokio::test]
async fn exact_ciphertext_and_verified_identity_are_both_required_to_confirm() {
    let server = Dav::start(Behavior {
        head_fault: PutFault::DropAfterStore,
        ..Behavior::default()
    })
    .await;
    let remote = bind(&server);
    let candidate = identity(DatasetId::new());
    let prepared = prepare_head(&remote, RemoteHead::NewTarget, candidate);
    let receipt = prepared.record().clone();
    assert_eq!(
        remote.publish(prepared, &verify).await.unwrap(),
        unknown(candidate, None)
    );
    let wrong_auth =
        |_: &[u8], _: PackageKind, _: Option<DatasetId>| Err(ContractError::AuthenticationFailed);
    assert_eq!(
        remote
            .query_publication(candidate.operation_id, &receipt, &wrong_auth)
            .await
            .unwrap(),
        unknown(candidate, None),
    );

    server.seed_head(encode(PackageKind::SyncHead {}, candidate, 2));
    assert_eq!(
        remote
            .read_head(Some(candidate.dataset_id), &verify)
            .await
            .unwrap()
            .unwrap()
            .identity,
        candidate
    );
    assert_eq!(
        remote
            .query_publication(candidate.operation_id, &receipt, &verify)
            .await
            .unwrap(),
        unknown(candidate, None),
    );
    assert_eq!(server.head_puts(), 1);
}

#[tokio::test]
async fn unreadable_successful_put_stays_unknown_until_authenticated_query() {
    let server = Dav::start(Behavior::default()).await;
    let remote = bind(&server);
    let candidate = identity(DatasetId::new());
    let prepared = prepare_head(&remote, RemoteHead::NewTarget, candidate);
    let receipt = prepared.record().clone();
    let wrong_auth =
        |_: &[u8], _: PackageKind, _: Option<DatasetId>| Err(ContractError::AuthenticationFailed);
    assert_eq!(
        remote.publish(prepared, &wrong_auth).await.unwrap(),
        unknown(candidate, None)
    );
    assert_eq!(server.head_puts(), 1);
    server.drain_calls();
    assert_eq!(
        remote
            .query_publication(candidate.operation_id, &receipt, &verify)
            .await
            .unwrap(),
        verified_head(candidate),
    );
    let query = server.drain_calls();
    assert_eq!(query.len(), 1);
    assert_eq!(query[0].method, "GET");
}

#[tokio::test]
async fn prepared_send_and_receipt_lookup_cannot_switch_scope() {
    let server = Dav::start(Behavior::default()).await;
    let target = server.target();
    let space = ConfigSpaceId::new();
    let remote = Remote::bind(&target, &target, space, None, Duration::from_secs(1)).unwrap();
    let candidate = identity(DatasetId::new());
    let prepared = prepare_head(&remote, RemoteHead::NewTarget, candidate);
    let receipt = prepared.record().clone();
    let mut restarted = target.clone();
    restarted.service_instance_id = ServiceInstanceId::new();
    let new_remote =
        Remote::bind(&restarted, &restarted, space, None, Duration::from_secs(1)).unwrap();
    assert_eq!(
        new_remote.publish(prepared, &verify).await,
        Err(ContractError::TargetChanged)
    );

    for (other, other_space) in [
        (target.clone(), ConfigSpaceId::new()),
        (
            ExpectedTarget {
                remote_path: format!("dataset-v2/other/{HEAD_FILENAME}"),
                ..target.clone()
            },
            space,
        ),
        (
            ExpectedTarget {
                service_id: "other".into(),
                ..target
            },
            space,
        ),
    ] {
        let new_remote =
            Remote::bind(&other, &other, other_space, None, Duration::from_secs(1)).unwrap();
        assert_eq!(
            new_remote
                .query_publication(candidate.operation_id, &receipt, &verify)
                .await,
            Err(ContractError::TargetChanged),
        );
    }
    assert!(server.drain_calls().is_empty());
}

#[tokio::test]
async fn backup_query_resolves_the_independent_object_and_its_operation() {
    let server = Dav::start(Behavior {
        backup_fault: PutFault::DropAfterStore,
        ..Behavior::default()
    })
    .await;
    let original = identity(DatasetId::new());
    let head_bytes = encode(PackageKind::SyncHead {}, original, 1);
    server.seed_head(head_bytes.clone());
    let remote = bind(&server);
    let backup_id = BackupId::new();
    let operation_id = OperationId::new();
    let backup = remote
        .prepare_publication(
            operation_id,
            PublicationIntent::Backup(backup_id),
            encode(PackageKind::Backup { backup_id }, original, 1),
            &verify,
        )
        .unwrap();
    let receipt = backup.record().clone();
    assert_eq!(
        remote.publish(backup, &verify).await.unwrap(),
        unknown(original, Some(backup_id))
    );
    assert_eq!(server.head_bytes(), Some(head_bytes));
    assert_eq!(server.head_puts(), 0);
    server.drain_calls();
    assert_eq!(
        remote
            .query_publication(original.operation_id, &receipt, &verify)
            .await,
        Err(ContractError::OperationNotFound),
    );
    assert_eq!(
        remote
            .query_publication(operation_id, &receipt, &verify)
            .await
            .unwrap(),
        RemoteProgress::VerifiedBackup {
            backup_id,
            commit_id: original.commit_id
        }
    );
    let query = server.drain_calls();
    assert_eq!(query.len(), 1);
    assert_eq!(query[0].method, "GET");
    assert_eq!(query[0].path, Dav::backup_path(backup_id));
}

#[tokio::test]
async fn size_bounds_stop_over_limit_network_reads_and_local_sends() {
    for stream_get in [false, true] {
        let server = Dav::start(Behavior {
            stream_get,
            ..Behavior::default()
        })
        .await;
        let remote = bind(&server);
        let mut too_large = vec![0; MAX_PACKAGE_BYTES + 1];
        too_large[..ENVELOPE_MAGIC.len()].copy_from_slice(ENVELOPE_MAGIC);
        assert_eq!(
            remote
                .prepare_publication(
                    OperationId::new(),
                    PublicationIntent::Head(RemoteHead::NewTarget),
                    too_large.clone(),
                    &verify
                )
                .err(),
            Some(ContractError::PackageTooLarge),
        );
        assert!(server.drain_calls().is_empty());
        server.seed_head(too_large);
        assert_eq!(
            remote.read_head(None, &verify).await.err(),
            Some(ContractError::PackageTooLarge)
        );
        assert_eq!(server.head_puts(), 0);
    }
}
