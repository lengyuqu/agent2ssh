# WebDAV V2 protocol

WDV-01 freezes the G1 contract at baseline `c127ab0c7c26da000bdf82920995664156116e5b`. [contract.rs](../../src-tauri/src/webdav_v2/contract.rs) defines the Rust types, wire names and structural validators. Object adapters follow the [object catalog](objects.md). Local publication follows the [storage contract](storage.md). G3 connects the daemon to the selected service, WebDAV transport and local transaction. Native and CLI clients must check the selected daemon's capability before using these routes.

## Target and package

A V2 target is an explicitly confirmed collection with this layout relative to the saved WebDAV base URL.

| Object | Location | Purpose |
| --- | --- | --- |
| Sync head | `agent2ssh/dataset-v2/<collection>/head.a2ssh-v2` | One encrypted current dataset. The prefix before `dataset-v2` can be chosen per deployment. |
| Point-in-time backup | `<same collection>/backups/<backup-id>.a2ssh-v2` | Immutable encrypted snapshot, addressed by an independent ID. Creating a backup leaves the head and common baseline intact. |
| Transport probe | A fresh, disposable object in the same collection | Check conditional create and stale condition rejection without touching the head or a backup. |

Save a canonical base URL ending in a slash with no user information, query or fragment. The relative head path contains safe ASCII segments, a dedicated `dataset-v2` component and the frozen filename. The service must also ensure the resolved V2 target is distinct from both configured V1 targets and keep the V1 settings separate. Explicit migration checks the chosen destinations before transmitting. Credentials live in the executing service's vault. Its saved WebDAV login password, sync encryption passphrase and local vault unlock each serve a different role.

V2 wire magic is the exact ASCII prefix `AGENT2SSH_ENCRYPTED_DATASET_V2`. WDV-05 reuses the primitives and parameters of the existing backup encryption, with the V2 magic authenticated as associated data. The layout is magic, 16-byte salt, 12-byte nonce, ciphertext and the AES-GCM authentication tag. Old desktop encrypted backups begin with `AGENT2SSH_ENCRYPTED_BACKUP_V1`. The existing CLI decrypt operation accepts only its V1 envelope. Verify the V2 prefix and authenticate the package before parsing its UTF-8 JSON. The authenticated `packageKind` carries either `{"type":"sync_head"}` or `{"type":"backup","backupId":"…"}`. Verify the expected kind, dataset and any requested backup ID before using it. Keep a separately recoverable version when changing the sync passphrase. Publish and read back with the new passphrase before confirming a switch. Re-encryption alone leaves business revision IDs unchanged.

The maximum size is 20 MiB at each boundary, including the incoming/outgoing envelope and the decoded/serialized JSON. A reader checks streamed bytes even when the server omits or misreports Content-Length. A writer measures the completed package before publication. Over-limit results can report redacted byte totals by category. They never omit entries, keys or history to fit. External key files require confirmed enrollment into the managed key inventory. Only authenticated, exportable SSH private-key representations accepted by that inventory enter the material table.

## Data and revision identity

Package JSON uses camelCase for structural fields and snake_case for enumerated values. IDs are opaque non-nil UUIDs, internally separated by purpose. Use RFC 3339 UTC timestamps. Keep timestamp and diagnostic generation ordering separate from conflict resolution.

| Type | Shape and rules |
| --- | --- |
| `EncryptedPayload` | `packageKind`, `dataset`, and `materials`. A material row contains a typed `object` reference and a value. The controlled envelope and storage adapters are the only readers/writers of this table. A live `present` credential or managed key has exactly one value. All other rows are absent. |
| `Dataset` | `schemaVersion: 2`, `requiredFeatures`, `datasetId`, `commit`, `objects`, `memoryOrder`. Recognized required features are `object-revisions.v1` and `portable-material.v1`. Unknown schema versions and required features block application and publication. Structural JSON fields and enum values are closed. Kind-specific fields use the catalog's allowlist. An adapter that cannot preserve unknown semantics must reject apply or publication. Preserve original remote bytes. |
| `Commit` | `commitId`, `parentCommitIds`, `generation`, `operationId`, `createdAt`. The first commit starts at generation 1 with no parents. A later publication has a fresh commit ID, the expected previous head as a parent and any other merged parents. Parents are unique and exclude the commit itself. A backup's snapshot identity does not publish a head. |
| `ObjectRef` | `{kind,id}` in a dataset. Connection identity also depends on lifecycle and route evidence. Keep the editable alias as a display and addressing field. Only objects of the same kind can be associated. |
| `Revision` | `object`, `revision`, `parentRevisions`, `updatedAt`, and a `state` tagged as `live` or `tombstone`. A live revision contains a typed payload and explicit references. A tombstone carries `deletedAt` and at least one parent. Reject duplicates, self-parents and inconsistent history. When comparing snapshots, the same ID with different canonical content is damaged input. Preserve both parents when merging independent edits. First-version tombstones stay in the dataset. |
| `MemoryOrder` | `connectionId`, independent `revision`, `parentRevisions` and ordered `entryIds`. Every active memory has one order belonging to its connection. The memory payload carries its full content history, including forks. Archiving or pinning uses ordinary revisions and local constraints. |
| `LocalView` | Internal consistent capture including configuration space, local and credential generations, objects, memory order and local-only material visibility. Runtime lock and read errors are states of this view. |
| `SecretHandle` | Opaque snapshot-scoped in-process reference. No serialization, diagnostics, content, credential slot or filesystem path. The storage adapter checks the operation and scope before resolving it. |

A live reference must resolve to a matching live object. Connection relations are group, next jump, proxy and managed key, at most one each. One connection can own many memories and at most one active profile. Check the complete route and platform limits as described in the catalog. Credentials use `owner` and `purpose` rather than caller-supplied account paths. SSH login and sudo share one login credential, su has a target account, proxy password belongs to a proxy, and a passphrase belongs to its managed key. A reused managed key survives removal of one referring connection. Authentication material is never a field in a generic record.

Default scope includes connections, groups, proxies, credentials, managed keys, profiles, memories, snippets, playbooks and supported preferences. Sensitive behavior uses typed `behavior_setting` entries with explicitly confirmed projections. Webhook URL and token, device unlock material, raw `secrets.enc`, registered-service credentials, daemon/MCP tokens, trust decisions, local paths and runtime state stay in their own stores. Package content has no general file export. Turning material sync off preserves the existing remote content and leaves local values untouched. `missing` and `local_only` never clear values. `cleared` represents an explicit removal. A locked, unreadable or mismatched reference stops or defers the affected dependency group, with no empty substitute.

## Client service and operations

JSON client DTO fields and enumerations use snake_case. Enabling `webdav.dataset.v2` requires the real executor. Existing `webdav.sync`, `webdav.expected_target`, `webdav.host_context.v1`, `sync_context`, `comparison` and V1 `sync_effect` retain their meanings. Capabilities distinguish the product executor from WebDAV server conditional-write support. Route requests to the selected local or registered service using its own management permission. A failed or offline service stays selected. Clients and scripts cannot retry against a different service.

| Endpoint | Contract |
| --- | --- |
| `GET /webdav/v2/config` and `PUT /webdav/v2/config` | Read the saved target and credential presence. Save settings through local management. Use rotation to change an active passphrase. A second device may save the new passphrase after the same encrypted head rejects the old one and verifies the replacement for the bound dataset. |
| `GET /webdav/v2/backups` | Discover snapshots with WebDAV Depth 1. Each returned ID, time and commit comes from a verified backup. Enter an ID directly if the server does not implement listing. |
| `GET /webdav/v2/local-backups` | Local administration only. Read the encrypted index for the current target, newest first. Use the returned `download_id` directly in a restore plan. Local IDs use UUIDv8 so expired entries cannot fall through to a cloud download. |
| `PUT /webdav/v2/local-backups` | Local administration only. Send `expected_target` and `limit` (1–100, default 20). The response contains the updated list after pruning. |
| `POST /webdav/v2/undo` | Supply the saved target and original operation ID. Undo applies to the selected installation only and requires the latest unchanged transaction. A retry returns the prior result until the next local application. |
| `POST /webdav/v2/download` | Select a V2 backup ID, a previous desktop download ID or the configured legacy CLI URL. A verified download creates a scoped encrypted copy for a future plan. |
| `POST /webdav/v2/rotate` | Local management archives the previous commit, publishes the new head conditionally, verifies it, then changes the active vault slot. Query with the same operation ID and current target, omitting the new passphrase. |
| `POST /webdav/v2/plan` | `PlanRequest` supplies the operation, expected target, optional known dataset, scope and download ID for restoration. `Plan` returns the actual dataset ID, short-lived ID, expiration, scope, counts and redacted conflicts. A normal preview has no business writes, SSH login or command execution. |
| `POST /webdav/v2/apply` | `ApplyRequest` supplies the plan ID, client-generated operation ID, confirmed scope and decisions previously offered for those conflicts. An omitted decision defers the conflict. The conflict object must be in the selected scope. Dependencies may be listed outside that scope and require their own explicit selection before applying changes. Re-entering a value uses the service's ordinary credential input and creates a fresh plan. |
| `GET /webdav/v2/operations/{id}` | Look up the specific operation ID within the authenticated, selected service and configuration space. Return `CommitReceipt` with independently reported remote and local progress. |
| `GET /webdav/v2/status` | Report verified head identity, health, latest effect, pending counts and blocking code. Conflict resolution starts with a fresh plan. |

`expected_target` compares `service_id`, `service_instance_id`, `url`, `username`, `remote_path` and `enabled` against a single saved-target snapshot. Applying also rechecks the internal `PlanBinding`: configuration space, local/credential/baseline generations, expected remote dataset and commit, strong ETag where available and plan fingerprint. The fingerprint covers the normalized inputs and candidate operations, without secrets or password-derived comparisons. Changing scope, service, target, credentials, baseline or observed revision invalidates a pending decision. A running-instance change invalidates uncommitted plans, while authorized operations remain queryable from the persistent configuration space. Plans live for at most ten minutes. Retry the same operation ID and normalized request to retrieve its stored receipt, even after the plan expires. Reusing an ID for a different plan, scope or decisions is `operation_id_reused`.

| Operation | Remote effect | Local effect |
| --- | --- | --- |
| Join / sync | Conditional creation on a confirmed empty target, or conditional update with accepted changes. | Preview first on join. Receive accepted changes without replacing the existing store. Later sync can run automatically under the confirmed scope and local enable control. |
| Receive only / upload only | Receive-only does no PUT. Upload-only updates the head if supported and confirmed. | Receipt reflects the selected direction. Advance the common baseline only for values actually shared. |
| Create backup | Create an independent immutable snapshot. | Record the result without applying it. |
| Test connection / download verification | Read/probe only. Existing V1 entry points keep their old behavior. | No application or common-baseline update. Download IDs are bound to the service, target and verified package. |
| Restore merge / replace scope | Read the designated historical download. The current head is unaffected. | Merge by default. After confirmation, replace only the chosen portable scope. Create a recoverable local snapshot first. |
| Replace remote | Explicit manual conditional update after showing differences and deletions and preserving an independent copy. | Keep local configuration, apart from the proven publication and per-item bookkeeping. |

`CommitReceipt.status` describes execution. `sync_effect` describes actual effects: `unchanged`, `received`, `uploaded`, `merged`. `Status.state` describes current health. For example, a completed download leaves application pending, a confirmed upload can require local recovery, and a partial receive can leave a credential conflict. A noop may update operation metadata without a business write. Show `in_sync` only when all selected data is confirmed and pending items are resolved. Per-item baseline advances only after verified remote/local completion for that item. For an unresolved group retain the older base and each side's own values, while independent groups continue. Wrong package identity, authentication failure and malformed data stop the whole operation.

## Conditional publication and failures

Use `If-None-Match: *` to create a head only for an explicitly confirmed, unbound empty target. Use `If-Match` with a strong ETag on a known head. Revalidate on 412 and retire outdated decisions. A bound head that goes missing is `remote_missing`. A different dataset is `target_changed`. A cached 304 is usable only when the service, target, dataset, common baseline, local generation, material visibility and unresolved items allow it.

Where conditions are ignored, unavailable or unverified, support reading, planning, receiving and independent backups at fresh opaque addresses with read-back. Block sync-head publication and report `conditional_write_unsupported`. A second GET is verification of the observed value. The concurrency guarantee comes from conditional writes.

Once admitted under the operation lock, a plan cannot be used with a different operation ID. Submit an identical request to recover the original outcome. This rule also covers immutable backup creation, which leaves the shared head unchanged.

When the original bytes are no longer current, read-only operation lookup may verify an authenticated direct successor in the same dataset. Its parent IDs must include the original candidate. For records with a known candidate generation, the successor must have the next generation for a single parent, or a strictly greater generation for a merge. An unrelated head, an unverifiable intermediate link or an incorrect key leaves the outcome unknown. Backups still require the exact published bytes.

After verified passphrase rejoin, use the same operation ID. If publication is proven but replaying the old local plan is unsafe, `status=blocked`, `remote.status=verified_head`, `sync_effect=uploaded`, `local=not_required` and `error=plan_stale` end the pending request. The current local files and prior baseline remain intact. Obtain a fresh plan and review the changes.

Before sending a publication, persist the operation ID, request identity, bound old head, candidate ID and scope. Verify stored bytes, authenticated package and commit identity by read-back before applying local changes. A lost reply, unreadable read-back or incomplete write yields `outcome_unknown`. Query by operation ID and resume only when the same publication or a provable successor is observed. Preserve local edits made while resolving an uncertain result. A verified head with uncommitted local changes requires recovery. Preserve sufficient original and candidate state for a safe replan or replay of the local transaction. Run the transaction after releasing network/user waits and let the local recovery protocol publish one consistent generation. Never advance a common baseline based solely on HTTP success.

| Error class | Service result |
| --- | --- |
| Schema, required capability, original format | `unsupported_schema`, `unsupported_feature` or `migration_required`. Retain the original object. |
| Package trust or bounds | `authentication_failed` for wrong passphrase or unverifiable ciphertext, `invalid_package` for malformed framing/structure, `package_too_large` for byte limits. |
| Service identity or availability | `target_changed`, `access_denied`, `unreachable`, or `unsupported`. |
| Remote preconditions | `remote_missing`, `conditional_write_unsupported`, `remote_changed`. |
| Client or local preconditions | `invalid_request`, `plan_expired`, `plan_stale`, `operation_id_reused`, `locked`, `needs_credentials`. |
| Completion and query | `outcome_unknown`, `local_recovery_required`, `operation_not_found`. Report confirmed effects independently. |

Only redacted fixed messages and structured fields go to clients. A package authentication error is not proof that any specific passphrase was mistyped. Keep transient secret values out of logs, diagnostic archives, client DTOs and command output.

## Compatibility matrix

| Source / capability | Identification | New client behavior | Legacy behavior |
| --- | --- | --- | --- |
| Desktop V1 | Saved `webdav_sync.json` single-object path, commonly `agent2ssh/agent2ssh-sync.json`. Existing V1 encryption magic and `Snapshot.version = 1`. | Use existing desktop reader and integrity checks. Offer a separate V2 plan with the original paired local storage when available. Missing source values become pending for local association or re-entry. Preserve V1 copies. | Existing desktop restore semantics. Local pairing and `guard_restore` remain required. |
| CLI V1, marker schema 1 | `sync_version.json` with a schema-1 file manifest. No immutable prefix. `files/` contains mutable objects. | Verify the manifest, recheck the marker and reject incomplete or mixed versions before showing an applicable plan. | Existing CLI workflow. |
| CLI V1, marker schema 2 | Same marker grammar. Current writers set `object_prefix` to versioned objects under `versions/`. When the field is absent the existing reader uses `files/`. The marker version is independent of the V2 dataset schema. | Verify the complete selected immutable version, including file sizes and digests. Migrate into the same logical plan as desktop V1. | Existing CLI workflow. The schema integer alone does not select the V2 dataset reader. |
| Dataset V2 | Dedicated collection and new envelope, authenticated package kind and `schemaVersion = 2`. | Apply only to the selected saved V2 target. Revalidate the authorization scope for first association, expanded scope or V1 migration. | V1 settings continue to address V1 objects. Existing decrypt does not recognize V2 magic and cannot export the V2 material table. |
| Unknown package schema or required feature | New envelope, unsupported authenticated structure/feature. | Reject publication or application and retain original bytes. Wrong passphrase, failed reads and unsupported payloads never authorize initialization. | Preserve the V1 configuration and independently selected V1 path. |
| Daemon without `webdav.dataset.v2` or restricted management access | Selected daemon's capabilities or permissions. | Give an upgrade or access result and stop the V2 operation. No automatic V1 replacement or alternate service fallback. | V1 management behavior remains available according to existing permissions. |

The two V1 readers share the existing manifest allowlist and may contain `host-context.v1.json`. Historical CLI marker entries for `known_hosts.json`, `secrets.enc`, `snippets.json` and `approval_policies.toml` keep the old skip behavior. Never broaden `SYNCABLE_FILES` for this migration. Local repair, templates, team export and existing backups retain their own entry points. Undoing local application uses its paired snapshot. Reversing an already published change creates a new compensating commit.

## Contract fixtures

The four [JSON vectors](../../src-tauri/tests/fixtures/webdav_v2/contract/) contain synthetic data and no material table. They pair local objects and remote metadata with expected client requests and responses. The unit tests load these files directly.

| Vector | Contract assertions |
| --- | --- |
| `empty-machine.json` | Join an existing dataset by receiving a connection into an empty local view. No remote publication. |
| `existing-store.json` | Existing local and remote connections form a union with distinct IDs. Return merged effects without deletions. |
| `partial-conflict.json` | Preserve a deferred credential conflict while receiving the independent connection's memory. Report partial completion and the remaining conflict. |
| `unknown-outcome.json` | Keep the verified commit distinct from an unconfirmed candidate. The client queries the same operation, and local application remains pending. |

The [merge interoperability test](../../src-tauri/tests/webdav_v2_interop.rs) checks these vectors against the planner. A new planning pass assigns its own conflict IDs. A credential conflict names its owner as a dependency, while independent edits to the owner remain eligible to merge. Appending a memory and adding it to the order count as one change. Reordering existing entries without editing them counts as a separate change.

## Core handoff

The components below operate on one authorized target. Their caller still owns authorization, durable plans, operation logs, local publication and recovery. The [daemon handlers](../../src-tauri/src/bin/agent2ssh_daemon/webdav_dataset.rs) check the management principal and selected service instance. The [coordinator](../../src-tauri/src/webdav_v2/coordinator.rs) records operation progress, and the [local transaction](../../src-tauri/src/webdav_v2/transaction.rs) publishes the accepted projection. See the [API](../api.yaml) for parameter details. Automatic scheduling and per-device consent belong to each native client. Saving a dataset target alone starts no scheduler.

1. Use [catalog capture](../../src-tauri/src/webdav_v2/catalog.rs) with the selected configuration space, dataset and last published mapping. Keep the candidate in memory. Use [association evidence](../../src-tauri/src/webdav_v2/identity.rs) to distinguish confirmed identities, unconfirmed candidates and forbidden bindings. A missing row is not a deletion.
2. Under the local storage boundaries, collect [managed key](../../src-tauri/src/webdav_v2/managed_keys.rs) borrowers and [credential](../../src-tauri/src/webdav_v2/credentials.rs) slots from the same hosts preimage. Verify protected keys before accepting the projection. Revalidate the completed local view. Handle changes alone never establish a new business revision.
3. Use the [envelope verifier](../../src-tauri/src/webdav_v2/envelope.rs) for authenticated [remote](../../src-tauri/src/webdav_v2/remote.rs) reads. Pass only revision-bound comparison results to the [planner](../../src-tauri/src/webdav_v2/merge.rs). Use the returned source map to select material for each accepted object. Keep remote values for deferred groups, and keep their original common base.
4. When publication is needed, protect the completed candidate once. Persist the prepared record before sending. A lost acknowledgement requires a query against that exact record. An unproven successor leaves the operation unresolved. A server without reliable conditional writes cannot publish a shared head. Independent backup names are fresh and opaque; no atomic replacement guarantee is available there.
5. Validate target paths, generations and credential references before committing any local changes. The next baseline, object mappings, memory history and cursor invalidations are tentative until the corresponding transaction succeeds. A successful read-back by itself does not complete local application.

The [cross-module test](../../src-tauri/src/webdav_v2/interop.rs) uses two separate synthetic vaults, a password-protected key and an actual HTTP loopback WebDAV fixture. It verifies the uploaded ciphertext, operation lookup, download, merge and target-side staging. It also checks that staging leaves the target business files untouched.

The [daemon exchange test](../../scripts/host-context/webdav_v2_daemon.py) uses two isolated daemon installations, synthetic credentials and a loopback WebDAV collection. It verifies real publication, restarts, conflict resolution, historical restoration and operation replay. Run from the repository root with Python 3.11 or later. The legacy CLI migration case also requires the CLI binary.

```sh
cargo test --locked --manifest-path src-tauri/Cargo.toml --no-default-features --lib webdav_v2
cargo test --locked --manifest-path src-tauri/Cargo.toml --no-default-features --test 'webdav_v2_*'
cargo build --locked --manifest-path src-tauri/Cargo.toml --no-default-features --features daemon --bin agent2ssh-daemon --bin agent2ssh
cargo test --locked --manifest-path src-tauri/Cargo.toml --no-default-features --features daemon --test daemon_webdav_v2_e2e
python3 -B scripts/host-context/webdav_v2_baseline.py --helpers src-tauri/target/debug
python3 -B scripts/host-context/webdav_v2_daemon.py --helpers src-tauri/target/debug
```

The [V1 baseline](../../scripts/host-context/webdav_v2_baseline.py) uses synthetic accounts, independent stores and a loopback server. A pass means that it reproduced the three legacy cross-vault refusals, the successful same-vault control and two configuration conflicts, and verified that no rejected operation published a write. Record the V2 expectations in a separate suite.
