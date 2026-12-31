//! Authenticated WebDAV V2 packages. The material table stays within the
//! envelope and authorized storage adapters.

use std::io::{self, Write};

use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use crate::{
    backup_crypto::{open_with_magic, seal_with_magic, ENCRYPTED_MAGIC, ENVELOPE_OVERHEAD},
    webdav_sync::WebDavSyncMarker,
};

use super::contract::{
    ContractError, DatasetId, EncryptedPayload, PackageKind, ENVELOPE_MAGIC, MAX_PACKAGE_BYTES,
    SCHEMA_VERSION,
};

const DATASET_MAGIC_STEM: &[u8] = b"AGENT2SSH_ENCRYPTED_DATASET_V";
const V2_FRAME_BYTES: usize = ENVELOPE_MAGIC.len() + ENVELOPE_OVERHEAD;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum EnvelopeFormat {
    DatasetV2,
    LegacyEncrypted,
    LegacyCliMarker { schema_version: u32 },
}

/// Classify input for routing only. Classification does not authenticate a
/// dataset or validate a V1 snapshot or its referenced files.
pub(crate) fn detect_format(bytes: &[u8]) -> Result<EnvelopeFormat, ContractError> {
    check_size(bytes.len())?;
    if bytes.starts_with(ENVELOPE_MAGIC) {
        return check_frame_size(bytes, ENVELOPE_MAGIC, EnvelopeFormat::DatasetV2);
    }
    if bytes.starts_with(ENCRYPTED_MAGIC) {
        return check_frame_size(bytes, ENCRYPTED_MAGIC, EnvelopeFormat::LegacyEncrypted);
    }
    if bytes.len() >= ENVELOPE_MAGIC.len() && bytes.starts_with(DATASET_MAGIC_STEM) {
        return Err(ContractError::UnsupportedSchema);
    }
    let marker: WebDavSyncMarker =
        serde_json::from_slice(bytes).map_err(|_| ContractError::InvalidPackage)?;
    match marker.schema_version {
        1 | 2 => Ok(EnvelopeFormat::LegacyCliMarker {
            schema_version: marker.schema_version,
        }),
        0 => Err(ContractError::InvalidPackage),
        _ => Err(ContractError::UnsupportedSchema),
    }
}

fn check_frame_size(
    bytes: &[u8],
    magic: &[u8],
    format: EnvelopeFormat,
) -> Result<EnvelopeFormat, ContractError> {
    if bytes.len() < magic.len() + ENVELOPE_OVERHEAD {
        return Err(ContractError::InvalidPackage);
    }
    Ok(format)
}

#[cfg(test)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct PackageSizes {
    pub metadata_json_bytes: usize,
    pub material_json_bytes: usize,
    pub envelope_bytes: usize,
}

/// Safe aggregate counts for reporting a limit failure without showing any
/// material, individual lengths, paths, or IDs.
#[cfg(test)]
pub(crate) fn measure_payload(payload: &EncryptedPayload) -> Result<PackageSizes, ContractError> {
    let json_bytes = serialized_size(payload)?;
    let material_json_bytes = serialized_size(&payload.materials)?;
    Ok(PackageSizes {
        metadata_json_bytes: json_bytes - material_json_bytes,
        material_json_bytes,
        envelope_bytes: json_bytes + V2_FRAME_BYTES,
    })
}

pub(crate) fn encrypt_payload(
    password: &[u8],
    payload: &EncryptedPayload,
) -> Result<Vec<u8>, ContractError> {
    require_password(password)?;
    payload.validate()?;

    // Measure first so an over-limit package never allocates a JSON buffer
    // or reaches the encryption or transport layer.
    let json_bytes = serialized_size(payload)?;
    check_size(json_bytes)?;
    check_size(json_bytes + V2_FRAME_BYTES)?;

    let mut json = Zeroizing::new(Vec::with_capacity(json_bytes));
    serde_json::to_writer(&mut *json, payload).map_err(|_| ContractError::InvalidPackage)?;
    check_size(json.len())?;
    let envelope = seal_with_magic(ENVELOPE_MAGIC, password, &json)
        .map_err(|_| ContractError::InvalidPackage)?;
    check_size(envelope.len())?;
    Ok(envelope)
}

/// Open only the requested authenticated package. A join without a known
/// dataset ID uses None; a bound target supplies its saved ID.
pub(crate) fn decrypt_payload(
    password: &[u8],
    envelope: &[u8],
    expected_kind: PackageKind,
    expected_dataset: Option<DatasetId>,
) -> Result<EncryptedPayload, ContractError> {
    if detect_format(envelope)? != EnvelopeFormat::DatasetV2 {
        return Err(ContractError::MigrationRequired);
    }
    require_password(password)?;
    let json = open_with_magic(ENVELOPE_MAGIC, password, envelope)
        .map_err(|_| ContractError::AuthenticationFailed)?;
    check_size(json.len())?;
    let payload: EncryptedPayload =
        serde_json::from_slice(&json).map_err(|_| classify_json_error(&json))?;
    payload.validate()?;
    if payload.package_kind != expected_kind {
        return Err(ContractError::InvalidPackage);
    }
    if expected_dataset.is_some_and(|id| payload.dataset.dataset_id != id) {
        return Err(ContractError::TargetChanged);
    }
    Ok(payload)
}

/// Bind the transport's read-back check to the authenticated envelope.
/// Network code receives only identifiers, never the material table.
pub(crate) fn verifier(
    password: &[u8],
) -> impl Fn(
    &[u8],
    PackageKind,
    Option<DatasetId>,
) -> Result<super::remote::PackageIdentity, ContractError>
       + '_ {
    move |bytes, kind, expected| {
        let opened = decrypt_payload(password, bytes, kind, expected)?;
        Ok(super::remote::PackageIdentity {
            dataset_id: opened.dataset.dataset_id,
            commit_id: opened.dataset.commit.commit_id,
            operation_id: opened.dataset.commit.operation_id,
        })
    }
}

// A newer schema may introduce fields the frozen V2 type cannot decode.
// Only inspect its schema after successful authentication.
fn classify_json_error(json: &[u8]) -> ContractError {
    #[derive(Deserialize)]
    struct PayloadSchema {
        dataset: DatasetSchema,
    }

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct DatasetSchema {
        schema_version: u32,
    }

    match serde_json::from_slice::<PayloadSchema>(json) {
        Ok(payload) if payload.dataset.schema_version != SCHEMA_VERSION => {
            ContractError::UnsupportedSchema
        }
        _ => ContractError::InvalidPackage,
    }
}

/// Prepare a candidate for passphrase rotation without changing revisions,
/// touching the original package, or writing anything. The caller retains
/// the original and verifies conditional publication and new-passphrase
/// readback before switching the saved passphrase.
#[cfg(test)]
pub(crate) fn reencrypt_payload(
    old_password: &[u8],
    new_password: &[u8],
    envelope: &[u8],
    expected_kind: PackageKind,
    expected_dataset: Option<DatasetId>,
) -> Result<Vec<u8>, ContractError> {
    require_password(new_password)?;
    let payload = decrypt_payload(old_password, envelope, expected_kind, expected_dataset)?;
    encrypt_payload(new_password, &payload)
}

fn require_password(password: &[u8]) -> Result<(), ContractError> {
    if password.is_empty() {
        return Err(ContractError::NeedsCredentials);
    }
    Ok(())
}

fn check_size(bytes: usize) -> Result<(), ContractError> {
    if bytes > MAX_PACKAGE_BYTES {
        return Err(ContractError::PackageTooLarge);
    }
    Ok(())
}

#[derive(Default)]
struct ByteCounter(usize);

impl Write for ByteCounter {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0 += bytes.len();
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn serialized_size(value: &impl Serialize) -> Result<usize, ContractError> {
    let mut counter = ByteCounter::default();
    serde_json::to_writer(&mut counter, value).map_err(|_| ContractError::InvalidPackage)?;
    Ok(counter.0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        backup_crypto::{decrypt_backup, encrypt_backup},
        webdav_v2::contract::{BackupId, Dataset, ObjectKind, SecretMaterial},
    };
    use serde_json::{json, Value};
    use uuid::Uuid;

    const PASSWORD: &[u8] = b"wdv-05-test-password";

    fn fixture(package_kind: PackageKind) -> EncryptedPayload {
        let mut case: Value = serde_json::from_str(include_str!(
            "../../tests/fixtures/webdav_v2/contract/partial-conflict.json"
        ))
        .unwrap();
        let dataset: Dataset = serde_json::from_value(case["remote"].take()).unwrap();
        let credential = dataset
            .objects
            .iter()
            .find(|revision| revision.object.kind == ObjectKind::Credential)
            .unwrap()
            .object;
        EncryptedPayload {
            package_kind,
            dataset,
            materials: vec![SecretMaterial {
                object: credential,
                value: Uuid::new_v4().to_string(),
            }],
        }
    }

    fn assert_payload(expected: &EncryptedPayload, opened: &EncryptedPayload) {
        assert!(expected.dataset == opened.dataset);
        assert_eq!(expected.package_kind, opened.package_kind);
        assert_eq!(expected.materials.len(), opened.materials.len());
        for (left, right) in expected.materials.iter().zip(&opened.materials) {
            assert_eq!(left.object, right.object);
            assert!(left.value == right.value);
        }
    }

    #[test]
    fn fresh_ciphertext_preserves_all_data_and_revision_ids() {
        let head = PackageKind::SyncHead {};
        let payload = fixture(head);
        let first = encrypt_payload(PASSWORD, &payload).unwrap();
        let second = encrypt_payload(PASSWORD, &payload).unwrap();
        assert!(first != second);
        assert_eq!(detect_format(&first), Ok(EnvelopeFormat::DatasetV2));

        let secret = payload.materials[0].value.as_bytes();
        assert!(!first.windows(secret.len()).any(|window| window == secret));
        let sizes = measure_payload(&payload).unwrap();
        assert_eq!(sizes.envelope_bytes, first.len());
        assert_eq!(
            sizes.metadata_json_bytes + sizes.material_json_bytes + V2_FRAME_BYTES,
            first.len()
        );

        // Discovery can use no expected ID. Once bound, the ID is mandatory
        // input to the caller's verification.
        let opened = decrypt_payload(PASSWORD, &first, head, None).unwrap();
        assert_payload(&payload, &opened);
        let opened =
            decrypt_payload(PASSWORD, &second, head, Some(payload.dataset.dataset_id)).unwrap();
        assert_payload(&payload, &opened);
    }

    #[test]
    fn authenticates_kind_backup_id_and_bound_dataset() {
        let backup = PackageKind::Backup {
            backup_id: BackupId::new(),
        };
        let payload = fixture(backup);
        let envelope = encrypt_payload(PASSWORD, &payload).unwrap();
        let expected = Some(payload.dataset.dataset_id);

        assert_payload(
            &payload,
            &decrypt_payload(PASSWORD, &envelope, backup, expected).unwrap(),
        );
        assert_eq!(
            decrypt_payload(PASSWORD, &envelope, PackageKind::SyncHead {}, expected).err(),
            Some(ContractError::InvalidPackage)
        );
        let wrong_backup = PackageKind::Backup {
            backup_id: BackupId::new(),
        };
        assert_eq!(
            decrypt_payload(PASSWORD, &envelope, wrong_backup, expected).err(),
            Some(ContractError::InvalidPackage)
        );
        assert_eq!(
            decrypt_payload(PASSWORD, &envelope, backup, Some(DatasetId::new())).err(),
            Some(ContractError::TargetChanged)
        );
    }

    #[test]
    fn rejects_wrong_passphrase_tampering_and_relabeling() {
        let head = PackageKind::SyncHead {};
        let payload = fixture(head);
        let mut envelope = encrypt_payload(PASSWORD, &payload).unwrap();
        assert_eq!(
            decrypt_payload(b"wrong", &envelope, head, None).err(),
            Some(ContractError::AuthenticationFailed)
        );
        let legacy_prefix = [
            ENCRYPTED_MAGIC,
            envelope.strip_prefix(ENVELOPE_MAGIC).unwrap(),
        ]
        .concat();
        assert!(decrypt_backup(PASSWORD, &legacy_prefix).is_err());

        // The ciphertext body and tag both remain within a valid frame
        // after either mutation.
        envelope[V2_FRAME_BYTES] ^= 1;
        assert_eq!(
            decrypt_payload(PASSWORD, &envelope, head, None).err(),
            Some(ContractError::AuthenticationFailed)
        );
        envelope[V2_FRAME_BYTES] ^= 1;
        envelope.pop();
        assert_eq!(
            decrypt_payload(PASSWORD, &envelope, head, None).err(),
            Some(ContractError::AuthenticationFailed)
        );
    }

    #[test]
    fn distinguishes_truncated_frames_versions_and_authenticated_structure() {
        let head = PackageKind::SyncHead {};
        for truncated in [DATASET_MAGIC_STEM, ENVELOPE_MAGIC] {
            assert_eq!(
                decrypt_payload(PASSWORD, truncated, head, None).err(),
                Some(ContractError::InvalidPackage)
            );
        }
        let mut future = ENVELOPE_MAGIC.to_vec();
        *future.last_mut().unwrap() = b'3';
        future.resize(V2_FRAME_BYTES, 0);
        assert_eq!(
            decrypt_payload(PASSWORD, &future, head, None).err(),
            Some(ContractError::UnsupportedSchema)
        );

        let payload = fixture(head);
        let future_json = json!({
            "packageKind": head,
            "dataset": {"schemaVersion": 3, "fieldsFromAnotherVersion": []},
            "materials": []
        });
        let envelope =
            seal_with_magic(ENVELOPE_MAGIC, PASSWORD, future_json.to_string().as_bytes()).unwrap();
        assert_eq!(
            decrypt_payload(PASSWORD, &envelope, head, None).err(),
            Some(ContractError::UnsupportedSchema)
        );

        let missing = EncryptedPayload {
            materials: Vec::new(),
            ..payload
        };
        let json = Zeroizing::new(serde_json::to_vec(&missing).unwrap());
        let envelope = seal_with_magic(ENVELOPE_MAGIC, PASSWORD, &json).unwrap();
        assert_eq!(
            decrypt_payload(PASSWORD, &envelope, head, None).err(),
            Some(ContractError::InvalidPackage)
        );
        assert_eq!(
            encrypt_payload(PASSWORD, &missing).err(),
            Some(ContractError::InvalidPackage)
        );

        let mut unsupported = fixture(head);
        unsupported
            .dataset
            .required_features
            .push("future.v1".into());
        let json = Zeroizing::new(serde_json::to_vec(&unsupported).unwrap());
        let envelope = seal_with_magic(ENVELOPE_MAGIC, PASSWORD, &json).unwrap();
        assert_eq!(
            decrypt_payload(PASSWORD, &envelope, head, None).err(),
            Some(ContractError::UnsupportedFeature)
        );
    }

    #[test]
    fn enforces_exact_envelope_limit_and_counts_json_escaping() {
        let head = PackageKind::SyncHead {};
        let mut payload = fixture(head);
        payload.materials[0].value = "x".into();
        let initial = measure_payload(&payload).unwrap();
        payload.materials[0].value = "x".repeat(1 + MAX_PACKAGE_BYTES - initial.envelope_bytes);

        let mut envelope = encrypt_payload(PASSWORD, &payload).unwrap();
        assert_eq!(envelope.len(), MAX_PACKAGE_BYTES);
        assert_payload(
            &payload,
            &decrypt_payload(PASSWORD, &envelope, head, None).unwrap(),
        );
        envelope.push(0);
        assert_eq!(
            decrypt_payload(PASSWORD, &envelope, head, None).err(),
            Some(ContractError::PackageTooLarge)
        );

        payload.materials[0].value.push('"');
        let sizes = measure_payload(&payload).unwrap();
        assert_eq!(sizes.envelope_bytes, MAX_PACKAGE_BYTES + 2);
        assert_eq!(
            encrypt_payload(PASSWORD, &payload).err(),
            Some(ContractError::PackageTooLarge)
        );

        payload.materials[0].value = "x".repeat(MAX_PACKAGE_BYTES);
        assert_eq!(
            encrypt_payload(PASSWORD, &payload).err(),
            Some(ContractError::PackageTooLarge)
        );
    }

    #[test]
    fn recognizes_legacy_formats_without_applying_or_opening_them_as_v2() {
        let encrypted = encrypt_backup(PASSWORD, b"legacy bytes").unwrap();
        assert_eq!(
            detect_format(&encrypted),
            Ok(EnvelopeFormat::LegacyEncrypted)
        );
        assert_eq!(
            decrypt_payload(PASSWORD, &encrypted, PackageKind::SyncHead {}, None).err(),
            Some(ContractError::MigrationRequired)
        );

        for schema_version in [1, 2] {
            let marker = json!({
                "schema_version": schema_version,
                "global_version": 2,
                "sync_id": "fixture-cli-v1",
                "updated_at": "2030-01-01T12:00:00Z",
                "app_version": "redacted",
                "direction": "push",
                "files": [],
            });
            let bytes = serde_json::to_vec(&marker).unwrap();
            assert_eq!(
                detect_format(&bytes),
                Ok(EnvelopeFormat::LegacyCliMarker { schema_version })
            );
            assert_eq!(
                decrypt_payload(PASSWORD, &bytes, PackageKind::SyncHead {}, None).err(),
                Some(ContractError::MigrationRequired)
            );
        }
        assert_eq!(
            detect_format(br#"{"schema_version": 2}"#),
            Err(ContractError::InvalidPackage)
        );
    }

    #[test]
    fn rotation_keeps_recoverable_original_and_unchanged_payload() {
        let head = PackageKind::SyncHead {};
        let payload = fixture(head);
        let original = encrypt_payload(PASSWORD, &payload).unwrap();
        let expected = Some(payload.dataset.dataset_id);
        let new_password = b"wdv-05-rotated-test-password";

        assert_eq!(
            reencrypt_payload(b"wrong", new_password, &original, head, expected).err(),
            Some(ContractError::AuthenticationFailed)
        );
        assert_eq!(
            reencrypt_payload(PASSWORD, b"", &original, head, expected).err(),
            Some(ContractError::NeedsCredentials)
        );
        let candidate =
            reencrypt_payload(PASSWORD, new_password, &original, head, expected).unwrap();

        assert!(original != candidate);
        assert_payload(
            &payload,
            &decrypt_payload(PASSWORD, &original, head, expected).unwrap(),
        );
        assert_payload(
            &payload,
            &decrypt_payload(new_password, &candidate, head, expected).unwrap(),
        );
        assert_eq!(
            decrypt_payload(PASSWORD, &candidate, head, expected).err(),
            Some(ContractError::AuthenticationFailed)
        );
    }
}
