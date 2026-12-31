//! Service-scoped Rust boundaries. The observation inputs and internal binding
//! data have no wire decoding.

use super::contract::*;
use crate::privilege_contract::PrivilegeMethodV1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConnectionBinding {
    /// Stable, private storage identity within this service configuration.
    pub connection_id: String,
    /// Opaque public handle for the current binding generation.
    pub binding: String,
}

pub trait BindingResolver: Send + Sync {
    fn resolve_binding(&self, host: &str) -> HostContextResult<ConnectionBinding>;

    fn resolve_bound(
        &self,
        host: &str,
        expected_binding: &str,
    ) -> HostContextResult<ConnectionBinding>;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProfileWriteTarget {
    pub connection: ConnectionBinding,
    pub expected_revision: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SudoObservation {
    Allowed,
    HostWideDenied,
    AuthenticationRequired,
    Inconclusive,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FirstConnectionObservation {
    pub target: ProfileWriteTarget,
    pub effective_uid: Option<u32>,
    pub sudo: SudoObservation,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ManagedPrivilegeOutcome {
    TargetConfirmedAndBusinessStarted,
    HostWideDenied,
    Inconclusive,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ManagedPrivilegeResult {
    pub target: ProfileWriteTarget,
    pub method: PrivilegeMethodV1,
    pub outcome: ManagedPrivilegeOutcome,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProfileChange {
    Manual(PrivilegePatch),
    FirstObservation {
        effective_uid: Option<u32>,
        sudo: SudoObservation,
    },
    ManagedResult {
        method: PrivilegeMethodV1,
        outcome: ManagedPrivilegeOutcome,
    },
}

/// The authenticated service subject. It is supplied by the service and never
/// from a field in a context or memory request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WriteSubject(pub String);

pub trait ProfileStore: Send + Sync {
    fn read_profile(
        &self,
        connection: &ConnectionBinding,
    ) -> HostContextResult<HostProfileSnapshot>;

    /// Rechecks the binding and expected revision in the storage transaction.
    fn merge_profile(
        &self,
        target: &ProfileWriteTarget,
        change: ProfileChange,
    ) -> HostContextResult<HostProfileSnapshot>;

    /// Commits the manual merge and receipt together. The implementation uses
    /// the same merge rules as `merge_profile` within the write transaction.
    fn patch_profile(
        &self,
        subject: &WriteSubject,
        connection: &ConnectionBinding,
        request: &HostProfilePatchRequest,
    ) -> HostContextResult<HostProfilePatchResponse>;
}

pub trait HostContextEvents: Send + Sync {
    fn observe_first_connection(&self, event: FirstConnectionObservation) -> HostContextResult<()>;

    fn record_managed_result(&self, event: ManagedPrivilegeResult) -> HostContextResult<()>;
}

pub trait MemoryStore: Send + Sync {
    fn memory_summary(
        &self,
        connection: &ConnectionBinding,
    ) -> HostContextResult<HostMemorySummary>;

    fn search_memory(
        &self,
        connection: &ConnectionBinding,
        request: &MemorySearchRequest,
    ) -> HostContextResult<MemorySearchResponse>;

    fn read_memory(
        &self,
        connection: &ConnectionBinding,
        request: &MemoryReadRequest,
    ) -> HostContextResult<MemoryEntry>;

    /// Rechecks the binding and commits the conditional write and receipt together.
    fn write_memory(
        &self,
        subject: &WriteSubject,
        connection: &ConnectionBinding,
        request: &HostMemoryWriteRequest,
    ) -> HostContextResult<MemoryWriteReceipt>;

    fn memory_history(
        &self,
        connection: &ConnectionBinding,
        request: &MemoryHistoryRequest,
    ) -> HostContextResult<MemoryHistoryResponse>;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MemoryPinChange {
    pub entry_id: String,
    pub expected_revision: String,
    pub request_id: String,
    pub pinned: bool,
}

/// Separate from the Harness write port. Call through the existing human
/// management boundary after checking authorization.
pub trait MemoryManagement: Send + Sync {
    fn set_memory_pin(
        &self,
        subject: &WriteSubject,
        connection: &ConnectionBinding,
        change: &MemoryPinChange,
    ) -> HostContextResult<MemoryWriteReceipt>;
}

pub trait ReceiptStore: Send + Sync {
    /// Read-only lookup after visibility checks. Records must still match this
    /// binding; a new binding never reveals receipts from an older one.
    fn lookup_receipt(
        &self,
        subject: &WriteSubject,
        connection: &ConnectionBinding,
        request: &ReceiptLookupRequest,
    ) -> HostContextResult<WriteReceipt>;
}

/// Transport-independent operations for a single explicitly selected service.
/// The caller can substitute a fake without making HTTP or SSH requests.
pub trait HostContextClient: Send + Sync {
    fn summaries(&self, request: &HostSummariesRequest)
        -> HostContextResult<HostSummariesResponse>;

    fn host_info(&self, request: &HostInfoRequest) -> HostContextResult<HostInfoResponse>;

    fn patch_profile(
        &self,
        request: &HostProfilePatchRequest,
    ) -> HostContextResult<HostProfilePatchResponse>;

    fn search_memory(
        &self,
        request: &MemorySearchRequest,
    ) -> HostContextResult<MemorySearchResponse>;

    fn read_memory(&self, request: &MemoryReadRequest) -> HostContextResult<MemoryEntry>;

    fn write_memory(
        &self,
        request: &HostMemoryWriteRequest,
    ) -> HostContextResult<MemoryWriteReceipt>;

    fn memory_history(
        &self,
        request: &MemoryHistoryRequest,
    ) -> HostContextResult<MemoryHistoryResponse>;

    fn lookup_receipt(&self, request: &ReceiptLookupRequest) -> HostContextResult<WriteReceipt>;
}

/// The G1 placeholder always fails with `unsupported`. It advertises no capability.
#[derive(Debug, Default)]
pub struct UnsupportedHostContext;

fn unsupported<T>() -> HostContextResult<T> {
    Err(HostContextErrorCode::Unsupported.into())
}

impl BindingResolver for UnsupportedHostContext {
    fn resolve_binding(&self, _: &str) -> HostContextResult<ConnectionBinding> {
        unsupported()
    }

    fn resolve_bound(&self, _: &str, _: &str) -> HostContextResult<ConnectionBinding> {
        unsupported()
    }
}

impl ProfileStore for UnsupportedHostContext {
    fn read_profile(&self, _: &ConnectionBinding) -> HostContextResult<HostProfileSnapshot> {
        unsupported()
    }

    fn merge_profile(
        &self,
        _: &ProfileWriteTarget,
        _: ProfileChange,
    ) -> HostContextResult<HostProfileSnapshot> {
        unsupported()
    }

    fn patch_profile(
        &self,
        _: &WriteSubject,
        _: &ConnectionBinding,
        _: &HostProfilePatchRequest,
    ) -> HostContextResult<HostProfilePatchResponse> {
        unsupported()
    }
}

impl HostContextEvents for UnsupportedHostContext {
    fn observe_first_connection(&self, _: FirstConnectionObservation) -> HostContextResult<()> {
        unsupported()
    }

    fn record_managed_result(&self, _: ManagedPrivilegeResult) -> HostContextResult<()> {
        unsupported()
    }
}

impl MemoryStore for UnsupportedHostContext {
    fn memory_summary(&self, _: &ConnectionBinding) -> HostContextResult<HostMemorySummary> {
        unsupported()
    }

    fn search_memory(
        &self,
        _: &ConnectionBinding,
        _: &MemorySearchRequest,
    ) -> HostContextResult<MemorySearchResponse> {
        unsupported()
    }

    fn read_memory(
        &self,
        _: &ConnectionBinding,
        _: &MemoryReadRequest,
    ) -> HostContextResult<MemoryEntry> {
        unsupported()
    }

    fn write_memory(
        &self,
        _: &WriteSubject,
        _: &ConnectionBinding,
        _: &HostMemoryWriteRequest,
    ) -> HostContextResult<MemoryWriteReceipt> {
        unsupported()
    }

    fn memory_history(
        &self,
        _: &ConnectionBinding,
        _: &MemoryHistoryRequest,
    ) -> HostContextResult<MemoryHistoryResponse> {
        unsupported()
    }
}

impl MemoryManagement for UnsupportedHostContext {
    fn set_memory_pin(
        &self,
        _: &WriteSubject,
        _: &ConnectionBinding,
        _: &MemoryPinChange,
    ) -> HostContextResult<MemoryWriteReceipt> {
        unsupported()
    }
}

impl ReceiptStore for UnsupportedHostContext {
    fn lookup_receipt(
        &self,
        _: &WriteSubject,
        _: &ConnectionBinding,
        _: &ReceiptLookupRequest,
    ) -> HostContextResult<WriteReceipt> {
        unsupported()
    }
}

impl HostContextClient for UnsupportedHostContext {
    fn summaries(&self, _: &HostSummariesRequest) -> HostContextResult<HostSummariesResponse> {
        unsupported()
    }

    fn host_info(&self, _: &HostInfoRequest) -> HostContextResult<HostInfoResponse> {
        unsupported()
    }

    fn patch_profile(
        &self,
        _: &HostProfilePatchRequest,
    ) -> HostContextResult<HostProfilePatchResponse> {
        unsupported()
    }

    fn search_memory(&self, _: &MemorySearchRequest) -> HostContextResult<MemorySearchResponse> {
        unsupported()
    }

    fn read_memory(&self, _: &MemoryReadRequest) -> HostContextResult<MemoryEntry> {
        unsupported()
    }

    fn write_memory(&self, _: &HostMemoryWriteRequest) -> HostContextResult<MemoryWriteReceipt> {
        unsupported()
    }

    fn memory_history(&self, _: &MemoryHistoryRequest) -> HostContextResult<MemoryHistoryResponse> {
        unsupported()
    }

    fn lookup_receipt(&self, _: &ReceiptLookupRequest) -> HostContextResult<WriteReceipt> {
        unsupported()
    }
}
