//! Source-level contract pins for F27 route-bound SFTP content endpoints.
//! The real daemon + real sshd execution lives in `sftp_bound_route_e2e.rs`.

fn handler_slice<'a>(daemon: &'a str, start: &str, end: &str) -> &'a str {
    let from = daemon
        .find(start)
        .unwrap_or_else(|| panic!("missing handler signature {start}"));
    let rest = &daemon[from..];
    let to = rest
        .find(end)
        .unwrap_or_else(|| panic!("missing boundary {end} after {start}"));
    &rest[..to]
}

#[test]
fn sftp_content_handlers_validate_route_before_and_after_preflight_and_use_snapshot() {
    let daemon = include_str!("../src/bin/agent2ssh-daemon.rs");
    let cases = [
        (
            "async fn sftp_read_content(",
            "async fn sftp_write_content(",
            "sftp_read_content_core_with_snapshot",
        ),
        (
            "async fn sftp_write_content(",
            "async fn sftp_file_operation(",
            "sftp_write_content_core_with_snapshot",
        ),
    ];
    for (start, end, snapshot_fn) in cases {
        let body = handler_slice(daemon, start, end);
        let first_validate = body
            .find("validate_routes(")
            .expect("pre-preflight validate_routes present");
        let preflight = body
            .find("preflight_guarded_request(")
            .expect("shared preflight present");
        let second_validate = body[first_validate + 1..]
            .find("validate_routes(")
            .map(|offset| first_validate + 1 + offset)
            .expect("post-preflight validate_routes present");
        let snapshot_call = body
            .find(snapshot_fn)
            .expect("snapshot core function called on bound path");

        assert!(
            first_validate < preflight
                && preflight < second_validate
                && second_validate < snapshot_call,
            "{start}: expected order validate -> preflight -> validate -> snapshot core: {body}"
        );
        assert!(
            body.contains("StatusCode::CONFLICT"),
            "{start}: route mismatch must return 409 Conflict"
        );
        assert!(
            body.contains("route_changed") && body.contains("append_operation_audit"),
            "{start}: post-approval route change must record an audit entry with route_changed code"
        );
        assert!(
            body.contains("SftpWriteRequest") || !start.contains("sftp_write_content("),
            "write handler must decode SftpWriteRequest so expected_sha256/append/verify travel intact"
        );
    }
}

#[test]
fn bound_route_capability_and_openapi_entries_stay_aligned() {
    let daemon = include_str!("../src/bin/agent2ssh-daemon.rs");
    assert!(
        handler_slice(daemon, "async fn health()", "async fn metrics()")
            .contains("\"sftp.content.bound_route\""),
        "/health must advertise sftp.content.bound_route"
    );

    let spec = include_str!("../../docs/api.yaml");
    for path in ["/sftp/read", "/sftp/write"] {
        let start = spec
            .find(&format!("  {path}:\n"))
            .expect("path in api.yaml");
        let rest = &spec[start..];
        let block = &rest[..rest[4..]
            .find("\n  /")
            .map(|i| i + 5)
            .unwrap_or(rest.len() - 4)];
        assert!(
            block.contains("expected_route:"),
            "{path} documents expected_route"
        );
        assert!(
            block.contains("\"409\":"),
            "{path} documents 409 for route_changed"
        );
        assert!(
            block.contains("sftp.content.bound_route"),
            "{path} names capability in description"
        );
    }
}

#[test]
fn sftp_error_codes_separate_conflict_missing_permission_and_connection_loss() {
    use agent2ssh::types::{SftpOperationError, SFTP_CONTENT_MAX_BYTES};
    assert_eq!(SFTP_CONTENT_MAX_BYTES, 5_242_880);

    for reason in [
        "remote file content conflict: /srv/a.txt",
        "remote file creation or replacement conflict: /srv/a.txt",
        "remote file permissions changed before replacement",
        "remote file metadata changed before reading: /srv/a.txt",
    ] {
        let error = SftpOperationError {
            operation: "write".into(),
            path: "/srv/a.txt".into(),
            target_path: None,
            status_code: None,
            reason: reason.into(),
        };
        assert_eq!(error.code(), "sftp_conflict", "reason {reason}");
    }

    for (status, expected) in [
        (2, "sftp_not_found"),
        (3, "sftp_permission_denied"),
        (6, "sftp_connection_lost"),
        (7, "sftp_connection_lost"),
    ] {
        let error = SftpOperationError {
            operation: "write".into(),
            path: "/srv/a.txt".into(),
            target_path: None,
            status_code: Some(status),
            reason: "transport status".into(),
        };
        assert_eq!(error.code(), expected);
    }
}
