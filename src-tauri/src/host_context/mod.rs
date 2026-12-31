//! Connection profile and shared memory v1.
//!
//! The wire payloads, route table and fixture are common to CLI, MCP, Swift and
//! C#. G1 registers no route or tool and advertises no capability. Wire samples
//! live in `src-tauri/tests/fixtures/host-context-v1.json`.
//!
//! ## Discovery and reads
//!
//! - Advertise `hosts.context.v1` and `hosts.memory.v1` independently when their
//!   paths are wired. The summaries and host info routes need either capability.
//!   Receipt lookup needs the capability for the requested write operation.
//! - Keep existing host-list fields and filtering. After filtering, issue one
//!   batch per page and attach optional `profile` and `memory` extensions to rows.
//!   Each component has a value, an explicit error in its corresponding
//!   `profile_error` or `memory_error` field, or both fields absent for a missing
//!   capability. A read failure stays visible. `unknown` is a profile value, and
//!   `{"count":0}` means a successful read with no visible active entries.
//! - Resolve the explicitly selected service and apply current host visibility
//!   and operation permission before returning values, errors, counts, history,
//!   search matches or receipts. Use a generic invisible result for hidden
//!   aliases and entries. Clients do not fall back to a different service or
//!   to local private storage. Old services still support the ordinary list.
//! - Successful daemon bodies use the response DTO directly. Errors use
//!   `{"error":{"code":"..."}}`, with a visible current revision on revision
//!   conflict when available. MCP uses the same bodies in structured content
//!   and flags failures as errors. CLI exposes the same bodies under `--json`.
//!
//! ## Connection bindings and profile changes
//!
//! - The resolver belongs to a single service configuration. A stable private ID
//!   identifies stored content. The public binding token identifies the current
//!   lifecycle generation and may change independently. Validate both inside
//!   the storage transaction. Only a legal host save or controlled migration can
//!   assign an ID. Ordinary reads never migrate or reconnect.
//! - Renaming and changing login credentials preserve the binding. Changing the
//!   account, address or port, recreating an alias, and copying or importing
//!   another config create new identities. Route or host-trust changes invalidate
//!   the old generation and can suspend association until confirmed. Rollback or
//!   legacy writes must not revive obsolete bindings. Reads distinguish
//!   `unbound` and `binding_suspended`. Writes with stale handles get
//!   `binding_conflict` after visibility checks.
//! - Manual profile patches accept only sudo and su. Omission preserves the
//!   value, an explicit `unknown` resets it, and null and empty patches fail.
//!   The expected revision guards the entire profile. A same-value patch keeps
//!   the revision. Profile revisions are opaque concurrency tokens.
//! - First observations fill unknown fields only. An effective UID confirms the
//!   login identity. A normalized sudo result may confirm availability or a
//!   host-wide denial. Credential challenges and ambiguous observations leave
//!   state alone. There is no su input for this event.
//! - Managed results change only the method that ran. Confirmed target identity
//!   with the business operation started is availability, regardless of the
//!   business exit code. Only a confirmed host-wide denial can establish
//!   unavailability. Approval decisions, authentication errors, cancellation,
//!   timeouts and ambiguous execution outcomes leave state alone. Both internal
//!   event types carry the binding and revision captured before the operation.
//!   Repeated, late or failed updates do not change execution results.
//! - Context writes are metadata operations. They issue no SSH commands and
//!   cannot edit host settings, credentials, policy or actual authorization.
//!
//! ## Memory, pagination and receipt lookup
//!
//! - Scope is `connection` in v1. Create allocates an entry ID. Replace sends
//!   the complete new title, body, category and tags for that entry. Omitted
//!   category and tags clear those fields on replace. Archive hides the entry
//!   from ordinary search. Restore selects an earlier content revision and
//!   creates a new active revision. Each entry has its own concurrency token.
//!   A fixed entry can only be unfixed through the human management boundary.
//! - An empty search query lists entries in scope. Filters apply to visible
//!   entries before matching title and body. Search and history use opaque
//!   cursors scoped to the subject, binding and request filters. The default
//!   page size is 10, maximum 50. Summaries contain at most 240 Unicode scalar
//!   values. Markdown bodies are limited to 32 KiB measured in UTF-8 bytes.
//!   Over-limit bodies are rejected. History lists summaries newest first,
//!   and a historical read selects one version explicitly.
//! - Durable receipt keys are scoped to service, authenticated subject, operation
//!   and request ID. Save a canonical request digest, binding association,
//!   outcome and resulting revision, plus the entry ID for a memory write.
//!   Commit the result and receipt together. After checking permission and the
//!   binding, an exact replay returns the original receipt before comparing the
//!   resource revision. Reuse of the same ID with different content returns
//!   `request_id_conflict`. Profile receipts include no previous or current
//!   privilege values. A direct profile patch may also return the current
//!   snapshot, whose revision can be newer than the receipt on replay.
//! - After a lost write response, look up the original receipt read-only.
//!   `ssh_host_info` and `host info` accept the pair `request_id` and
//!   `operation` for that mode; supplying just one is invalid. Dispatch that
//!   pair and `host` to `POST /host-context/receipts/lookup`. Ordinary host
//!   info still uses `POST /host-context/get`. The lookup body contains only
//!   the receipt. A missing or uncertain result returns `result_unknown`.
//!   Clients do not automatically replay an uncertain write.

pub mod contract;
pub mod ports;
pub mod routes;

pub use contract::*;
pub use ports::*;
pub mod profile;
pub mod observe;
pub mod identity;
pub mod memory;
