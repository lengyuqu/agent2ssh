use super::*;
use std::time::SystemTime;

const LIFETIME: Duration = Duration::from_secs(7 * 24 * 60 * 60);

#[derive(Clone, Deserialize, Serialize)]
pub(super) struct Checkpoint {
    pub version: u8,
    pub principal: [u8; 32],
    pub host_key: Vec<u8>,
    pub connection: [u8; 32],
    pub updated: SystemTime,
    pub route: ExpectedRoute,
    pub requested: String,
    pub canonical: String,
    pub total: u64,
    pub offset: u64,
    pub outcome: Outcome,
    pub contents: SavedContents,
}

#[derive(Clone, Deserialize, Serialize)]
pub(super) enum SavedContents {
    Upload {
        stage: String,
        destination: DestinationVersion,
        replace: bool,
        prefix: String,
        pending: Option<PageIntent>,
    },
    Download {
        source: SourceVersion,
        sha256: String,
    },
}

#[derive(Clone, Deserialize, Serialize)]
pub(super) struct PageIntent {
    pub offset: u64,
    pub prefix: String,
}

pub(super) struct Durable {
    path: PathBuf,
    pub checkpoint: Checkpoint,
}

impl Durable {
    pub fn path(id: Uuid) -> Result<PathBuf> {
        Ok(agent2ssh::store::config_dir()?
            .join("terminal-client-stream-v1")
            .join(format!("{id}.json")))
    }

    pub fn create(id: Uuid, checkpoint: Checkpoint) -> Result<Self> {
        let path = Self::path(id)?;
        ensure!(!path.try_exists()?, "a checkpoint already exists");
        agent2ssh::store::write_private_json(&path, &checkpoint)?;
        Ok(Self { path, checkpoint })
    }

    pub fn open(id: Uuid) -> Result<Option<Self>> {
        let path = Self::path(id)?;
        let input = match fs::read(&path) {
            Ok(input) => input,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error.into()),
        };
        let checkpoint: Checkpoint = serde_json::from_slice(&input)?;
        ensure!(
            checkpoint.version == 1 && checkpoint.offset <= checkpoint.total,
            "invalid client stream checkpoint"
        );
        Ok(Some(Self { path, checkpoint }))
    }

    pub fn update(&mut self, apply: impl FnOnce(&mut Checkpoint)) -> Result<()> {
        let mut next = self.checkpoint.clone();
        next.updated = SystemTime::now();
        apply(&mut next);
        agent2ssh::store::write_private_json(&self.path, &next)?;
        self.checkpoint = next;
        Ok(())
    }

    pub fn expired(&self) -> bool {
        self.checkpoint
            .updated
            .elapsed()
            .map_or(true, |age| age > LIFETIME)
    }
}
