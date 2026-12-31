use super::{
    host_privileges::LocalManagement, remote_workflow, AuthContext, ErrorBody, APPROVAL_INSTANCE,
};
use agent2ssh::{
    desktop_webdav::{self, DatasetConfigUpdate, DatasetConfigView},
    webdav_v2::{
        contract::{
            ApplyRequest, CommitReceipt, ContractError, OperationId, Plan, PlanRequest,
            ServiceInstanceId, Status,
        },
        downloads::{self, DownloadRequest, DownloadResult},
        DatasetService,
    },
};
use axum::{
    extract::{rejection::JsonRejection, Path},
    http::{HeaderMap, StatusCode},
    Extension, Json,
};
use uuid::Uuid;

type Failure = (StatusCode, Json<ErrorBody>);
type Reply<T> = Result<Json<T>, Failure>;
const SERVICE_ID: &str = "local";
pub(super) use agent2ssh::webdav_v2::contract::CAPABILITY;

fn failure(error: ContractError) -> Failure {
    use ContractError::*;
    let status = match error {
        InvalidRequest => StatusCode::BAD_REQUEST,
        AccessDenied => StatusCode::FORBIDDEN,
        OperationNotFound => StatusCode::NOT_FOUND,
        AuthenticationFailed | InvalidPackage => StatusCode::UNPROCESSABLE_ENTITY,
        PackageTooLarge => StatusCode::PAYLOAD_TOO_LARGE,
        Locked => StatusCode::LOCKED,
        Unsupported
        | UnsupportedSchema
        | UnsupportedFeature
        | MigrationRequired
        | ConditionalWriteUnsupported
        | NeedsCredentials => StatusCode::PRECONDITION_FAILED,
        TargetChanged | RemoteMissing | RemoteChanged | PlanExpired | PlanStale
        | OperationIdReused => StatusCode::CONFLICT,
        Unreachable | OutcomeUnknown => StatusCode::BAD_GATEWAY,
        LocalRecoveryRequired => StatusCode::INTERNAL_SERVER_ERROR,
    };
    let code = serde_json::json!(error);
    (
        status,
        Json(ErrorBody::coded(
            code.as_str().expect("WebDAV contract code"),
            error.to_string(),
        )),
    )
}

fn request<T>(body: Result<Json<T>, JsonRejection>) -> Result<T, Failure> {
    // JSON extraction errors may quote input values, including credentials.
    body.map(|Json(value)| value)
        .map_err(|_| failure(ContractError::InvalidRequest))
}

fn authorize(auth: &AuthContext, headers: &HeaderMap) -> Result<ServiceInstanceId, Failure> {
    if auth.scope.is_some() {
        return Err(failure(ContractError::AccessDenied));
    }
    remote_workflow::service_management::require_bound_admin(auth, headers)?;
    ServiceInstanceId::try_from(*APPROVAL_INSTANCE).map_err(failure)
}

fn service(auth: &AuthContext, headers: &HeaderMap) -> Result<impl DatasetService, Failure> {
    let instance = authorize(auth, headers)?;
    desktop_webdav::dataset_service(SERVICE_ID.to_owned(), instance, hex::encode(auth.principal))
        .map_err(failure)
}

pub(super) async fn plan(
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<PlanRequest>, JsonRejection>,
) -> Reply<Plan> {
    service(&auth, &headers)?
        .plan(request(body)?)
        .await
        .map(Json)
        .map_err(failure)
}

pub(super) async fn apply(
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<ApplyRequest>, JsonRejection>,
) -> Reply<CommitReceipt> {
    service(&auth, &headers)?
        .apply(request(body)?)
        .await
        .map(Json)
        .map_err(failure)
}

pub(super) async fn operation(
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Reply<CommitReceipt> {
    let service = service(&auth, &headers)?;
    let id = Uuid::parse_str(&id).map_err(|_| failure(ContractError::InvalidRequest))?;
    let id = OperationId::try_from(id).map_err(failure)?;
    service.operation(id).await.map(Json).map_err(failure)
}

pub(super) async fn status(
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
) -> Reply<Status> {
    service(&auth, &headers)?
        .status()
        .await
        .map(Json)
        .map_err(failure)
}

pub(super) async fn config(
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
) -> Reply<DatasetConfigView> {
    let instance = authorize(&auth, &headers)?;
    desktop_webdav::dataset_config_view(SERVICE_ID, instance)
        .map(Json)
        .map_err(failure)
}

pub(super) async fn save_config(
    Extension(auth): Extension<AuthContext>,
    Extension(local): Extension<LocalManagement>,
    headers: HeaderMap,
    body: Result<Json<DatasetConfigUpdate>, JsonRejection>,
) -> Reply<DatasetConfigView> {
    let instance = authorize(&auth, &headers)?;
    if !local.0 {
        return Err(failure(ContractError::AccessDenied));
    }
    desktop_webdav::save_dataset_config(SERVICE_ID, instance, request(body)?)
        .await
        .map(Json)
        .map_err(failure)
}

pub(super) async fn download(
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<DownloadRequest>, JsonRejection>,
) -> Reply<DownloadResult> {
    let instance = authorize(&auth, &headers)?;
    downloads::download(
        SERVICE_ID,
        instance,
        &hex::encode(auth.principal),
        request(body)?,
    )
    .await
    .map(Json)
    .map_err(failure)
}
