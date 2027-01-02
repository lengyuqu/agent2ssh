//! Shared validation for host and group names.
//!
//! Names end up in audit rows, approval cards, terminal output and composite
//! keys, so C0 control characters (0x00-0x1F, which include ESC and BEL) and
//! DEL (0x7F) are rejected: they could inject terminal escape sequences. `:`
//! is rejected because it collides with the `local:<id>` environment syntax.

use anyhow::{anyhow, Result};

/// Validate a host or group name.
///
/// Rejects C0 control characters (0x00-0x1F) and DEL (0x7F), and rejects `:`.
pub fn validate_name(name: &str) -> Result<()> {
    for c in name.chars() {
        let code = c as u32;
        if code <= 0x1F || code == 0x7F {
            return Err(anyhow!(
                "name contains control character U+{code:04X}, which is not allowed in a name"
            ));
        }
    }
    if name.contains(':') {
        return Err(anyhow!("name contains ':', which is not allowed in a name"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_rejects_control_chars() {
        assert!(validate_name("normal-name").is_ok());
        assert!(validate_name("host_123").is_ok());
        assert!(validate_name("my host").is_ok()); // Space is allowed.

        // ESC (0x1B) must be rejected.
        assert!(validate_name("evil\x1bname").is_err());
        // BEL (0x07) must be rejected.
        assert!(validate_name("evil\x07name").is_err());
        // NUL (0x00) must be rejected.
        assert!(validate_name("evil\0name").is_err());
        // DEL (0x7F) must be rejected.
        assert!(validate_name("evil\x7fname").is_err());
        // Other C0 control chars.
        assert!(validate_name("evil\x01name").is_err());
        assert!(validate_name("evil\x1fname").is_err());
    }

    #[test]
    fn validate_rejects_colon() {
        assert!(validate_name("host:8080").is_err());
        assert!(validate_name("a:b:c").is_err());
        assert!(validate_name(":leading").is_err());
        assert!(validate_name("trailing:").is_err());
        // A single ':' alone.
        assert!(validate_name(":").is_err());
    }

    #[test]
    fn validate_allows_unicode() {
        // Characters above the C0 range are fine.
        assert!(validate_name("host-中文").is_ok());
        assert!(validate_name("host-émoji").is_ok());
    }
}
