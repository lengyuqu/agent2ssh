//! Host context command-line arguments and Markdown input.
use super::host_candidates;
use super::host_context_client::Operation;
use agent2ssh::host_context::{HostContextErrorCode as Code, *};
use clap::{Args, Subcommand, ValueEnum};
use clap_complete::engine::ArgValueCandidates;
use std::io::{self, Read};
use std::path::PathBuf;

#[derive(Debug, Args)]
pub(super) struct Info {
    #[arg(add = ArgValueCandidates::new(host_candidates))]
    host: String,
    /// Look up the receipt for a previous write.
    #[arg(long)]
    request_id: Option<String>,
    #[arg(long, value_enum)]
    operation: Option<ReceiptOperation>,
    #[arg(long)]
    json: bool,
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum ReceiptOperation {
    #[value(name = "profile_patch")]
    ProfilePatch,
    #[value(name = "memory_write")]
    MemoryWrite,
}

impl From<ReceiptOperation> for WriteOperation {
    fn from(operation: ReceiptOperation) -> Self {
        match operation {
            ReceiptOperation::ProfilePatch => Self::ProfilePatch,
            ReceiptOperation::MemoryWrite => Self::MemoryWrite,
        }
    }
}

impl Info {
    pub(super) async fn run(self, alias: Option<&str>) -> anyhow::Result<()> {
        let operation = match (self.request_id, self.operation) {
            (None, None) => Operation::Info(HostInfoRequest { host: self.host }),
            (Some(request_id), Some(operation)) => Operation::Receipt(ReceiptLookupRequest {
                host: self.host,
                operation: operation.into(),
                request_id,
            }),
            _ => return Err(HostContextError::from(Code::InvalidRequest).into()),
        };
        print_result(operation, alias, self.json).await
    }
}

#[derive(Debug, Subcommand)]
pub(super) enum ProfileCommands {
    /// Set the observed sudo or su state using the current profile revision.
    Set {
        #[command(flatten)]
        target: Target,
        #[arg(long)]
        expected_revision: String,
        #[arg(long)]
        request_id: String,
        #[arg(long, value_enum)]
        sudo: Option<PrivilegeValue>,
        #[arg(long, value_enum)]
        su: Option<PrivilegeValue>,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Clone, Copy, ValueEnum)]
pub(super) enum PrivilegeValue {
    Available,
    Unavailable,
    Unknown,
}

impl From<PrivilegeValue> for PrivilegeState {
    fn from(value: PrivilegeValue) -> Self {
        match value {
            PrivilegeValue::Available => Self::Available,
            PrivilegeValue::Unavailable => Self::Unavailable,
            PrivilegeValue::Unknown => Self::Unknown,
        }
    }
}

impl ProfileCommands {
    pub(super) async fn run(self, alias: Option<&str>) -> anyhow::Result<()> {
        let Self::Set {
            target,
            expected_revision,
            request_id,
            sudo,
            su,
            json,
        } = self;
        let operation = Operation::Patch(HostProfilePatchRequest {
            host: target.host,
            binding: target.binding,
            expected_revision,
            request_id,
            patch: PrivilegePatch {
                sudo: sudo.map(Into::into),
                su: su.map(Into::into),
            },
        });
        print_result(operation, alias, json).await
    }
}

#[derive(Debug, Args)]
pub(super) struct Target {
    #[arg(add = ArgValueCandidates::new(host_candidates))]
    host: String,
    /// Connection binding returned by host info.
    #[arg(long)]
    binding: String,
}

#[derive(Debug, Args)]
pub(super) struct Page {
    #[arg(long, default_value_t = DEFAULT_PAGE_LIMIT)]
    limit: u16,
    #[arg(long)]
    cursor: Option<String>,
}

#[derive(Debug, Subcommand)]
pub(super) enum MemoryCommands {
    /// List or search memory for a connection.
    Search {
        #[command(flatten)]
        target: Target,
        #[arg(long, default_value = "")]
        query: String,
        #[arg(long = "tag")]
        tags: Vec<String>,
        #[arg(long)]
        include_archived: bool,
        #[command(flatten)]
        page: Page,
        #[arg(long)]
        json: bool,
    },
    /// Read a current or historical memory entry.
    Read {
        #[command(flatten)]
        target: Target,
        entry: String,
        #[arg(long)]
        revision: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// List revisions for a memory entry.
    History {
        #[command(flatten)]
        target: Target,
        entry: String,
        #[command(flatten)]
        page: Page,
        #[arg(long)]
        json: bool,
    },
    /// Create, replace, archive or restore a memory entry.
    Write {
        #[command(subcommand)]
        action: WriteCommands,
    },
}

impl MemoryCommands {
    pub(super) async fn run(self, alias: Option<&str>) -> anyhow::Result<()> {
        let (operation, json) = match self {
            Self::Search {
                target,
                query,
                tags,
                include_archived,
                page,
                json,
            } => (
                Operation::Search(MemorySearchRequest {
                    host: target.host,
                    binding: target.binding,
                    scope: MemoryScope::Connection,
                    query,
                    tags,
                    include_archived,
                    limit: page.limit,
                    cursor: page.cursor,
                }),
                json,
            ),
            Self::Read {
                target,
                entry,
                revision,
                json,
            } => (
                Operation::Read(MemoryReadRequest {
                    host: target.host,
                    binding: target.binding,
                    scope: MemoryScope::Connection,
                    entry_id: entry,
                    revision,
                }),
                json,
            ),
            Self::History {
                target,
                entry,
                page,
                json,
            } => (
                Operation::History(MemoryHistoryRequest {
                    host: target.host,
                    binding: target.binding,
                    scope: MemoryScope::Connection,
                    entry_id: entry,
                    limit: page.limit,
                    cursor: page.cursor,
                }),
                json,
            ),
            Self::Write { action } => {
                let (request, json) = action.into_request()?;
                (Operation::Write(request), json)
            }
        };
        print_result(operation, alias, json).await
    }
}

#[derive(Debug, Subcommand)]
pub(super) enum WriteCommands {
    Create {
        #[command(flatten)]
        target: Target,
        #[command(flatten)]
        content: Content,
        #[arg(long)]
        request_id: String,
        #[arg(long)]
        json: bool,
    },
    Replace {
        #[command(flatten)]
        entry: WriteEntry,
        #[command(flatten)]
        content: Content,
    },
    Archive {
        #[command(flatten)]
        entry: WriteEntry,
    },
    Restore {
        #[command(flatten)]
        entry: WriteEntry,
        #[arg(long)]
        restore_revision: String,
    },
}

#[derive(Debug, Args)]
pub(super) struct WriteEntry {
    #[command(flatten)]
    target: Target,
    entry: String,
    #[arg(long)]
    request_id: String,
    #[arg(long)]
    expected_revision: String,
    #[arg(long)]
    json: bool,
}

#[derive(Debug, Args)]
pub(super) struct Content {
    #[arg(long)]
    title: String,
    /// Read the complete UTF-8 Markdown body from a file, or use '-' for stdin.
    #[arg(long, value_name = "PATH|-")]
    body_file: PathBuf,
    #[arg(long)]
    category: Option<String>,
    #[arg(long = "tag")]
    tags: Vec<String>,
}

impl WriteCommands {
    fn into_request(self) -> HostContextResult<(HostMemoryWriteRequest, bool)> {
        let scope = MemoryScope::Connection;
        Ok(match self {
            Self::Create {
                target,
                content,
                request_id,
                json,
            } => {
                let body = read_body(&content.body_file)?;
                (
                    HostMemoryWriteRequest::Create {
                        host: target.host,
                        binding: target.binding,
                        scope,
                        request_id,
                        title: content.title,
                        body,
                        category: content.category,
                        tags: content.tags,
                    },
                    json,
                )
            }
            Self::Replace { entry, content } => {
                let body = read_body(&content.body_file)?;
                (
                    HostMemoryWriteRequest::Replace {
                        host: entry.target.host,
                        binding: entry.target.binding,
                        scope,
                        request_id: entry.request_id,
                        entry_id: entry.entry,
                        expected_revision: entry.expected_revision,
                        title: content.title,
                        body,
                        category: content.category,
                        tags: content.tags,
                    },
                    entry.json,
                )
            }
            Self::Archive { entry } => (
                HostMemoryWriteRequest::Archive {
                    host: entry.target.host,
                    binding: entry.target.binding,
                    scope,
                    request_id: entry.request_id,
                    entry_id: entry.entry,
                    expected_revision: entry.expected_revision,
                },
                entry.json,
            ),
            Self::Restore {
                entry,
                restore_revision,
            } => (
                HostMemoryWriteRequest::Restore {
                    host: entry.target.host,
                    binding: entry.target.binding,
                    scope,
                    request_id: entry.request_id,
                    entry_id: entry.entry,
                    expected_revision: entry.expected_revision,
                    restore_revision,
                },
                entry.json,
            ),
        })
    }
}

fn read_body(path: &std::path::Path) -> HostContextResult<String> {
    fn read(input: impl Read) -> HostContextResult<String> {
        let mut bytes = Vec::new();
        input
            .take(MAX_BODY_BYTES as u64 + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| Code::InvalidRequest)?;
        if bytes.len() > MAX_BODY_BYTES {
            return Err(Code::LimitExceeded.into());
        }
        String::from_utf8(bytes).map_err(|_| Code::InvalidRequest.into())
    }

    if path == std::path::Path::new("-") {
        read(io::stdin().lock())
    } else {
        read(std::fs::File::open(path).map_err(|_| Code::InvalidRequest)?)
    }
}

async fn print_result(operation: Operation, alias: Option<&str>, json: bool) -> anyhow::Result<()> {
    let result = operation.execute(alias).await?;
    if let (Operation::Read(_), false, Some(body)) = (&operation, json, result["body"].as_str()) {
        print!("{body}");
    } else {
        println!("{}", serde_json::to_string_pretty(&result)?);
    }
    Ok(())
}
