//! Service-private shared Markdown entries, revision history and durable memory
//! write receipts. The identity transaction serializes reads and writes with
//! host lifecycle changes across processes.

pub(super) mod model;
mod page;

use serde::Serialize;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use super::contract::*;
use super::identity;
use super::ports::*;
use model::{Content, Entry, RecordedWrite, Revision, State};
use page::Page;

#[derive(Default)]
pub struct LocalMemory<'a>(pub identity::StoreView<'a>);

impl LocalMemory<'_> {
    /// Returns active counts for the supplied bindings in input order. Resolve
    /// permissions and visibility before supplying bindings to this method.
    pub fn summaries(
        &self,
        connections: &[ConnectionBinding],
    ) -> HostContextResult<Vec<HostMemorySummary>> {
        if connections.is_empty() {
            return Ok(Vec::new());
        }
        self.0.with_current_batch(connections, |directory| {
            let state = State::load(directory)?;
            Ok(connections
                .iter()
                .map(|binding| summary(&state, binding))
                .collect())
        })
    }

    /// Service callers supply the authenticated subject to bind continuation
    /// cursors to it. The store port omits a subject for trusted local callers.
    pub fn search_for_subject(
        &self,
        subject: &WriteSubject,
        connection: &ConnectionBinding,
        request: &MemorySearchRequest,
    ) -> HostContextResult<MemorySearchResponse> {
        self.search(Some(subject), connection, request)
    }

    pub fn history_for_subject(
        &self,
        subject: &WriteSubject,
        connection: &ConnectionBinding,
        request: &MemoryHistoryRequest,
    ) -> HostContextResult<MemoryHistoryResponse> {
        self.history(Some(subject), connection, request)
    }

    fn search(
        &self,
        subject: Option<&WriteSubject>,
        connection: &ConnectionBinding,
        request: &MemorySearchRequest,
    ) -> HostContextResult<MemorySearchResponse> {
        request.validate()?;
        check_binding(connection, &request.binding)?;
        self.0
            .with_current(connection, Some(&request.host), |directory| {
                let state = State::load(directory)?;
                let entries = state.entries(&connection.connection_id);
                let query = request.query.trim().to_lowercase();
                let mut tags: Vec<_> = request.tags.iter().map(String::as_str).collect();
                tags.sort_unstable();
                tags.dedup();
                let scope = (
                    "search",
                    subject.map(|subject| subject.0.as_str()),
                    &connection.connection_id,
                    &connection.binding,
                    request.scope,
                    &query,
                    &tags,
                    request.include_archived,
                    request.limit,
                );
                let page = Page::new(state.cursor_key, scope, request.limit)?;
                let (entries, next_cursor) =
                    page.collect(request.cursor.as_deref(), entries.len(), |index| {
                        let entry = &entries[index];
                        let revision = entry.current();
                        if (!request.include_archived && revision.archived)
                            || !tags
                                .iter()
                                .all(|tag| revision.content.tags.iter().any(|value| value == tag))
                        {
                            return None;
                        }
                        let excerpt = search_excerpt(&revision.content, &query)?;
                        Some(entry.summarize(revision, excerpt))
                    })?;
                Ok(MemorySearchResponse {
                    entries,
                    next_cursor,
                })
            })
    }

    fn history(
        &self,
        subject: Option<&WriteSubject>,
        connection: &ConnectionBinding,
        request: &MemoryHistoryRequest,
    ) -> HostContextResult<MemoryHistoryResponse> {
        request.validate()?;
        check_binding(connection, &request.binding)?;
        self.0
            .with_current(connection, Some(&request.host), |directory| {
                let state = State::load(directory)?;
                let entry =
                    find_entry(state.entries(&connection.connection_id), &request.entry_id)?;
                let scope = (
                    "history",
                    subject.map(|subject| subject.0.as_str()),
                    &connection.connection_id,
                    &connection.binding,
                    request.scope,
                    &entry.id,
                    request.limit,
                );
                let page = Page::new(state.cursor_key, scope, request.limit)?;
                let (revisions, next_cursor) =
                    page.collect(request.cursor.as_deref(), 1 + entry.later.len(), |index| {
                        let revision = match index {
                            0 => &entry.first,
                            _ => &entry.later[index - 1],
                        };
                        Some(entry.summarize(revision, &revision.content.body))
                    })?;
                Ok(MemoryHistoryResponse {
                    entry_id: entry.id.clone(),
                    revisions,
                    next_cursor,
                })
            })
    }
}

impl MemoryStore for LocalMemory<'_> {
    fn memory_summary(
        &self,
        connection: &ConnectionBinding,
    ) -> HostContextResult<HostMemorySummary> {
        self.0.with_current(connection, None, |directory| {
            Ok(summary(&State::load(directory)?, connection))
        })
    }

    fn search_memory(
        &self,
        connection: &ConnectionBinding,
        request: &MemorySearchRequest,
    ) -> HostContextResult<MemorySearchResponse> {
        self.search(None, connection, request)
    }

    fn read_memory(
        &self,
        connection: &ConnectionBinding,
        request: &MemoryReadRequest,
    ) -> HostContextResult<MemoryEntry> {
        require(&[&request.host, &request.binding, &request.entry_id])?;
        if let Some(revision) = &request.revision {
            require(&[revision])?;
        }
        check_binding(connection, &request.binding)?;
        self.0
            .with_current(connection, Some(&request.host), |directory| {
                let state = State::load(directory)?;
                let entry =
                    find_entry(state.entries(&connection.connection_id), &request.entry_id)?;
                let revision = match &request.revision {
                    Some(revision) => entry.revision(revision)?,
                    None => entry.current(),
                };
                Ok(entry.read(revision))
            })
    }

    fn write_memory(
        &self,
        subject: &WriteSubject,
        connection: &ConnectionBinding,
        request: &HostMemoryWriteRequest,
    ) -> HostContextResult<MemoryWriteReceipt> {
        request.validate()?;
        check_binding(connection, request.binding())?;
        // Routing fields are checked separately. A rename does not change the
        // canonical content of a request replayed for the same binding.
        let mut payload = serde_json::to_value(request).map_err(|_| Code::DataUnavailable)?;
        let fields = payload.as_object_mut().ok_or(Code::DataUnavailable)?;
        fields.remove("host");
        fields.remove("binding");
        fields.remove("request_id");
        let digest = digest(payload)?;
        write(
            self.0,
            subject,
            connection,
            Some(request.host()),
            request.request_id(),
            digest,
            |entries| match request {
                HostMemoryWriteRequest::Create {
                    title,
                    body,
                    category,
                    tags,
                    ..
                } => {
                    let entry = Entry {
                        id: Uuid::new_v4().to_string(),
                        first: Revision::new(content(title, body, category, tags)),
                        later: Vec::new(),
                    };
                    entries.push(entry);
                    Ok((
                        entries.last().expect("just appended"),
                        WriteOutcome::Applied,
                    ))
                }
                HostMemoryWriteRequest::Replace {
                    entry_id,
                    expected_revision,
                    title,
                    body,
                    category,
                    tags,
                    ..
                } => edit(
                    entries,
                    entry_id,
                    expected_revision,
                    Edit::Replace(content(title, body, category, tags)),
                ),
                HostMemoryWriteRequest::Archive {
                    entry_id,
                    expected_revision,
                    ..
                } => edit(entries, entry_id, expected_revision, Edit::Archive),
                HostMemoryWriteRequest::Restore {
                    entry_id,
                    expected_revision,
                    restore_revision,
                    ..
                } => edit(
                    entries,
                    entry_id,
                    expected_revision,
                    Edit::Restore(restore_revision),
                ),
            },
        )
    }

    fn memory_history(
        &self,
        connection: &ConnectionBinding,
        request: &MemoryHistoryRequest,
    ) -> HostContextResult<MemoryHistoryResponse> {
        self.history(None, connection, request)
    }
}

impl MemoryManagement for LocalMemory<'_> {
    fn set_memory_pin(
        &self,
        subject: &WriteSubject,
        connection: &ConnectionBinding,
        change: &MemoryPinChange,
    ) -> HostContextResult<MemoryWriteReceipt> {
        require(&[
            &change.entry_id,
            &change.expected_revision,
            &change.request_id,
        ])?;
        let digest = digest((
            "set_pin",
            &change.entry_id,
            &change.expected_revision,
            change.pinned,
        ))?;
        write(
            self.0,
            subject,
            connection,
            None,
            &change.request_id,
            digest,
            |entries| {
                edit(
                    entries,
                    &change.entry_id,
                    &change.expected_revision,
                    Edit::Pin(change.pinned),
                )
            },
        )
    }
}

impl ReceiptStore for LocalMemory<'_> {
    fn lookup_receipt(
        &self,
        subject: &WriteSubject,
        connection: &ConnectionBinding,
        request: &ReceiptLookupRequest,
    ) -> HostContextResult<WriteReceipt> {
        require(&[&request.host, &request.request_id])?;
        if request.operation != WriteOperation::MemoryWrite {
            return Err(Code::Unsupported.into());
        }
        self.0
            .with_current(connection, Some(&request.host), |directory| {
                let state = State::load(directory).map_err(|_| Code::ResultUnknown)?;
                let recorded = recorded(&state, subject, &request.request_id)
                    .filter(|recorded| same_binding(recorded, connection))
                    .ok_or(Code::ResultUnknown)?;
                Ok(WriteReceipt::MemoryWrite(recorded.receipt.clone()))
            })
    }
}

use HostContextErrorCode as Code;

fn require(values: &[&str]) -> HostContextResult<()> {
    if values.iter().any(|value| value.trim().is_empty()) {
        return Err(Code::InvalidRequest.into());
    }
    Ok(())
}

fn check_binding(connection: &ConnectionBinding, binding: &str) -> HostContextResult<()> {
    if connection.binding != binding {
        return Err(Code::BindingConflict.into());
    }
    Ok(())
}

fn summary(state: &State, connection: &ConnectionBinding) -> HostMemorySummary {
    HostMemorySummary {
        count: state
            .entries(&connection.connection_id)
            .iter()
            .filter(|entry| !entry.current().archived)
            .count() as u64,
    }
}

fn find_entry<'a>(entries: &'a [Entry], id: &str) -> HostContextResult<&'a Entry> {
    entries
        .iter()
        .find(|entry| entry.id == id)
        .ok_or_else(|| Code::NotFound.into())
}

fn search_excerpt<'a>(content: &'a Content, query: &str) -> Option<&'a str> {
    if query.is_empty() || content.title.to_lowercase().contains(query) {
        return Some(&content.body);
    }
    let folded = content.body.to_lowercase();
    let hit = folded.find(query)?;
    let mut context = folded[..hit].chars().count().saturating_sub(60);
    // Lowercasing can expand a Unicode scalar. Count the folded scalars
    // when mapping the match back to a boundary in the original Markdown.
    for (offset, character) in content.body.char_indices() {
        if context == 0 {
            return Some(&content.body[offset..]);
        }
        context = context.saturating_sub(character.to_lowercase().count());
    }
    Some(&content.body)
}

fn content(title: &str, body: &str, category: &Option<String>, tags: &[String]) -> Content {
    Content {
        title: title.to_owned(),
        body: body.to_owned(),
        category: category.clone(),
        tags: tags.to_vec(),
    }
}

enum Edit<'a> {
    Replace(Content),
    Archive,
    Restore(&'a str),
    Pin(bool),
}

fn edit<'a>(
    entries: &'a mut [Entry],
    entry_id: &str,
    expected_revision: &str,
    edit: Edit<'_>,
) -> HostContextResult<(&'a Entry, WriteOutcome)> {
    let entry = entries
        .iter_mut()
        .find(|entry| entry.id == entry_id)
        .ok_or(Code::NotFound)?;
    let current = entry.current();
    if current.id != expected_revision {
        return Err(HostContextError {
            code: Code::RevisionConflict,
            current_revision: Some(current.id.clone()),
        });
    }
    if current.pinned && !matches!(edit, Edit::Pin(_)) {
        return Err(Code::PinnedEntry.into());
    }
    let next = match edit {
        Edit::Replace(value) if value != current.content => Revision {
            content: value,
            ..current.clone()
        },
        Edit::Archive if !current.archived => Revision {
            archived: true,
            ..current.clone()
        },
        Edit::Restore(revision) => Revision {
            content: entry.revision(revision)?.content.clone(),
            archived: false,
            ..current.clone()
        },
        Edit::Pin(pinned) if pinned != current.pinned => Revision {
            pinned,
            ..current.clone()
        },
        _ => return Ok((entry, WriteOutcome::Unchanged)),
    };
    entry.later.push(Revision {
        id: Uuid::new_v4().to_string(),
        ..next
    });
    Ok((entry, WriteOutcome::Applied))
}

fn digest(payload: impl Serialize) -> HostContextResult<String> {
    let bytes = serde_json::to_vec(&payload).map_err(|_| Code::DataUnavailable)?;
    Ok(hex::encode(Sha256::digest(bytes)))
}

fn recorded<'a>(
    state: &'a State,
    subject: &WriteSubject,
    request_id: &str,
) -> Option<&'a RecordedWrite> {
    state.receipts.get(&subject.0)?.get(request_id)
}

fn same_binding(recorded: &RecordedWrite, connection: &ConnectionBinding) -> bool {
    recorded.connection_id == connection.connection_id && recorded.binding == connection.binding
}

fn write(
    view: identity::StoreView<'_>,
    subject: &WriteSubject,
    connection: &ConnectionBinding,
    host: Option<&str>,
    request_id: &str,
    digest: String,
    apply: impl FnOnce(&mut Vec<Entry>) -> HostContextResult<(&Entry, WriteOutcome)>,
) -> HostContextResult<MemoryWriteReceipt> {
    view.with_current(connection, host, |directory| {
        let mut state = State::load(directory)?;
        if let Some(prior) = recorded(&state, subject, request_id) {
            return if same_binding(prior, connection) && prior.digest == digest {
                Ok(prior.receipt.clone())
            } else {
                Err(Code::RequestIdConflict.into())
            };
        }

        let entries = state
            .connections
            .entry(connection.connection_id.clone())
            .or_default();
        let (entry, outcome) = apply(entries)?;
        let receipt = MemoryWriteReceipt {
            operation: MemoryWriteOperation::MemoryWrite,
            request_id: request_id.to_owned(),
            outcome,
            revision: entry.current().id.clone(),
            entry_id: entry.id.clone(),
        };
        state.receipts.entry(subject.0.clone()).or_default().insert(
            request_id.to_owned(),
            RecordedWrite {
                connection_id: connection.connection_id.clone(),
                binding: connection.binding.clone(),
                digest,
                receipt: receipt.clone(),
            },
        );
        state.commit(directory)?;
        Ok(receipt)
    })
}
