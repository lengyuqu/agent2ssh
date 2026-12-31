//! CLI transport for the selected daemon's WebDAV V2 HTTP contract.
use agent2ssh::webdav_v2::contract::{
    ApplyRequest, BackupId, CommitId, CommitReceipt, ContractError, DatasetId, Decision,
    DownloadId, ExpectedTarget, ObjectKind, Operation, OperationId, OperationStatus, Plan, PlanId,
    PlanRequest, RemoteProgress, Scope, ServiceInstanceId, Status, CAPABILITY,
};
use clap::{Args, Subcommand};
use reqwest::{Method, StatusCode, Url};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::{json, Value};
use std::{collections::BTreeMap, io::Read, path::PathBuf, time::Duration};
use uuid::Uuid;
use zeroize::Zeroizing;

const INSTANCE_HEADER: &str = "x-agent2ssh-workflow-instance";
const REQUEST_TIMEOUT: Duration = Duration::from_secs(120);
const MAX_INPUT_BYTES: u64 = 64 * 1024;

type Result<T> = std::result::Result<T, Failure>;

#[derive(Debug, Args)]
pub(super) struct DatasetCli {
    /// Print compact, machine-readable JSON, including structured errors
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Show the saved target and credential presence
    Config,
    /// Save the dataset target on the local daemon
    Configure(Configure),
    /// Rotate the local dataset passphrase or recover its receipt by request ID
    Rotate {
        #[command(flatten)]
        request: RequestId,
        /// Environment variable containing the new passphrase. Omit it to query the original request
        #[arg(long)]
        new_sync_password_env: Option<String>,
    },
    /// Preview changes and redacted conflicts without applying them
    #[command(visible_alias = "diff")]
    Plan {
        /// Operation to preview
        #[arg(long, default_value = "sync", value_parser = parse_action)]
        action: Operation,
        #[command(flatten)]
        selection: PlanSelection,
    },
    /// Apply a reviewed plan using a client-generated request ID
    #[command(visible_alias = "sync")]
    Apply {
        /// Plan ID returned by the selected daemon
        #[arg(long, value_parser = parse_id::<PlanId>)]
        plan_id: PlanId,
        #[command(flatten)]
        request: RequestId,
        /// Confirm the exact comma-separated scope shown by the plan
        #[arg(long, required = true, value_delimiter = ',', value_parser = parse_kind)]
        scope: Vec<ObjectKind>,
        /// JSON array of explicitly selected decisions. Missing decisions defer conflicts
        #[arg(long)]
        decisions_file: Option<PathBuf>,
    },
    /// Preview an immutable backup or list existing backups
    #[command(subcommand)]
    Backup(BackupCommand),
    /// Download and verify a historical backup for a subsequent restore preview
    #[command(subcommand)]
    Download(DownloadSource),
    /// Preview a local restore from a verified download
    Restore {
        /// ID returned by download on the same service and target
        #[arg(long, value_parser = parse_id::<DownloadId>)]
        download_id: DownloadId,
        /// Preview replacing the selected scope. Without this flag, merge the backup
        #[arg(long, requires = "scope")]
        replace_scope: bool,
        #[command(flatten)]
        selection: PlanSelection,
    },
    /// Read synchronization health and outstanding changes
    Status,
    /// Query the receipt for the original request ID on the same daemon
    Operation(RequestId),
    /// Undo an eligible local application by its original request ID
    Undo(RequestId),
}

#[derive(Debug, Subcommand)]
enum BackupCommand {
    /// Plan a new immutable backup; submit the plan with apply
    Plan(PlanSelection),
    /// List verified backups and the count of unavailable backups
    List,
}

#[derive(Debug, Subcommand)]
enum DownloadSource {
    /// Verify a V2 backup by ID
    Backup {
        #[arg(value_parser = parse_id::<BackupId>)]
        id: BackupId,
    },
    /// Migrate an already verified V1 desktop download on the selected daemon
    LegacyDesktop {
        id: String,
        /// Read credential material from the original paired local vault
        #[arg(long)]
        use_paired_source: bool,
        /// JSON mapping of legacy accounts to local accounts, with no secret values
        #[arg(long, requires = "use_paired_source")]
        accounts_file: Option<PathBuf>,
    },
    /// Migrate a versioned V1 CLI backup from the daemon's saved CLI WebDAV URL
    LegacyCli {
        #[arg(long)]
        url: String,
    },
}

#[derive(Debug, Args)]
struct Configure {
    /// Base URL of the WebDAV collection
    #[arg(long)]
    url: String,
    /// WebDAV username
    #[arg(long, default_value = "")]
    username: String,
    /// V2 head path under the collection
    #[arg(long, default_value = "dataset-v2/default/head.a2ssh-v2")]
    remote_path: String,
    /// Store the target in the disabled state
    #[arg(long)]
    disabled: bool,
    /// Environment variable containing the WebDAV login password
    #[arg(long, conflicts_with = "clear_password")]
    password_env: Option<String>,
    /// Clear the saved WebDAV login password
    #[arg(long)]
    clear_password: bool,
    /// Environment variable containing the sync passphrase
    #[arg(long)]
    sync_password_env: Option<String>,
}

#[derive(Debug, Args)]
struct PlanSelection {
    /// Comma-separated kinds (e.g. connection,profile,memory); defaults to the portable scope
    #[arg(long, value_delimiter = ',', value_parser = parse_kind)]
    scope: Vec<ObjectKind>,
    /// Require the selected dataset ID
    #[arg(long, value_parser = parse_id::<DatasetId>)]
    dataset_id: Option<DatasetId>,
}

#[derive(Debug, Args)]
struct RequestId {
    /// UUID saved by the caller before submitting the operation
    #[arg(long, visible_alias = "operation-id", value_parser = parse_id::<OperationId>)]
    request_id: OperationId,
}

fn parse_id<T: TryFrom<Uuid>>(raw: &str) -> std::result::Result<T, &'static str> {
    Uuid::parse_str(raw)
        .ok()
        .and_then(|id| T::try_from(id).ok())
        .ok_or("expected a non-nil UUID")
}

fn parse_kind(raw: &str) -> std::result::Result<ObjectKind, &'static str> {
    ObjectKind::deserialize(serde::de::value::StrDeserializer::<serde::de::value::Error>::new(raw))
        .map_err(|_| "expected a WebDAV V2 object kind")
}

fn parse_action(raw: &str) -> std::result::Result<Operation, &'static str> {
    match raw {
        "join" => Ok(Operation::Join),
        "sync" => Ok(Operation::Sync),
        "receive_only" => Ok(Operation::ReceiveOnly),
        "upload_only" => Ok(Operation::UploadOnly),
        "replace_remote" => Ok(Operation::ReplaceRemote),
        _ => Err("expected join, sync, receive_only, upload_only or replace_remote"),
    }
}

impl DatasetCli {
    pub(super) async fn run(self, alias: Option<&str>) -> anyhow::Result<()> {
        let alias = alias.unwrap_or("localhost");
        if matches!(
            &self.command,
            Command::Configure(_) | Command::Rotate { .. }
        ) && !super::cli_local_daemon(alias)
        {
            return Err(Failure::new(
                "access_denied",
                "Manage WebDAV V2 credentials through the local daemon's loopback endpoint.",
            )
            .into());
        }
        let client = Client::bind(alias).await?;
        let output = self.command.execute(&client).await?;
        if self.json {
            println!("{output}");
        } else {
            println!("{}", serde_json::to_string_pretty(&output)?);
        }
        Ok(())
    }
}

impl Command {
    async fn execute(self, client: &Client) -> Result<Value> {
        match self {
            Self::Config => output(client.config().await?),
            Self::Configure(options) => output(client.configure(options).await?),
            Self::Rotate {
                request,
                new_sync_password_env,
            } => output(
                client
                    .rotate(request.request_id, new_sync_password_env)
                    .await?,
            ),
            Self::Plan { action, selection } => output(client.plan(action, selection, None).await?),
            Self::Apply {
                plan_id,
                request,
                scope,
                decisions_file,
            } => {
                let decisions: Vec<Decision> = read_optional_json(decisions_file)?;
                let request = ApplyRequest {
                    plan_id,
                    operation_id: request.request_id,
                    confirmed_scope: Scope(scope),
                    decisions,
                };
                request.validate().map_err(Failure::contract)?;
                let receipt: CommitReceipt = client
                    .send(
                        Method::POST,
                        "/apply",
                        Some(&request),
                        Some(request.operation_id),
                    )
                    .await?;
                if receipt.operation_id != request.operation_id || receipt.plan_id != plan_id {
                    return Err(Failure::unknown(request.operation_id));
                }
                receipt
                    .validate()
                    .map_err(|_| Failure::unknown(request.operation_id))?;
                output(receipt)
            }
            Self::Backup(BackupCommand::Plan(selection)) => output(
                client
                    .plan(Operation::CreateBackup, selection, None)
                    .await?,
            ),
            Self::Backup(BackupCommand::List) => {
                output(client.get::<BackupList>("/backups").await?)
            }
            Self::Download(source) => output(client.download(source).await?),
            Self::Restore {
                download_id,
                replace_scope,
                selection,
            } => {
                let operation = if replace_scope {
                    Operation::RestoreReplaceScope
                } else {
                    Operation::RestoreMerge
                };
                output(client.plan(operation, selection, Some(download_id)).await?)
            }
            Self::Status => {
                let status: Status = client.get("/status").await?;
                if let Some(target) = &status.expected_target {
                    client.check_target(target)?;
                }
                output(status)
            }
            Self::Operation(request) => {
                let receipt: CommitReceipt = client
                    .get(&format!("/operations/{}", request.request_id.as_uuid()))
                    .await?;
                if receipt.operation_id != request.request_id {
                    return Err(Failure::invalid_response());
                }
                receipt
                    .validate()
                    .map_err(|_| Failure::invalid_response())?;
                output(receipt)
            }
            Self::Undo(request) => {
                let expected_target = client.config().await?.expected_target;
                let id = request.request_id;
                let body = json!({"expected_target": expected_target, "operation_id": id});
                let receipt: UndoReceipt = client
                    .send(Method::POST, "/undo", Some(&body), Some(id))
                    .await?;
                if receipt.operation_id != id {
                    return Err(Failure::unknown(id));
                }
                output(receipt)
            }
        }
    }
}

fn output(value: impl Serialize) -> Result<Value> {
    serde_json::to_value(value).map_err(|_| Failure::invalid_response())
}

#[derive(Deserialize, Serialize)]
struct ConfigView {
    expected_target: ExpectedTarget,
    password_configured: bool,
    sync_password_configured: bool,
}

#[derive(Deserialize, Serialize)]
struct DownloadReceipt {
    download_id: DownloadId,
    dataset_id: DatasetId,
    objects: usize,
    needs_credentials: usize,
}

#[derive(Deserialize, Serialize)]
struct BackupList {
    backups: Vec<BackupSummary>,
    unavailable: usize,
}

#[derive(Deserialize, Serialize)]
struct BackupSummary {
    backup_id: BackupId,
    commit_id: CommitId,
    created_at: chrono::DateTime<chrono::Utc>,
}

#[derive(Deserialize, Serialize)]
struct UndoReceipt {
    operation_id: OperationId,
    undone: bool,
}

#[derive(Deserialize, Serialize)]
struct RotationReceipt {
    operation_id: OperationId,
    status: OperationStatus,
    remote: RemoteProgress,
    backup_id: Option<BackupId>,
    error: Option<ContractError>,
}

struct Client {
    http: reqwest::Client,
    base: Url,
    token: Zeroizing<String>,
    instance: ServiceInstanceId,
}

impl Client {
    async fn bind(alias: &str) -> Result<Self> {
        let (url, token, scope) =
            agent2ssh::remote::get_daemon_with_scope(alias).map_err(|_| {
                Failure::new(
                    "daemon_unavailable",
                    "Could not resolve the selected daemon.",
                )
            })?;
        if scope.is_some() {
            return Err(Failure::contract(ContractError::AccessDenied));
        }
        let mut base =
            Url::parse(&url).map_err(|_| Failure::contract(ContractError::InvalidRequest))?;
        if !matches!(base.scheme(), "http" | "https")
            || !base.username().is_empty()
            || base.password().is_some()
            || base.query().is_some()
            || base.fragment().is_some()
        {
            return Err(Failure::contract(ContractError::InvalidRequest));
        }
        let base_path = format!("{}/", base.path().trim_end_matches('/'));
        base.set_path(&base_path);
        let token = Zeroizing::new(token.filter(|token| !token.is_empty()).ok_or_else(|| {
            Failure::new(
                "daemon_unavailable",
                "The selected daemon's administrator token is unavailable.",
            )
        })?);
        let http = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .connect_timeout(Duration::from_secs(5))
            .timeout(REQUEST_TIMEOUT)
            .build()
            .map_err(|_| Failure::daemon_unavailable())?;
        #[derive(Deserialize)]
        struct Health {
            #[serde(default)]
            capabilities: Vec<String>,
            instance_id: Option<ServiceInstanceId>,
        }
        let health = http
            .get(
                base.join("health")
                    .map_err(|_| Failure::invalid_response())?,
            )
            .timeout(Duration::from_secs(5))
            .send()
            .await
            .and_then(reqwest::Response::error_for_status)
            .map_err(|_| Failure::daemon_unavailable())?
            .json::<Health>()
            .await
            .map_err(|_| Failure::invalid_response())?;
        let instance = health
            .instance_id
            .filter(|_| health.capabilities.iter().any(|cap| cap == CAPABILITY))
            .ok_or_else(|| Failure::contract(ContractError::Unsupported))?;
        Ok(Self {
            http,
            base,
            token,
            instance,
        })
    }

    async fn config(&self) -> Result<ConfigView> {
        let config: ConfigView = self.get("/config").await?;
        self.check_target(&config.expected_target)?;
        Ok(config)
    }

    fn check_target(&self, target: &ExpectedTarget) -> Result<()> {
        target.validate().map_err(|_| Failure::invalid_response())?;
        if target.service_id != "local" || target.service_instance_id != self.instance {
            return Err(Failure::contract(ContractError::TargetChanged));
        }
        Ok(())
    }

    async fn configure(&self, options: Configure) -> Result<ConfigView> {
        let password = secret_env(options.password_env)?;
        let sync_password = secret_env(options.sync_password_env)?;
        #[derive(Serialize)]
        struct Update<'a> {
            enabled: bool,
            url: &'a str,
            username: &'a str,
            remote_path: &'a str,
            password: Option<&'a str>,
            sync_password: Option<&'a str>,
            clear_password: bool,
        }
        let body = Update {
            enabled: !options.disabled,
            url: &options.url,
            username: &options.username,
            remote_path: &options.remote_path,
            password: password.as_ref().map(|p| p.as_str()),
            sync_password: sync_password.as_ref().map(|p| p.as_str()),
            clear_password: options.clear_password,
        };
        let config: ConfigView = self.send(Method::PUT, "/config", Some(&body), None).await?;
        self.check_target(&config.expected_target)?;
        Ok(config)
    }

    async fn rotate(
        &self,
        operation_id: OperationId,
        password_env: Option<String>,
    ) -> Result<RotationReceipt> {
        #[derive(Serialize)]
        struct RotationRequest<'a> {
            expected_target: ExpectedTarget,
            operation_id: OperationId,
            #[serde(skip_serializing_if = "Option::is_none")]
            new_sync_password: Option<&'a str>,
        }
        let password = secret_env(password_env)?;
        let request = RotationRequest {
            expected_target: self.config().await?.expected_target,
            operation_id,
            new_sync_password: password.as_ref().map(|p| p.as_str()),
        };
        let receipt: RotationReceipt = self
            .send(Method::POST, "/rotate", Some(&request), Some(operation_id))
            .await?;
        if receipt.operation_id != operation_id {
            return Err(Failure::unknown(operation_id));
        }
        Ok(receipt)
    }

    async fn plan(
        &self,
        operation: Operation,
        selection: PlanSelection,
        download_id: Option<DownloadId>,
    ) -> Result<Plan> {
        let scope = if selection.scope.is_empty() {
            Scope::default()
        } else {
            Scope(selection.scope)
        };
        scope.validate().map_err(Failure::contract)?;
        let request = PlanRequest {
            operation,
            expected_target: self.config().await?.expected_target,
            dataset_id: selection.dataset_id,
            scope,
            download_id,
        };
        let plan: Plan = self
            .send(Method::POST, "/plan", Some(&request), None)
            .await?;
        if plan.expected_target != request.expected_target
            || plan.operation != operation
            || plan.scope != request.scope
            || request.dataset_id.is_some_and(|id| plan.dataset_id != id)
        {
            return Err(Failure::invalid_response());
        }
        plan.validate().map_err(|_| Failure::invalid_response())?;
        Ok(plan)
    }

    async fn download(&self, source: DownloadSource) -> Result<DownloadReceipt> {
        let expected_target = self.config().await?.expected_target;
        let mut request = json!({"expected_target": expected_target});
        match source {
            DownloadSource::Backup { id } => request["backup_id"] = json!(id),
            DownloadSource::LegacyDesktop {
                id,
                use_paired_source,
                accounts_file,
            } => {
                let accounts: BTreeMap<String, String> = read_optional_json(accounts_file)?;
                request["legacy_download_id"] = json!(id);
                request["use_paired_source"] = json!(use_paired_source);
                request["accounts"] = json!(accounts);
            }
            DownloadSource::LegacyCli { url } => request["legacy_cli_url"] = json!(url),
        }
        self.send(Method::POST, "/download", Some(&request), None)
            .await
    }

    async fn get<T: DeserializeOwned>(&self, path: &str) -> Result<T> {
        self.send(Method::GET, path, None::<&Value>, None).await
    }

    async fn send<T: DeserializeOwned>(
        &self,
        method: Method,
        path: &str,
        body: Option<&impl Serialize>,
        operation: Option<OperationId>,
    ) -> Result<T> {
        let endpoint = self
            .base
            .join(&format!("webdav/v2{path}"))
            .map_err(|_| Failure::invalid_response())?;
        let mut request = self
            .http
            .request(method, endpoint)
            .bearer_auth(self.token.as_str())
            .header(INSTANCE_HEADER, self.instance.as_uuid().to_string());
        if let Some(body) = body {
            request = request.json(body);
        }
        let uncertain = || {
            operation
                .map(Failure::unknown)
                .unwrap_or_else(Failure::invalid_response)
        };
        let response = request.send().await.map_err(|error| {
            if error.is_connect() {
                Failure::daemon_unavailable()
            } else {
                uncertain()
            }
        })?;
        let status = response.status();
        if status.is_success() {
            return response.json().await.map_err(|_| uncertain());
        }
        #[derive(Deserialize)]
        struct ReplyError {
            code: Option<String>,
        }
        let code = response
            .json::<ReplyError>()
            .await
            .ok()
            .and_then(|body| body.code);
        let failure = match (status, code.as_deref()) {
            (StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN, _) => Failure::contract(ContractError::AccessDenied),
            (StatusCode::CONFLICT, Some("remote_instance_changed")) => {
                Failure::new("remote_instance_changed", "The daemon restarted or the selected instance changed. Review the target before retrying.")
            }
            (_, Some(code)) => serde_json::from_value::<ContractError>(json!(code)).ok()
                .map(Failure::contract).unwrap_or_else(uncertain),
            (StatusCode::NOT_FOUND | StatusCode::METHOD_NOT_ALLOWED, _) => Failure::contract(ContractError::Unsupported),
            (StatusCode::BAD_REQUEST | StatusCode::UNPROCESSABLE_ENTITY, _) => Failure::contract(ContractError::InvalidRequest),
            _ => uncertain(),
        };
        Err(failure.with_operation(operation))
    }
}

fn secret_env(name: Option<String>) -> Result<Option<Zeroizing<String>>> {
    name.map(|name| {
        std::env::var(name)
            .ok()
            .filter(|value| !value.is_empty())
            .map(Zeroizing::new)
            .ok_or_else(|| {
                Failure::new(
                    "invalid_request",
                    "Set the selected password environment variable to a nonempty value.",
                )
            })
    })
    .transpose()
}

fn read_optional_json<T: Default + DeserializeOwned>(file: Option<PathBuf>) -> Result<T> {
    let Some(file) = file else {
        return Ok(T::default());
    };
    let invalid = || {
        Failure::new(
            "invalid_request",
            "Provide a valid JSON input file of at most 64 KiB.",
        )
    };
    let mut bytes = Vec::new();
    std::fs::File::open(file)
        .map_err(|_| invalid())?
        .take(MAX_INPUT_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| invalid())?;
    if bytes.len() as u64 > MAX_INPUT_BYTES {
        return Err(invalid());
    }
    serde_json::from_slice(&bytes).map_err(|_| invalid())
}

#[derive(Debug, thiserror::Error, Serialize)]
#[error("{message}")]
pub(super) struct Failure {
    code: String,
    message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) operation_id: Option<OperationId>,
}

impl Failure {
    pub(super) fn new(code: &str, message: impl Into<String>) -> Self {
        Self {
            code: code.to_owned(),
            message: message.into(),
            operation_id: None,
        }
    }

    fn contract(error: ContractError) -> Self {
        let code = json!(error);
        Self::new(
            code.as_str().expect("WebDAV contract error code"),
            error.to_string(),
        )
    }

    fn daemon_unavailable() -> Self {
        Self::new(
            "daemon_unavailable",
            "The selected daemon is unavailable. WebDAV V2 requires an online daemon.",
        )
    }

    fn invalid_response() -> Self {
        Self::new(
            "invalid_response",
            "The selected daemon returned an invalid WebDAV V2 response.",
        )
    }

    fn unknown(id: OperationId) -> Self {
        Self::contract(ContractError::OutcomeUnknown).with_operation(Some(id))
    }

    fn with_operation(mut self, operation: Option<OperationId>) -> Self {
        self.operation_id = operation;
        self
    }
}
