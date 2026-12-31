use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use hmac::{Hmac, KeyInit, Mac};
use serde::Serialize;
use sha2::Sha256;
use uuid::Uuid;

use super::super::{HostContextErrorCode as Code, HostContextResult};

type HmacSha256 = Hmac<Sha256>;

/// Pages use a position in an append-only sequence. New writes can append
/// without shifting a continuation into already visited entries or revisions.
pub(super) struct Page {
    auth: HmacSha256,
    limit: usize,
}

impl Page {
    pub fn new(key: Uuid, scope: impl Serialize, limit: u16) -> HostContextResult<Self> {
        let mut auth =
            HmacSha256::new_from_slice(key.as_bytes()).expect("HMAC accepts any key size");
        auth.update(&serde_json::to_vec(&scope).map_err(|_| Code::DataUnavailable)?);
        Ok(Self {
            auth,
            limit: limit.into(),
        })
    }

    fn position(&self, cursor: &str) -> HostContextResult<usize> {
        // The token has an eight-byte position followed by a full SHA-256 MAC.
        if cursor.len() != 54 {
            return Err(Code::InvalidRequest.into());
        }
        let raw = URL_SAFE_NO_PAD
            .decode(cursor)
            .map_err(|_| Code::InvalidRequest)?;
        let (position, tag) = raw.split_at_checked(8).ok_or(Code::InvalidRequest)?;
        let mut auth = self.auth.clone();
        auth.update(position);
        auth.verify_slice(tag).map_err(|_| Code::InvalidRequest)?;
        let position: [u8; 8] = position.try_into().map_err(|_| Code::InvalidRequest)?;
        usize::try_from(u64::from_be_bytes(position)).map_err(|_| Code::InvalidRequest.into())
    }

    fn cursor(&self, position: usize) -> String {
        let position = (position as u64).to_be_bytes();
        let mut auth = self.auth.clone();
        auth.update(&position);
        let mut raw = [0u8; 40];
        raw[..8].copy_from_slice(&position);
        raw[8..].copy_from_slice(&auth.finalize().into_bytes());
        URL_SAFE_NO_PAD.encode(raw)
    }

    pub fn collect<T>(
        &self,
        cursor: Option<&str>,
        len: usize,
        mut item: impl FnMut(usize) -> Option<T>,
    ) -> HostContextResult<(Vec<T>, Option<String>)> {
        let before = cursor
            .map(|cursor| self.position(cursor))
            .transpose()?
            .unwrap_or(len);
        if before > len {
            return Err(Code::InvalidRequest.into());
        }
        let mut rows = Vec::with_capacity(self.limit);
        let mut next_position = before;
        for index in (0..before).rev() {
            let Some(row) = item(index) else { continue };
            if rows.len() == self.limit {
                return Ok((rows, Some(self.cursor(next_position))));
            }
            rows.push(row);
            next_position = index;
        }
        Ok((rows, None))
    }
}
