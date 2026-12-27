//! Ordered per-record SFTP results. The individual handlers are the same
//! entry points used by ordinary requests; scope, gate, approval and audit
//! therefore apply to each actual operation.
use super::*;
use serde_json::{json, Value};
use std::sync::OnceLock;
use tokio::sync::Notify;

const MAX_ITEMS: usize = 32;
const MAX_RECORDS: usize = 64;
const DEFAULT_READ_BYTES: usize = 32 * 1024;
const MAX_READ_BYTES: usize = 5 * 1024 * 1024;
const DEFAULT_LIST_ENTRIES: usize = 500;
const MAX_LIST_ENTRIES: usize = 5000;
type Failure = (StatusCode, Json<ErrorBody>);

#[derive(Deserialize, Serialize)]
pub(super) struct BatchBody {
    #[serde(default)]
    batch_id: Option<Uuid>,
    host: Option<String>,
    source: Option<String>,
    items: Vec<Value>,
    max_read_bytes: Option<usize>,
    max_list_entries: Option<usize>,
    // Keep legacy fingerprints stable when this option was not supplied.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    stop_on_error: Option<bool>,
}

#[derive(Default)]
struct BatchProgress {
    results: Vec<Value>,
    read_bytes: usize,
    list_entries: usize,
    finished: Option<Instant>,
}

struct BatchRecord {
    id: Uuid,
    owner: [u8; 32],
    fingerprint: [u8; 32],
    total: usize,
    read_budget: usize,
    list_budget: usize,
    progress: Mutex<BatchProgress>,
    notify: Notify,
    done: OnceLock<()>,
}

impl BatchRecord {
    async fn report(&self, auth: &AuthContext) -> Value {
        let progress = self.progress.lock().await;
        let results: Vec<Value> = progress.results.iter().map(|result| {
            if let Some(host) = result["host"].as_str() {
                if auth.scope.is_some() && !scope_allows_observe_host(auth, host) {
                    return json!({"index":result["index"],"id":result["id"],"host":host,
                        "operation":result["operation"],"ok":false,"status":403,
                        "error":{"code":"scope_denied","error":"result is outside current host scope"}});
                }
            }
            let mut result=result.clone();
            if result["error"]["code"]=="host_not_found" {
                if let Some(host)=result["host"].as_str(){
                    let names=agent2ssh::list_hosts_core().unwrap_or_default().into_iter()
                        .filter(|profile|auth.scope.as_ref().is_none_or(|scope|agent2ssh::remote::daemon_scope_allows_host(scope,&profile.name,&profile.tags)))
                        .map(|profile|profile.name);
                    let hints=agent2ssh::host_suggestions::suggest_host_names(host,names);
                    if !result["error"]["details"].is_object(){result["error"]["details"]=json!({});}
                    result["error"]["details"]["host_suggestions"]=json!(hints);
                }
            }
            result
        }).collect();
        let successful = results.iter().filter(|item| item["ok"] == true).count();
        json!({"batch_id":self.id,"finished":progress.finished.is_some(),"total":self.total,
            "completed":results.len(),"successful":successful,"failed":results.len()-successful,
            "skipped":if progress.finished.is_some() { self.total - results.len() } else { 0 },
            "read_budget_bytes":self.read_budget,"read_bytes":progress.read_bytes,
            "list_budget_entries":self.list_budget,"list_entries":progress.list_entries,"results":results})
    }

    async fn wait(&self, auth: &AuthContext) -> Value {
        loop {
            let notified = self.notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if self.done.get().is_some() {
                return self.report(auth).await;
            }
            notified.await;
        }
    }
}

pub(super) struct Registry {
    batches: Mutex<HashMap<Uuid, Arc<BatchRecord>>>,
    receipts: work_receipts::Receipts,
}

impl Registry {
    #[cfg(test)]
    pub(super) fn new() -> Self {
        Self {
            batches: Mutex::new(HashMap::new()),
            receipts: work_receipts::Receipts::memory(),
        }
    }

    pub(super) fn persistent(config_dir: &std::path::Path) -> Self {
        Self {
            batches: Mutex::new(HashMap::new()),
            receipts: work_receipts::Receipts::persistent(config_dir, "sftp_batch_receipts.json"),
        }
    }

    async fn reap(batches: &mut HashMap<Uuid, Arc<BatchRecord>>) {
        let mut expired = Vec::new();
        for (id, batch) in batches.iter() {
            if batch
                .progress
                .lock()
                .await
                .finished
                .is_some_and(|at| at.elapsed() >= std::time::Duration::from_secs(3600))
            {
                expired.push(*id);
            }
        }
        for id in expired {
            batches.remove(&id);
        }
    }

    async fn get(&self, id: Uuid, auth: &AuthContext) -> Result<Arc<BatchRecord>, Failure> {
        let mut batches = self.batches.lock().await;
        Self::reap(&mut batches).await;
        if let Some(batch) = batches
            .get(&id)
            .filter(|batch| auth.scope.is_none() || batch.owner == auth.principal)
        {
            return Ok(batch.clone());
        }
        Err((
            StatusCode::NOT_FOUND,
            Json(ErrorBody::coded(
                "sftp_batch_unavailable",
                "batch result unavailable; do not replay an unknown operation",
            )),
        ))
    }
}

fn item_error(status: StatusCode, error: impl ToString) -> Failure {
    err(status, error)
}
fn invalid(message: impl ToString) -> Failure {
    (
        StatusCode::BAD_REQUEST,
        Json(ErrorBody::coded("invalid_arguments", message)),
    )
}

/// Reuse the typed JSON bodies of the ordinary handlers. A malformed item
/// does not discard its siblings; a malformed batch envelope is rejected
/// before any operation is sent.
macro_rules! dispatch {
    ($handler:ident, $body:ty, $state:expr, $auth:expr, $value:expr) => {{
        let request: $body = serde_json::from_value($value).map_err(invalid)?;
        let Json(result) = $handler(
            State($state.clone()),
            Extension($auth.clone()),
            Json(request),
        )
        .await?;
        serde_json::to_value(result).map_err(|e| item_error(StatusCode::INTERNAL_SERVER_ERROR, e))
    }};
}

tokio::task_local! {
    static BOUND_ITEM: (String, agent2ssh::route_binding::ExpectedRoute);
}

fn load_bound_config(
    host: &str,
    route: &agent2ssh::route_binding::ExpectedRoute,
) -> Result<Arc<agent2ssh::types::AppConfig>, Failure> {
    let config = load_config().map_err(|error| {
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(ErrorBody::coded("route_unavailable", error)),
        )
    })?;
    agent2ssh::route_binding::validate_routes(
        &config,
        &[host.to_owned()],
        std::slice::from_ref(route),
    )
    .map_err(|error| {
        (
            StatusCode::CONFLICT,
            Json(ErrorBody::coded(
                "route_changed",
                format!("batch item route changed; no SFTP operation dispatched ({error:#})"),
            )),
        )
    })?;
    Ok(Arc::new(config))
}

/// Runs after policy and approval, before the handler can open an SFTP channel.
pub(super) fn recheck_authorized_route(host: &str) -> Result<(), Failure> {
    BOUND_ITEM
        .try_with(|(expected_host, expected)| {
            if expected_host != host {
                return Err(invalid("bound batch item host changed"));
            }
            load_bound_config(host, expected).map(|_| ())
        })
        .unwrap_or(Ok(()))
}

/// Keep the authorized route snapshot in scope through the SSH operation.
pub(super) async fn with_bound_route<T>(
    host: &str,
    expected: Option<agent2ssh::route_binding::ExpectedRoute>,
    operation: impl std::future::Future<Output = Result<T, Failure>>,
) -> Result<T, Failure> {
    if let Some(route) = expected {
        let config = load_bound_config(host, &route)?;
        return BOUND_ITEM
            .scope(
                (host.to_owned(), route),
                agent2ssh::core::with_sftp_batch_config(config, operation),
            )
            .await;
    }
    operation.await
}

async fn execute_bound_item(
    s: &AppState,
    auth: &AuthContext,
    host: &str,
    operation: &str,
    value: Value,
) -> Result<Value, Failure> {
    // The specialized content handlers already verify and freeze their own route.
    if !matches!(operation, "read" | "write") {
        if let Some(expected) = value.get("expected_route").filter(|route| !route.is_null()) {
            let route = serde_json::from_value(expected.clone()).map_err(invalid)?;
            return with_bound_route(host, Some(route), execute_item(s, auth, operation, value))
                .await;
        }
    }
    execute_item(s, auth, operation, value).await
}

async fn execute_item(
    s: &AppState,
    auth: &AuthContext,
    operation: &str,
    value: Value,
) -> Result<Value, Failure> {
    match operation {
        "read"=>dispatch!(sftp_read_content,SftpContentBody<SftpReadRequest>,s,auth,value),
        "write"=>dispatch!(sftp_write_content,SftpContentBody<SftpWriteRequest>,s,auth,value),
        "ls"=>dispatch!(sftp_entries,SftpContentBody<SftpMetadataRequest>,s,auth,value),
        "stat"=>dispatch!(sftp_metadata,SftpContentBody<SftpMetadataRequest>,s,auth,value),
        "file"=>dispatch!(sftp_file_operation,SftpContentBody<agent2ssh::types::SftpFileRequest>,s,auth,value),
        "mkdir"=>dispatch!(sftp_mkdir,SftpMkdirBody,s,auth,value),
        "rename"=>dispatch!(sftp_rename,SftpRenameBody,s,auth,value),
        "rm"=>dispatch!(sftp_rm,SftpDirBody,s,auth,value),
        "rmdir"=>dispatch!(sftp_rmdir,SftpDirBody,s,auth,value),
        "rm-rf"=>dispatch!(sftp_rm_rf,SftpDirBody,s,auth,value),
        _=>Err(invalid("unsupported batch operation; use read, write, ls, stat, file, mkdir, rename, rm, rmdir or rm-rf")),
    }
}

async fn run(s: AppState, auth: AuthContext, body: BatchBody, batch: Arc<BatchRecord>) {
    for (index, item) in body.items.into_iter().enumerate() {
        let operation = item["operation"].as_str().unwrap_or_default().to_owned();
        let item_id = item["id"].as_str().map(str::to_owned);
        let check_write_receipt = operation == "write"
            && item["verify"] == true
            && (!item["expected_route"].is_null() || body.stop_on_error.is_some());
        // Only an absent host inherits the batch default. A malformed
        // explicit target must never dispatch a mutation to that default.
        let host = match item.get("host") {
            None => body.host.clone(),
            Some(value) => value.as_str().map(str::to_owned),
        };
        let outcome = async {
            if s.shutdown.is_cancelled_now() {
                return Err(item_error(
                    StatusCode::SERVICE_UNAVAILABLE,
                    "daemon shutting down; item not dispatched",
                ));
            }
            let mut value = item;
            if !value.is_object() {
                return Err(invalid("item must be an object"));
            }
            if value.get("host").is_some_and(|value| !value.is_string()) {
                return Err(invalid("explicit host must be a string"));
            }
            if value
                .get("id")
                .is_some_and(|id| !id.is_null() && !id.is_string())
            {
                return Err(invalid("item id must be a string"));
            }
            let host = host
                .as_ref()
                .filter(|host| !host.trim().is_empty())
                .ok_or_else(|| invalid("host required"))?;
            value["host"] = json!(host);
            value["source"] = json!(body.source);
            let (remaining_bytes, remaining_entries) = {
                let progress = batch.progress.lock().await;
                (
                    batch.read_budget.saturating_sub(progress.read_bytes),
                    batch.list_budget.saturating_sub(progress.list_entries),
                )
            };
            if operation == "read" {
                if remaining_bytes == 0 {
                    return Err((
                        StatusCode::BAD_REQUEST,
                        Json(ErrorBody::coded(
                            "batch_output_budget",
                            "read budget exhausted; no read dispatched",
                        )),
                    ));
                }
                let requested = value
                    .get("max_bytes")
                    .map(|bytes| serde_json::from_value::<Option<usize>>(bytes.clone()))
                    .transpose()
                    .map_err(invalid)?
                    .flatten();
                if requested.is_some_and(|bytes| !(1..=MAX_READ_BYTES).contains(&bytes)) {
                    return Err(invalid("max_bytes must be 1–5242880"));
                }
                value["max_bytes"] = json!(requested.unwrap_or(256 * 1024).min(remaining_bytes));
            }
            if operation == "ls" || (operation == "file" && value["action"] == "search") {
                if remaining_entries == 0 {
                    return Err((
                        StatusCode::BAD_REQUEST,
                        Json(ErrorBody::coded(
                            "batch_output_budget",
                            "listing budget exhausted; no listing dispatched",
                        )),
                    ));
                }
                let requested = value
                    .get("limit")
                    .map(|limit| serde_json::from_value::<Option<usize>>(limit.clone()))
                    .transpose()
                    .map_err(invalid)?
                    .flatten();
                if requested.is_some_and(|limit| !(1..=1000).contains(&limit)) {
                    return Err(invalid("limit must be 1–1000"));
                }
                value["limit"] = json!(requested.unwrap_or(100).min(remaining_entries));
            }
            let context = agent2ssh::store::ExecAuditContext::new(Some(format!(
                "batch_id={} item_index={index}",
                batch.id
            )));
            agent2ssh::store::with_exec_audit_context(
                context,
                execute_bound_item(&s, &auth, host, &operation, value),
            )
            .await
        }
        .await;
        let mut progress = batch.progress.lock().await;
        match outcome {
            Ok(result) if check_write_receipt && result["verified"] != true => {
                let reason = result["verification_error"]
                    .as_str()
                    .unwrap_or("the write may have landed; verify the final file before retrying");
                progress.results.push(json!({
                    "index":index,"id":item_id,"host":host,"operation":operation,"ok":false,
                    "status":200,"error":{"code":"sftp_write_unverified","error":reason},"result":result
                }));
                if body.stop_on_error == Some(true) {
                    break;
                }
            }
            Ok(result) => {
                if operation == "read" {
                    let length = result["next_offset"]
                        .as_u64()
                        .unwrap_or(0)
                        .saturating_sub(result["offset"].as_u64().unwrap_or(0));
                    progress.read_bytes += length as usize;
                }
                if let Some(entries) = result["entries"].as_array() {
                    progress.list_entries += entries.len();
                }
                progress.results.push(json!({"index":index,"id":item_id,"host":host,"operation":operation,"ok":true,"status":200,"result":result}));
            }
            Err((status, Json(mut error))) => {
                if error.code.is_none() {
                    error.code =
                        Some(agent2ssh::error_codes::code_for_message(&error.error).into());
                }
                progress.results.push(json!({"index":index,"id":item_id,"host":host,"operation":operation,"ok":false,"status":status.as_u16(),"error":error}));
                if body.stop_on_error == Some(true) {
                    break;
                }
            }
        }
    }
    s.sftp_batches
        .receipts
        .finish(batch.id, work_receipts::ReceiptState::Succeeded);
    batch.progress.lock().await.finished = Some(Instant::now());
    let _ = batch.done.set(());
    batch.notify.notify_waiters();
}

pub(super) async fn start(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(mut body): Json<BatchBody>,
) -> Result<Json<Value>, Failure> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    if body.items.is_empty() || body.items.len() > MAX_ITEMS {
        return Err(invalid("items must contain 1–32 operations"));
    }
    let read_budget = body.max_read_bytes.unwrap_or(DEFAULT_READ_BYTES);
    let list_budget = body.max_list_entries.unwrap_or(DEFAULT_LIST_ENTRIES);
    if !(1..=MAX_READ_BYTES).contains(&read_budget)
        || !(1..=MAX_LIST_ENTRIES).contains(&list_budget)
    {
        return Err(invalid(
            "read budget must be 1–5242880 bytes; listing budget must be 1–5000 entries",
        ));
    }
    body.source = Some(source_or_env_for_request(body.source.take(), "daemon")?);
    let id = body.batch_id.unwrap_or_else(Uuid::new_v4);
    body.batch_id = Some(id);
    let fingerprint = work_receipts::fingerprint(&body)?;
    let caller = auth.clone();
    let batch = tokio::spawn(async move {
        reserve_and_start(s, caller, body, id, fingerprint, read_budget, list_budget).await
    })
    .await
    .map_err(|error| item_error(StatusCode::INTERNAL_SERVER_ERROR, error))??;
    Ok(Json(batch.wait(&auth).await))
}

async fn reserve_and_start(
    s: AppState,
    auth: AuthContext,
    body: BatchBody,
    id: Uuid,
    fingerprint: [u8; 32],
    read_budget: usize,
    list_budget: usize,
) -> Result<Arc<BatchRecord>, Failure> {
    let drain = s.drain_registry.register().await;
    let reservation = async {
        let mut batches = s.sftp_batches.batches.lock().await;
        Registry::reap(&mut batches).await;
        if let Some(existing) = batches.get(&id) {
            if auth.principal != existing.owner || fingerprint != existing.fingerprint {
                return Err((
                    StatusCode::CONFLICT,
                    Json(ErrorBody::coded(
                        "sftp_batch_conflict",
                        "batch_id belongs to another request",
                    )),
                ));
            }
            return Ok((existing.clone(), false));
        }
        if batches.len() >= MAX_RECORDS {
            let mut oldest = None;
            for (id, batch) in batches.iter() {
                if let Some(at) = batch.progress.lock().await.finished {
                    if oldest.is_none_or(|(_, previous)| at < previous) {
                        oldest = Some((*id, at));
                    }
                }
            }
            if let Some((oldest, _)) = oldest {
                batches.remove(&oldest);
            } else {
                return Err(item_error(
                    StatusCode::TOO_MANY_REQUESTS,
                    "active batch limit reached",
                ));
            }
        }
        s.sftp_batches
            .receipts
            .reserve(id, &auth, "sftp_batch", fingerprint, false)?;
        let batch = Arc::new(BatchRecord {
            id,
            owner: auth.principal,
            fingerprint,
            total: body.items.len(),
            read_budget,
            list_budget,
            progress: Mutex::new(BatchProgress::default()),
            notify: Notify::new(),
            done: OnceLock::new(),
        });
        batches.insert(id, batch.clone());
        Ok((batch, true))
    }
    .await;
    let (batch, created) = match reservation {
        Ok(value) => value,
        Err(error) => {
            drain.unregister().await;
            return Err(error);
        }
    };
    if created {
        let worker = batch.clone();
        let actor = auth.clone();
        tokio::spawn(async move {
            run(s, actor, body, worker).await;
            drain.unregister().await;
        });
    } else {
        drain.unregister().await;
    }
    Ok(batch)
}

pub(super) async fn status(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<Uuid>,
) -> Result<Json<Value>, Failure> {
    Ok(Json(
        s.sftp_batches.get(id, &auth).await?.report(&auth).await,
    ))
}
