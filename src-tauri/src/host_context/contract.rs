//! Version 1 wire payloads shared by daemon, CLI, MCP and native clients.

use serde::{Deserialize, Deserializer, Serialize};

pub const VERSION: u32 = 1;
pub const DEFAULT_PAGE_LIMIT: u16 = 10;
pub const MAX_PAGE_LIMIT: u16 = 50;
pub const MAX_SUMMARY_CHARS: usize = 240;
pub const MAX_BODY_BYTES: usize = 32 * 1024;

/// An optional write field may be omitted. An explicit JSON null is invalid.
fn optional_value<'de, D, T>(deserializer: D) -> Result<Option<T>, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    T::deserialize(deserializer).map(Some)
}

fn default_page_limit() -> u16 {
    DEFAULT_PAGE_LIMIT
}

#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LoginIdentity {
    Root,
    User,
    #[default]
    Unknown,
}

#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum PrivilegeState {
    Available,
    Unavailable,
    #[default]
    Unknown,
}

#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostProfileSummary {
    pub identity: LoginIdentity,
    pub sudo: PrivilegeState,
    pub su: PrivilegeState,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct SystemSummary {
    pub name: String,
    pub version: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostProfileSnapshot {
    pub revision: String,
    pub identity: LoginIdentity,
    pub sudo: PrivilegeState,
    pub su: PrivilegeState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub system: Option<SystemSummary>,
}

#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostMemorySummary {
    pub count: u64,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostSummariesRequest {
    /// Aliases selected by the existing host list filters and visibility rules.
    pub hosts: Vec<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostSummary {
    pub host: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile: Option<HostProfileSummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub memory: Option<HostMemorySummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile_error: Option<HostContextError>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub memory_error: Option<HostContextError>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostSummariesResponse {
    pub hosts: Vec<HostSummary>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostInfoRequest {
    pub host: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostInfoResponse {
    pub host: String,
    pub binding: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile: Option<HostProfileSnapshot>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub memory: Option<HostMemorySummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile_error: Option<HostContextError>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub memory_error: Option<HostContextError>,
}

#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct PrivilegePatch {
    #[serde(
        default,
        deserialize_with = "optional_value",
        skip_serializing_if = "Option::is_none"
    )]
    pub sudo: Option<PrivilegeState>,
    #[serde(
        default,
        deserialize_with = "optional_value",
        skip_serializing_if = "Option::is_none"
    )]
    pub su: Option<PrivilegeState>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostProfilePatchRequest {
    pub host: String,
    pub binding: String,
    pub expected_revision: String,
    pub request_id: String,
    pub patch: PrivilegePatch,
}

impl HostProfilePatchRequest {
    pub fn validate(&self) -> HostContextResult<()> {
        require_values(&[
            &self.host,
            &self.binding,
            &self.expected_revision,
            &self.request_id,
        ])?;
        if self.patch == PrivilegePatch::default() {
            return Err(HostContextErrorCode::InvalidRequest.into());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum MemoryScope {
    Connection,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct MemorySearchRequest {
    pub host: String,
    pub binding: String,
    pub scope: MemoryScope,
    #[serde(default)]
    pub query: String,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub include_archived: bool,
    #[serde(default = "default_page_limit")]
    pub limit: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
}

impl MemorySearchRequest {
    pub fn validate(&self) -> HostContextResult<()> {
        require_values(&[&self.host, &self.binding])?;
        validate_page_limit(self.limit)
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct MemoryEntrySummary {
    pub entry_id: String,
    pub revision: String,
    pub title: String,
    pub summary: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub category: Option<String>,
    pub tags: Vec<String>,
    pub pinned: bool,
    pub archived: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct MemorySearchResponse {
    pub entries: Vec<MemoryEntrySummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct MemoryReadRequest {
    pub host: String,
    pub binding: String,
    pub scope: MemoryScope,
    pub entry_id: String,
    /// Omit to read the current revision. A historical revision takes the same
    /// visibility and history authorization checks as the history route.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub revision: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct MemoryEntry {
    pub entry_id: String,
    pub revision: String,
    pub title: String,
    pub body: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub category: Option<String>,
    pub tags: Vec<String>,
    pub pinned: bool,
    pub archived: bool,
}

/// Internally tagged on the wire. Each action has its own allowed fields.
#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum HostMemoryWriteRequest {
    Create {
        host: String,
        binding: String,
        scope: MemoryScope,
        request_id: String,
        title: String,
        body: String,
        #[serde(
            default,
            deserialize_with = "optional_value",
            skip_serializing_if = "Option::is_none"
        )]
        category: Option<String>,
        #[serde(default)]
        tags: Vec<String>,
    },
    Replace {
        host: String,
        binding: String,
        scope: MemoryScope,
        request_id: String,
        entry_id: String,
        expected_revision: String,
        title: String,
        body: String,
        #[serde(
            default,
            deserialize_with = "optional_value",
            skip_serializing_if = "Option::is_none"
        )]
        category: Option<String>,
        #[serde(default)]
        tags: Vec<String>,
    },
    Archive {
        host: String,
        binding: String,
        scope: MemoryScope,
        request_id: String,
        entry_id: String,
        expected_revision: String,
    },
    Restore {
        host: String,
        binding: String,
        scope: MemoryScope,
        request_id: String,
        entry_id: String,
        expected_revision: String,
        restore_revision: String,
    },
}

impl HostMemoryWriteRequest {
    pub fn host(&self) -> &str {
        match self {
            Self::Create { host, .. }
            | Self::Replace { host, .. }
            | Self::Archive { host, .. }
            | Self::Restore { host, .. } => host,
        }
    }

    pub fn binding(&self) -> &str {
        match self {
            Self::Create { binding, .. }
            | Self::Replace { binding, .. }
            | Self::Archive { binding, .. }
            | Self::Restore { binding, .. } => binding,
        }
    }

    pub fn request_id(&self) -> &str {
        match self {
            Self::Create { request_id, .. }
            | Self::Replace { request_id, .. }
            | Self::Archive { request_id, .. }
            | Self::Restore { request_id, .. } => request_id,
        }
    }

    pub fn validate(&self) -> HostContextResult<()> {
        require_values(&[self.host(), self.binding(), self.request_id()])?;
        match self {
            Self::Create { title, body, .. } => validate_body(title, body),
            Self::Replace {
                entry_id,
                expected_revision,
                title,
                body,
                ..
            } => {
                require_values(&[entry_id, expected_revision])?;
                validate_body(title, body)
            }
            Self::Archive {
                entry_id,
                expected_revision,
                ..
            } => require_values(&[entry_id, expected_revision]),
            Self::Restore {
                entry_id,
                expected_revision,
                restore_revision,
                ..
            } => require_values(&[entry_id, expected_revision, restore_revision]),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct MemoryHistoryRequest {
    pub host: String,
    pub binding: String,
    pub scope: MemoryScope,
    pub entry_id: String,
    #[serde(default = "default_page_limit")]
    pub limit: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
}

impl MemoryHistoryRequest {
    pub fn validate(&self) -> HostContextResult<()> {
        require_values(&[&self.host, &self.binding, &self.entry_id])?;
        validate_page_limit(self.limit)
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct MemoryHistoryResponse {
    pub entry_id: String,
    pub revisions: Vec<MemoryEntrySummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum WriteOperation {
    ProfilePatch,
    MemoryWrite,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum WriteOutcome {
    Applied,
    Unchanged,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ProfilePatchOperation {
    ProfilePatch,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum MemoryWriteOperation {
    MemoryWrite,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct ProfilePatchReceipt {
    pub operation: ProfilePatchOperation,
    pub request_id: String,
    pub outcome: WriteOutcome,
    pub revision: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct MemoryWriteReceipt {
    pub operation: MemoryWriteOperation,
    pub request_id: String,
    pub outcome: WriteOutcome,
    pub revision: String,
    pub entry_id: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(untagged)]
pub enum WriteReceipt {
    ProfilePatch(ProfilePatchReceipt),
    MemoryWrite(MemoryWriteReceipt),
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostProfilePatchResponse {
    /// Current snapshot. On replay its revision may differ from the receipt.
    pub profile: HostProfileSnapshot,
    pub receipt: ProfilePatchReceipt,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct ReceiptLookupRequest {
    pub host: String,
    pub operation: WriteOperation,
    pub request_id: String,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum HostContextErrorCode {
    Unsupported,
    InvalidRequest,
    LimitExceeded,
    Forbidden,
    NotFound,
    Unbound,
    BindingSuspended,
    BindingConflict,
    RevisionConflict,
    PinnedEntry,
    RequestIdConflict,
    ResultUnknown,
    DataUnavailable,
}

impl HostContextErrorCode {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Unsupported => "unsupported",
            Self::InvalidRequest => "invalid_request",
            Self::LimitExceeded => "limit_exceeded",
            Self::Forbidden => "forbidden",
            Self::NotFound => "not_found",
            Self::Unbound => "unbound",
            Self::BindingSuspended => "binding_suspended",
            Self::BindingConflict => "binding_conflict",
            Self::RevisionConflict => "revision_conflict",
            Self::PinnedEntry => "pinned_entry",
            Self::RequestIdConflict => "request_id_conflict",
            Self::ResultUnknown => "result_unknown",
            Self::DataUnavailable => "data_unavailable",
        }
    }

    pub const fn http_status(self) -> u16 {
        match self {
            Self::Unsupported => 501,
            Self::InvalidRequest => 400,
            Self::LimitExceeded => 413,
            Self::Forbidden => 403,
            Self::NotFound => 404,
            Self::Unbound
            | Self::BindingSuspended
            | Self::BindingConflict
            | Self::RevisionConflict
            | Self::PinnedEntry
            | Self::RequestIdConflict
            | Self::ResultUnknown => 409,
            Self::DataUnavailable => 503,
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostContextError {
    pub code: HostContextErrorCode,
    /// Only populated for a revision conflict on a resource the caller can read.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub current_revision: Option<String>,
}

impl From<HostContextErrorCode> for HostContextError {
    fn from(code: HostContextErrorCode) -> Self {
        Self {
            code,
            current_revision: None,
        }
    }
}

impl std::fmt::Display for HostContextError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.code.as_str())
    }
}

impl std::error::Error for HostContextError {}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostContextFailure {
    pub error: HostContextError,
}

pub type HostContextResult<T> = Result<T, HostContextError>;

fn require_values(values: &[&str]) -> HostContextResult<()> {
    if values.iter().any(|value| value.trim().is_empty()) {
        return Err(HostContextErrorCode::InvalidRequest.into());
    }
    Ok(())
}

fn validate_page_limit(limit: u16) -> HostContextResult<()> {
    if !(1..=MAX_PAGE_LIMIT).contains(&limit) {
        return Err(HostContextErrorCode::InvalidRequest.into());
    }
    Ok(())
}

fn validate_body(title: &str, body: &str) -> HostContextResult<()> {
    require_values(&[title])?;
    if body.len() > MAX_BODY_BYTES {
        return Err(HostContextErrorCode::LimitExceeded.into());
    }
    Ok(())
}
