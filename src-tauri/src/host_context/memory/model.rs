use std::collections::BTreeMap;
use std::fs;
use std::io::ErrorKind;
use std::path::Path;

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::store::write_private_json;

use super::super::{
    HostContextErrorCode as Code, HostContextResult, MemoryEntry, MemoryEntrySummary,
    MemoryWriteReceipt, MAX_SUMMARY_CHARS,
};

const FILE_NAME: &str = "memory-v1.json";

/// One service owns the file. These records are all for the memory_write
/// operation. Within that namespace, only subject and request ID key a receipt.
#[derive(Serialize, Deserialize)]
pub(in crate::host_context) struct State {
    pub cursor_key: Uuid,
    pub connections: BTreeMap<String, Vec<Entry>>,
    pub receipts: BTreeMap<String, BTreeMap<String, RecordedWrite>>,
}

impl State {
    pub fn load(directory: &Path) -> HostContextResult<Self> {
        let bytes = match fs::read(directory.join(FILE_NAME)) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == ErrorKind::NotFound => {
                return Ok(Self {
                    cursor_key: Uuid::new_v4(),
                    connections: BTreeMap::new(),
                    receipts: BTreeMap::new(),
                });
            }
            Err(_) => return Err(Code::DataUnavailable.into()),
        };
        serde_json::from_slice(&bytes).map_err(|_| Code::DataUnavailable.into())
    }

    pub fn commit(&self, directory: &Path) -> HostContextResult<()> {
        write_private_json(&directory.join(FILE_NAME), self).map_err(|_| Code::ResultUnknown.into())
    }

    pub fn entries(&self, connection_id: &str) -> &[Entry] {
        self.connections
            .get(connection_id)
            .map_or(&[], Vec::as_slice)
    }
}

#[derive(Serialize, Deserialize)]
pub(in crate::host_context) struct RecordedWrite {
    pub connection_id: String,
    pub binding: String,
    pub digest: String,
    pub receipt: MemoryWriteReceipt,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(in crate::host_context) struct Entry {
    pub id: String,
    pub first: Revision,
    pub later: Vec<Revision>,
}

impl Entry {
    pub fn current(&self) -> &Revision {
        self.later.last().unwrap_or(&self.first)
    }

    pub fn revision(&self, id: &str) -> HostContextResult<&Revision> {
        self.later
            .iter()
            .chain(std::iter::once(&self.first))
            .find(|revision| revision.id == id)
            .ok_or_else(|| Code::NotFound.into())
    }

    pub fn read(&self, revision: &Revision) -> MemoryEntry {
        MemoryEntry {
            entry_id: self.id.clone(),
            revision: revision.id.clone(),
            title: revision.content.title.clone(),
            body: revision.content.body.clone(),
            category: revision.content.category.clone(),
            tags: revision.content.tags.clone(),
            pinned: revision.pinned,
            archived: revision.archived,
        }
    }

    pub fn summarize(&self, revision: &Revision, excerpt: &str) -> MemoryEntrySummary {
        MemoryEntrySummary {
            entry_id: self.id.clone(),
            revision: revision.id.clone(),
            title: revision.content.title.clone(),
            summary: excerpt.chars().take(MAX_SUMMARY_CHARS).collect(),
            category: revision.content.category.clone(),
            tags: revision.content.tags.clone(),
            pinned: revision.pinned,
            archived: revision.archived,
        }
    }
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(in crate::host_context) struct Content {
    pub title: String,
    pub body: String,
    pub category: Option<String>,
    pub tags: Vec<String>,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(in crate::host_context) struct Revision {
    pub id: String,
    pub content: Content,
    pub pinned: bool,
    pub archived: bool,
}

impl Revision {
    pub fn new(content: Content) -> Self {
        Self {
            id: Uuid::new_v4().to_string(),
            content,
            pinned: false,
            archived: false,
        }
    }
}
