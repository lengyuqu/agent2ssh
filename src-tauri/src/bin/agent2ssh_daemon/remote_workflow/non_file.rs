//! Instance-bound workflows backed by the selected daemon's existing handlers.
//! Their shared inventories, local environments and review state are global to
//! that daemon. Both the registration and the receiving identity must allow
//! unrestricted access before any of these operations can disclose or change it.

use super::*;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Operation {
    Read,
    Audit,
    Save,
    Delete,
    PlaybookPreview,
    PlaybookRun,
    SnippetRun,
    Broadcast,
    SessionOpen,
    SessionWrite,
    SessionRead,
    ResidentOpen,
    ResidentExec,
    ForwardAdd,
    ForwardControl,
    Approval,
    RejectApproval,
}

impl Operation {
    pub(super) fn parse(method: &Method, path: &str) -> Option<Self> {
        use Operation::*;
        let parts = path.split('/').collect::<Vec<_>>();
        let operation = match (method, parts.as_slice()) {
            (
                &Method::GET,
                ["gate" | "approvals" | "playbooks" | "snippets" | "sessions" | "resident-sessions"
                | "forwards" | "local-environments"]
                | ["playbooks", "documents" | "runs"]
                | ["forwards", "stats"]
                | ["sessions", "usage"],
            ) => Read,
            (&Method::GET, ["playbooks", "runs", id] | ["resident-sessions", id]) if uuid(id) => {
                Read
            }
            (&Method::GET, ["audit"] | ["audit", "export"]) => Audit,
            (&Method::GET, ["sessions", id, "read"]) if uuid(id) => SessionRead,
            (&Method::POST, ["playbooks" | "snippets"] | ["playbooks", "documents"]) => Save,
            (&Method::POST, ["playbooks", name, "dry-run"]) if named_segment(name) => {
                PlaybookPreview
            }
            (&Method::POST, ["playbooks", "run" | "runs"]) => PlaybookRun,
            (&Method::POST, ["snippets", "run"]) => SnippetRun,
            (&Method::POST, ["terminal", "broadcast"] | ["terminal", "broadcast", "preview"]) => {
                Broadcast
            }
            (&Method::POST, ["sessions"]) => SessionOpen,
            (&Method::POST, ["sessions", id, "write"]) if uuid(id) => SessionWrite,
            (&Method::POST, ["resident-sessions"]) => ResidentOpen,
            (&Method::POST, ["resident-sessions", id, "exec"]) if uuid(id) => ResidentExec,
            (&Method::POST, ["forwards"]) => ForwardAdd,
            (&Method::POST, ["forwards", "control"]) => ForwardControl,
            (&Method::POST, ["forwards", id, "start" | "stop"]) if uuid(id) => Delete,
            (&Method::POST, ["approvals", id, "approve"]) if uuid(id) => Approval,
            (&Method::POST, ["approvals", id, "reject"]) if uuid(id) => RejectApproval,
            (&Method::DELETE, ["playbooks" | "snippets", name]) if named_segment(name) => Delete,
            (&Method::DELETE, ["sessions" | "resident-sessions" | "forwards", id]) if uuid(id) => {
                Delete
            }
            _ => return None,
        };
        Some(operation)
    }

    fn queries(self) -> &'static [&'static str] {
        match self {
            Self::Audit => &[
                "host", "agent", "search", "decision", "since", "until", "limit", "format",
            ],
            Self::SessionRead => &["timeout_ms"],
            Self::ForwardAdd => &["via"],
            _ => &[],
        }
    }

    fn query(self, uri: &Uri) -> Result<Vec<(String, String)>, Failure> {
        let mut result = Vec::new();
        if let Some(query) = uri.query() {
            let query = reqwest::Url::parse(&format!("http://localhost/?{query}"))
                .map_err(|_| err(StatusCode::BAD_REQUEST, "Invalid workflow query"))?;
            for (key, value) in query.query_pairs() {
                if !self.queries().contains(&key.as_ref())
                    || result.iter().any(|(name, _)| name == &key)
                    || (key == "limit"
                        && !value
                            .parse::<usize>()
                            .is_ok_and(|n| (1..=5000).contains(&n)))
                {
                    return Err(err(StatusCode::BAD_REQUEST, "Unsupported workflow filter"));
                }
                result.push((key.into_owned(), value.into_owned()));
            }
        }
        if self == Self::SessionRead {
            result.push(("source".into(), SOURCE.into()));
        }
        Ok(result)
    }

    fn validate(self, body: &mut Value, hosts: &[Value]) -> Result<(), Failure> {
        use Operation::*;
        match self {
            PlaybookPreview => require_snapshot(body, "expected_playbook")?,
            PlaybookRun => {
                require_snapshot(body, "expected_playbook")?;
                require_snapshot(body, "expected_route")?;
                select_host(hosts, instruction_field(body, "host")?)?;
            }
            SnippetRun => {
                if body["preview"] != true {
                    require_snapshot(body, "expected_snippet")?;
                    array(body, "expected_routes")?;
                }
                for host in array(body, "hosts")? {
                    select_host(hosts, host.as_str().unwrap_or_default())?;
                }
            }
            Broadcast => {
                if body["all_or_nothing"] != true {
                    return Err(err(
                        StatusCode::BAD_REQUEST,
                        "Broadcast requires all-or-nothing authorization",
                    ));
                }
                for terminal in array(body, "targets")? {
                    select_host(hosts, instruction_field(terminal, "host")?)?;
                }
            }
            SessionOpen | ForwardAdd => {
                select_host(hosts, instruction_field(body, "host")?)?;
                if self == SessionOpen {
                    require_snapshot(body, "expected_route")?;
                    if !body["reuse_session_id"].is_null() {
                        return Err(err(
                            StatusCode::BAD_REQUEST,
                            "Open a new persistent session by its bound SSH route",
                        ));
                    }
                }
            }
            ResidentOpen => {
                if !agent2ssh::types::is_local_host(instruction_field(body, "host")?) {
                    return Err(err(
                        StatusCode::BAD_REQUEST,
                        "Select an environment on the selected daemon",
                    ));
                }
            }
            ForwardControl => {
                let action = instruction_field(body, "action")?;
                match action {
                    "save" | "save_current" => {
                        select_host(hosts, instruction_field(&body["rule"], "host")?)?;
                    }
                    "start" | "stop" | "restart" | "remove" | "probe" => (),
                    _ => {
                        return Err(err(
                            StatusCode::BAD_REQUEST,
                            "Unsupported forward operation",
                        ))
                    }
                }
            }
            Approval | RejectApproval if !body.is_null() => {
                let valid = body.as_object().is_some_and(|fields| {
                    fields.is_empty()
                        || (self == Approval
                            && fields.len() == 1
                            && fields.get("command").is_some_and(Value::is_string))
                });
                if !valid {
                    return Err(err(
                        StatusCode::BAD_REQUEST,
                        "An approval body must be empty or specify a replacement command for approval",
                    ));
                }
            }
            _ => (),
        }
        if matches!(
            self,
            PlaybookRun | SnippetRun | Broadcast | SessionWrite | ResidentOpen | ResidentExec
        ) {
            if body["force"] == true {
                return Err(err(
                    StatusCode::FORBIDDEN,
                    "Remote workflow cannot bypass approval",
                ));
            }
            if !body.is_object() {
                return Err(err(
                    StatusCode::BAD_REQUEST,
                    "Expected a workflow request object",
                ));
            }
            body["force"] = json!(false);
        }
        if matches!(
            self,
            PlaybookRun | SnippetRun | SessionOpen | SessionWrite | ResidentOpen | ResidentExec
        ) {
            body["source"] = json!(SOURCE);
        }
        Ok(())
    }

    fn consults_hosts(self) -> bool {
        matches!(
            self,
            Self::PlaybookRun
                | Self::SnippetRun
                | Self::Broadcast
                | Self::SessionOpen
                | Self::ForwardAdd
                | Self::ForwardControl
        )
    }
}

// URL parsers remove literal and percent-encoded dot segments. Preserve a
// single encoded name segment, including names containing percent or slash.
fn named_segment(segment: &str) -> bool {
    path_segment(&segment.to_ascii_lowercase().replace("%2e", "."))
}

fn array<'a>(body: &'a Value, key: &str) -> Result<&'a [Value], Failure> {
    body[key]
        .as_array()
        .filter(|rows| !rows.is_empty())
        .map(Vec::as_slice)
        .ok_or_else(|| err(StatusCode::BAD_REQUEST, "Select explicit workflow targets"))
}

fn require_snapshot(body: &Value, field: &str) -> Result<(), Failure> {
    if !body[field].is_object() {
        return Err(err(
            StatusCode::PRECONDITION_FAILED,
            "Preview the current definition before submitting",
        ));
    }
    Ok(())
}

pub(super) fn require_unrestricted(scope: &Option<DaemonScope>) -> Result<(), Failure> {
    if scope.is_some() {
        return Err(scoped());
    }
    Ok(())
}

fn scoped() -> Failure {
    coded(
        StatusCode::FORBIDDEN,
        "remote_workflow_scoped",
        "This remote workflow requires an unrestricted service registration and token.",
    )
}

pub(super) async fn check_access(target: &Target, instance: Uuid) -> Result<(), Failure> {
    require_unrestricted(&target.scope)?;
    let access = target.read("/remote-workflow/access", instance).await?;
    match access["non_file"].as_bool() {
        Some(true) => Ok(()),
        Some(false) => Err(scoped()),
        None => Err(coded(
            StatusCode::PRECONDITION_FAILED,
            "remote_workflow_non_file_unsupported",
            "The selected daemon does not support remote automation, sessions and review.",
        )),
    }
}

pub(super) async fn dispatch(
    operation: Operation,
    registration: Registration,
    target: Target,
    instance: Uuid,
    method: Method,
    original: &str,
    uri: &Uri,
    headers: &HeaderMap,
    body: &[u8],
) -> Result<Response, Failure> {
    check_access(&target, instance).await?;
    let query = operation.query(uri)?;
    let mut body = parse_body(body)?;
    let hosts = if operation.consults_hosts() {
        target.hosts(instance).await?
    } else {
        Vec::new()
    };
    operation.validate(&mut body, &hosts)?;
    if matches!(operation, Operation::Approval | Operation::RejectApproval) {
        super::super::require_approval_instance_for(headers, instance)?;
    }
    if operation == Operation::Approval && body["command"].is_string() {
        let health = target.read("/health", instance).await?;
        if !super::has_capability(&health, super::APPROVAL_REWRITE_CAPABILITY) {
            return Err(coded(
                StatusCode::PRECONDITION_FAILED,
                "remote_workflow_approval_rewrite_unsupported",
                "The selected daemon does not support approval rewrites through a registered service.",
            ));
        }
    }
    if operation == Operation::ForwardAdd {
        if let Some((_, via)) = query.iter().find(|(key, _)| key == "via") {
            select_host(&hosts, via)?;
        }
    }
    let is_read = method == Method::GET && operation != Operation::SessionRead;
    let mut request = target
        .bound_request(method, &format!("/{original}"), instance)?
        .timeout(Duration::from_secs(if is_read { 60 } else { 3600 }))
        .query(&query);
    if !body.is_null() {
        request = request.json(&body);
    }
    if let Some(trace) = headers.get("x-agent2ssh-trace-id") {
        request = request.header("x-agent2ssh-trace-id", trace);
    }
    if matches!(operation, Operation::Approval | Operation::RejectApproval) {
        request = request.header(
            super::super::EXPECTED_APPROVAL_INSTANCE,
            instance.to_string(),
        );
    }
    registration.still_selects(&target)?;
    let response = request.send().await.map_err(|_| transport_failed())?;
    http_response(response).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allows_only_exact_non_file_methods_and_segments() {
        let id = Uuid::nil();
        assert_eq!(
            Operation::parse(&Method::DELETE, &format!("forwards/{id}")),
            Some(Operation::Delete)
        );
        assert_eq!(
            Operation::parse(&Method::GET, &format!("sessions/{id}/read")),
            Some(Operation::SessionRead)
        );
        assert_eq!(
            Operation::parse(&Method::POST, "playbooks/deploy/dry-run"),
            Some(Operation::PlaybookPreview)
        );
        assert_eq!(
            Operation::parse(&Method::DELETE, "playbooks/with%2Fslash"),
            Some(Operation::Delete)
        );
        for (method, path) in [
            (Method::DELETE, "playbooks/%2e."),
            (Method::POST, "shutdown"),
            (Method::POST, "gate/pause"),
            (Method::PUT, "approval/mode"),
            (Method::GET, "secrets/status"),
            (Method::POST, "daemons/next/exec"),
            (Method::DELETE, "playbooks/../forwards"),
            (Method::GET, "sessions/not-a-uuid/read"),
            (Method::POST, "approvals/placeholder/approve"),
        ] {
            assert_eq!(Operation::parse(&method, path), None, "{method} {path}");
        }
    }

    #[test]
    fn query_validation_never_forwards_unlisted_or_duplicate_keys() {
        for input in [
            "/audit?token=abc",
            "/audit?host=a&host=b",
            "/audit?limit=5001",
        ] {
            assert!(Operation::Audit.query(&input.parse().unwrap()).is_err());
        }
        assert_eq!(
            Operation::Audit
                .query(&"/audit?search=a%2Bb&limit=20".parse().unwrap())
                .unwrap(),
            [
                ("search".into(), "a+b".into()),
                ("limit".into(), "20".into())
            ]
        );
    }

    #[test]
    fn forces_ordinary_approval_and_limits_targets_to_selected_inventory() {
        let hosts = [json!({"name":"remote"})];
        let mut request = json!({"playbook":"deploy","host":"remote","expected_playbook":{}, "expected_route":{}, "source":"desktop"});
        assert!(Operation::PlaybookRun
            .validate(&mut request, &hosts)
            .is_ok());
        assert_eq!(request["source"], SOURCE);
        assert_eq!(request["force"], false);
        request["force"] = true.into();
        assert!(Operation::PlaybookRun
            .validate(&mut request, &hosts)
            .is_err());
        assert!(Operation::SessionOpen
            .validate(&mut json!({"host":"elsewhere"}), &hosts)
            .is_err());
        assert!(Operation::Approval
            .validate(&mut json!({"command":"changed"}), &hosts)
            .is_ok());
        for body in [
            json!({"command": null}),
            json!({"command": false}),
            json!({"command":"changed", "force": true}),
            json!({"force": true}),
        ] {
            assert!(Operation::Approval
                .validate(&mut body.clone(), &hosts)
                .is_err());
        }
        assert!(Operation::RejectApproval
            .validate(&mut json!({"command":"changed"}), &hosts)
            .is_err());
        assert!(require_unrestricted(&Some(DaemonScope::default())).is_err());
    }
}
