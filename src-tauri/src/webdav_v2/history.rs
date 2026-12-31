//! Read-only discovery of immutable, authenticated backups and local-only
//! reversal of the last eligible application. A DAV href is never fetched.
use super::contract::*;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

#[derive(Serialize)]
pub struct BackupSummary {
    pub backup_id: BackupId,
    pub created_at: DateTime<Utc>,
    pub commit_id: CommitId,
}

#[derive(Serialize, Default)]
pub struct BackupList {
    pub backups: Vec<BackupSummary>,
    /// An old-passphrase backup or a damaged file must not hide newer copies.
    pub unavailable: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UndoRequest {
    pub expected_target: ExpectedTarget,
    pub operation_id: OperationId,
}

#[derive(Serialize)]
pub struct UndoReceipt {
    pub operation_id: OperationId,
    pub undone: bool,
}

pub(super) fn listed_ids(
    directory: &reqwest::Url,
    body: &[u8],
) -> Result<Vec<BackupId>, ContractError> {
    #[derive(Deserialize)]
    struct Listing {
        #[serde(default, rename = "response")]
        responses: Vec<Item>,
    }
    #[derive(Deserialize)]
    struct Item {
        href: String,
    }
    let mut reader = quick_xml::NsReader::from_reader(body);
    loop {
        use quick_xml::{events::Event, name::ResolveResult};
        match reader
            .read_resolved_event()
            .map_err(|_| ContractError::InvalidPackage)?
        {
            (ResolveResult::Bound(ns), Event::Start(root) | Event::Empty(root))
                if ns.as_ref() == "DAV:" && root.local_name().as_ref() == "multistatus" =>
            {
                break
            }
            (_, Event::Decl(_) | Event::Comment(_) | Event::PI(_)) => continue,
            (_, Event::Text(s)) if s.as_ref().trim().is_empty() => continue,
            _ => return Err(ContractError::InvalidPackage),
        }
    }
    let listing: Listing =
        quick_xml::de::from_reader(body).map_err(|_| ContractError::InvalidPackage)?;
    let mut ids = std::collections::BTreeSet::new();
    for item in listing.responses {
        let Ok(url) = directory.join(item.href.trim()) else {
            continue;
        };
        let Some(raw) = url
            .path()
            .strip_prefix(directory.path())
            .and_then(|p| p.strip_suffix(".a2ssh-v2"))
        else {
            continue;
        };
        let Ok(id) = uuid::Uuid::parse_str(raw) else {
            continue;
        };
        if directory.join(&format!("{id}.a2ssh-v2")).as_ref() != Ok(&url) || id.is_nil() {
            continue;
        }
        ids.insert(BackupId::try_from(id)?);
    }
    Ok(ids.into_iter().collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_canonical_children_are_selected() {
        let id = BackupId::new();
        let dir = reqwest::Url::parse("https://dav.invalid/base/backups/").unwrap();
        let child = format!("{}.a2ssh-v2", id.as_uuid());
        let body = format!(
            r#"<?xml version="1.0"?><D:multistatus xmlns:D="DAV:">
            <D:response><D:href>/base/backups/</D:href></D:response>
            <D:response><D:href>/base/backups/{child}</D:href></D:response>
            <D:response><D:href>https://dav.invalid/base/backups/{child}</D:href></D:response>
            <D:response><D:href>https://other.invalid/base/backups/{}.a2ssh-v2</D:href></D:response>
            <D:response><D:href>../{}.a2ssh-v2</D:href></D:response>
        </D:multistatus>"#,
            BackupId::new().as_uuid(),
            BackupId::new().as_uuid()
        );
        assert_eq!(listed_ids(&dir, body.as_bytes()).unwrap(), [id]);
        assert!(listed_ids(&dir, b"<html/>").is_err());
    }
}
