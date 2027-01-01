//! Loopback WebDAV fixture shared by the HTTP and encrypted exchange tests.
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
    pub dav_locks: bool,
    pub allow_competing_locks: bool,
    pub ignore_missing_lock: bool,
    pub lock_returns_ok: bool,
    pub ignore_expired_lock: bool,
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
    locks: HashMap<String, String>,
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
        "LOCK" if state.behavior.dav_locks => {
            if state.locks.contains_key(&path) && !state.behavior.allow_competing_locks {
                return Response::status(423);
            }
            let created = !state.objects.contains_key(&path);
            if created {
                state.write(path.clone(), vec![]);
            }
            let token = format!("<urn:uuid:{}>", uuid::Uuid::new_v4());
            state.locks.insert(path, token.clone());
            Response {
                status: if created && !state.behavior.lock_returns_ok {
                    201
                } else {
                    200
                },
                headers: format!("Lock-Token: {token}\r\n"),
                ..Response::default()
            }
        }
        "UNLOCK" if state.behavior.dav_locks => {
            if state.locks.get(&path) != headers.get("lock-token") {
                return Response::status(409);
            }
            state.locks.remove(&path);
            Response::status(204)
        }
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
            if matches!(state.behavior.tags, Tags::Strong)
                && headers.get("if-none-match").map(String::as_str) == Some(object.tag.as_str())
            {
                return Response {
                    status: 304,
                    headers: format!("ETag: {}\r\n", object.tag),
                    bytes: Vec::new(),
                    omit_length: false,
                    ..Response::default()
                };
            }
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
            if let Some(token) = state.locks.get(&path) {
                if !state.behavior.ignore_missing_lock
                    && headers.get("if") != Some(&format!("({token})"))
                {
                    return Response::status(423);
                }
            } else if headers.contains_key("if") && !state.behavior.ignore_expired_lock {
                return Response::status(412);
            }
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
