//! Transport-independent boundary for a single selected WebDAV service.
//!
//! The local service binds each plan to its target and subject. Construct
//! the service in the caller's authorized configuration and subject scope;
//! neither an operation ID nor a plan ID is an authorization grant.

pub mod catalog;
#[cfg(feature = "daemon")]
pub mod changes;
pub mod conflict;
pub mod contract;
pub(crate) mod coordinator;
pub(crate) mod definition_removals;
pub mod downloads;
pub(crate) mod local;
pub(crate) mod operations;
mod projection;
pub(crate) mod removals;
mod restore;
pub(crate) mod state;
pub mod transaction;
// Decrypted materials stay behind the authorized service boundary.
pub(crate) mod credentials;
pub(crate) mod envelope;
pub mod history;
pub mod identity;
pub(crate) mod managed_keys;
pub mod merge;
pub mod remote;
pub mod settings;
mod transport;

#[cfg(test)]
mod interop;

use std::future::Future;

use contract::{
    ApplyRequest, CommitReceipt, ContractError, OperationId, Plan, PlanRequest, Status,
};

/// Each operation runs against the same service and target as its preview.
/// Implementations must recheck the binding before applying a plan. After
/// an ambiguous write, query the original operation instead of resubmitting.
pub trait DatasetService: Send + Sync {
    fn plan(
        &self,
        request: PlanRequest,
    ) -> impl Future<Output = Result<Plan, ContractError>> + Send;

    fn apply(
        &self,
        request: ApplyRequest,
    ) -> impl Future<Output = Result<CommitReceipt, ContractError>> + Send;

    fn operation(
        &self,
        id: OperationId,
    ) -> impl Future<Output = Result<CommitReceipt, ContractError>> + Send;

    fn backups(&self) -> impl Future<Output = Result<history::BackupList, ContractError>> + Send {
        async { Err(ContractError::Unsupported) }
    }

    fn undo(
        &self,
        _request: history::UndoRequest,
    ) -> impl Future<Output = Result<history::UndoReceipt, ContractError>> + Send {
        async { Err(ContractError::Unsupported) }
    }

    fn status(&self) -> impl Future<Output = Result<Status, ContractError>> + Send;
}

/// Test double for an older or unwired service. No network or local state.
pub struct UnsupportedDatasetService;

impl DatasetService for UnsupportedDatasetService {
    async fn plan(&self, _: PlanRequest) -> Result<Plan, ContractError> {
        Err(ContractError::Unsupported)
    }

    async fn apply(&self, _: ApplyRequest) -> Result<CommitReceipt, ContractError> {
        Err(ContractError::Unsupported)
    }

    async fn operation(&self, _: OperationId) -> Result<CommitReceipt, ContractError> {
        Err(ContractError::Unsupported)
    }

    async fn status(&self) -> Result<Status, ContractError> {
        Err(ContractError::Unsupported)
    }
}

#[cfg(test)]
mod tests {
    use super::contract::*;
    use super::{DatasetService, UnsupportedDatasetService};

    // Use valid inputs: a parsing failure must not stand in for checking
    // that a service without V2 cannot plan, apply, or report a success.
    #[tokio::test]
    async fn unwired_service_rejects_every_operation() {
        let service = UnsupportedDatasetService;
        let request = PlanRequest {
            operation: Operation::Join,
            expected_target: ExpectedTarget {
                service_id: "local".into(),
                service_instance_id: ServiceInstanceId::new(),
                url: "https://example.invalid/".into(),
                username: String::new(),
                remote_path: format!("dataset-v2/test/{HEAD_FILENAME}"),
                enabled: true,
            },
            dataset_id: None,
            scope: Scope::default(),
            download_id: None,
        };
        request.validate().unwrap();
        let apply = ApplyRequest {
            plan_id: PlanId::new(),
            operation_id: OperationId::new(),
            confirmed_scope: request.scope.clone(),
            decisions: vec![],
        };
        apply.validate().unwrap();
        let id = apply.operation_id;
        assert_eq!(service.plan(request).await, Err(ContractError::Unsupported));
        assert_eq!(service.apply(apply).await, Err(ContractError::Unsupported));
        assert_eq!(service.operation(id).await, Err(ContractError::Unsupported));
        assert_eq!(service.status().await, Err(ContractError::Unsupported));
    }
}
