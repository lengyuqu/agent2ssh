//! Daemon-side exchange checkpoints. Only explicit resume reopens either
//! SSH endpoint. An ambiguous final rename is never dispatched a second time.
use super::*;
use agent2ssh::store::write_private_json;

#[derive(Serialize, Deserialize)]
struct Checkpoint {
    version: u8,
    host: String,
    source: String,
    owner: [u8; 32],
    route: [u8; 32],
    destination_route: [u8; 32],
    operation: Operation,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    directory_copy: Option<directory_copy::DirectoryCopy>,
    remote: bool,
    attempt: u32,
    bytes: u64,
    total: Option<u64>,
    digest: Option<String>,
}

pub(super) struct ExchangeStage {
    pub(super) directory: PathBuf,
    pub(super) digest: Mutex<Option<String>>,
}

impl ExchangeStage {
    pub(super) fn new(root: &Path, id: Uuid) -> Result<Self, Failure> {
        let directory = root.join(id.to_string());
        let mut builder = fs::DirBuilder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        builder
            .recursive(true)
            .create(root)
            .and_then(|_| builder.recursive(false).create(&directory))
            .map_err(|_| {
                err(
                    StatusCode::CONFLICT,
                    "Cannot reserve exchange staging directory",
                )
            })?;
        Ok(Self {
            directory,
            digest: Mutex::new(None),
        })
    }

    pub(super) fn path(&self) -> Result<PathBuf> {
        ensure!(self.directory.is_dir(), "exchange staging expired");
        Ok(self.directory.join("content"))
    }

    pub(super) fn cleanup(&self) {
        let _ = fs::remove_dir_all(&self.directory);
    }

    pub(super) fn checkpoint(&self, record: &TransferRecord) -> Result<()> {
        let value = Checkpoint {
            version: 1,
            host: record.host.clone(),
            source: record.source.clone(),
            owner: record.owner,
            route: record.route,
            destination_route: record
                .destination_route
                .context("missing exchange destination")?,
            operation: record.operation.clone(),
            directory_copy: record.transfer.directory_copy.get().cloned(),
            remote: record.remote,
            attempt: record.attempt,
            bytes: record.transfer.bytes.load(Ordering::Relaxed),
            total: *record.transfer.total.lock().unwrap(),
            digest: self.digest.lock().unwrap().clone(),
        };
        write_private_json(&self.directory.join("state.json"), &value)
    }

    pub(super) fn pin_destination(&self, version: &DestinationVersion) -> Result<()> {
        let path = self.directory.join("destination.json");
        match fs::read(&path) {
            Ok(data) => ensure_destination(&serde_json::from_slice(&data)?, version.clone()),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                write_private_json(&path, version)
            }
            Err(error) => Err(error.into()),
        }
    }
}

impl TransferRegistry {
    pub(super) fn load_exchanges(&self) {
        let Ok(dirs) = fs::read_dir(&self.exchange_root) else {
            return;
        };
        let mut records = self.records.lock().unwrap();
        for item in dirs.flatten() {
            if !item.file_type().is_ok_and(|kind| kind.is_dir()) {
                continue;
            }
            let Ok(id) = Uuid::parse_str(&item.file_name().to_string_lossy()) else {
                continue;
            };
            let path = item.path();
            let receipt = match self.receipts.lookup(id) {
                Ok(Some(r)) if r.state != ReceiptState::Succeeded => r,
                Err(_) => continue,
                _ => {
                    if path.join("state.json").is_file() {
                        let _ = fs::remove_dir_all(path);
                    }
                    continue;
                }
            };
            if records.len() >= 128 {
                continue;
            }
            let Ok(data) = fs::read(path.join("state.json")) else {
                continue;
            };
            let Ok(point) = serde_json::from_slice::<Checkpoint>(&data) else {
                continue;
            };
            if point.version != 1
                || !point.operation.is_exchange()
                || point.operation.transfer_id() != Some(id)
                || point.operation.command().is_err()
                || point.attempt == u32::MAX
                || point.host != receipt.host
            {
                continue;
            }
            let routes = TransferRoutes {
                source: point.route,
                destination: Some(point.destination_route),
            };
            let Ok(fingerprint) = point
                .operation
                .managed_receipt_identity(routes, point.directory_copy.as_ref())
            else {
                continue;
            };
            if !receipt.matches_checkpoint(point.owner, fingerprint) {
                continue;
            }
            let uncertain =
                path.join("publishing").exists() || receipt.state == ReceiptState::Unknown;
            let transfer = Transfer {
                id,
                ..Default::default()
            };
            if let Some(preview) = point.directory_copy {
                let _ = transfer.directory_copy.set(preview);
            }
            let stage = Arc::new(ExchangeStage {
                directory: path,
                digest: Mutex::new(point.digest.clone()),
            });
            // In a crash the durable partial may be longer than the last progress event.
            let offset = if point.digest.is_none() {
                local_resume_paths(&stage.directory.join("content"), id)
                    .ok()
                    .and_then(|(p, _)| fs::metadata(p).ok())
                    .map(|m| m.len())
                    .unwrap_or(point.bytes)
            } else {
                point.bytes
            };
            transfer.bytes.store(offset, Ordering::Relaxed);
            *transfer.total.lock().unwrap() = point.total;
            let status = if uncertain {
                TransferStatus::Unknown
            } else {
                TransferStatus::Paused
            };
            if receipt.state == ReceiptState::Active && !uncertain {
                // Safe only before publication. This does not open a connection.
                self.receipts.finish(id, ReceiptState::Paused);
            }
            let now = Instant::now();
            records.insert(
                id,
                Arc::new(TransferRecord {
                    host: point.host,
                    source: point.source,
                    owner: point.owner,
                    route: point.route,
                    destination_route: Some(point.destination_route),
                    operation: point.operation,
                    exchange_stage: Some(stage),
                    terminal_id: None,
                    remote: point.remote,
                    restored: true,
                    attempt: point.attempt,
                    started: now,
                    receipts: self.receipts.clone(),
                    transfer: Arc::new(transfer),
                    state: Mutex::new(TransferFinish {
                        status,
                        finished_at: Some(now),
                        result: None,
                        error: uncertain
                            .then(|| "Check destination: interrupted during publication".into()),
                    }),
                }),
            );
        }
    }
}
