use super::*;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Operation {
    Content,
    TreeEntries,
    TreeResolve,
    TreeMkdir,
    Batch,
    BatchResult,
    Ping,
    LocalExec,
    LocalRisk,
    TransferStart,
    TransferRead,
    TransferControl,
}

impl Operation {
    pub(super) fn parse(method: &Method, path: &str) -> Option<Self> {
        match (method, path) {
            (&Method::POST, "sftp/read" | "sftp/write") => Some(Self::Content),
            (&Method::POST, "sftp/entries") => Some(Self::TreeEntries),
            (&Method::POST, "sftp/file") => Some(Self::TreeResolve),
            (&Method::POST, "sftp/mkdir") => Some(Self::TreeMkdir),
            (&Method::POST, "sftp/batch") => Some(Self::Batch),
            (&Method::POST, "ping") => Some(Self::Ping),
            (&Method::POST, "local-exec") => Some(Self::LocalExec),
            (&Method::POST, "risk/check") => Some(Self::LocalRisk),
            (&Method::POST, "transfers") => Some(Self::TransferStart),
            (&Method::GET, "transfers") => Some(Self::TransferRead),
            (&Method::GET, _) if path.strip_prefix("transfers/").is_some_and(uuid) => {
                Some(Self::TransferRead)
            }
            (&Method::POST, _)
                if path
                    .strip_prefix("transfers/")
                    .and_then(|part| part.split_once('/'))
                    .is_some_and(|(id, control)| {
                        uuid(id) && matches!(control, "pause" | "resume")
                    }) =>
            {
                Some(Self::TransferControl)
            }
            (&Method::GET, _) if path.strip_prefix("sftp/batch/").is_some_and(uuid) => {
                Some(Self::BatchResult)
            }
            _ => None,
        }
    }

    fn validate(self, body: &mut Value, hosts: &[Value]) -> Result<(), Failure> {
        if matches!(
            self,
            Self::BatchResult | Self::TransferRead | Self::TransferControl
        ) {
            if !body.is_null() && body.as_object().is_none_or(|fields| !fields.is_empty()) {
                return Err(invalid("A receipt lookup does not accept a request body"));
            }
            return Ok(());
        }
        if !body.is_object() {
            return Err(invalid("Expected a workflow request object"));
        }
        match self {
            Self::Content | Self::TreeEntries => file_target(body, hosts)?,
            Self::TreeResolve => {
                file_target(body, hosts)?;
                if !matches!(body["action"].as_str(), Some("resolve" | "fingerprint")) {
                    return Err(invalid(
                        "Only read-only preview operations are available through the tree route",
                    ));
                }
            }
            Self::TreeMkdir => {
                file_target(body, hosts)?;
                if body["exclusive"] != true {
                    return Err(invalid("Remote tree creation requires an exclusive mkdir"));
                }
            }
            Self::Batch => {
                let items = array(body, "items", 32)?;
                for item in items {
                    file_target(item, hosts)?;
                    match instruction_field(item, "operation")? {
                        "read" | "write" | "ls" | "stat" | "file" | "mkdir" | "rename" | "rm"
                        | "rmdir" | "rm-rf" => (),
                        _ => return Err(invalid("Unsupported SSH file batch operation")),
                    }
                }
            }
            Self::Ping => {
                for host in array(body, "hosts", 100)? {
                    let name = host.as_str().ok_or_else(|| invalid("Invalid SSH host"))?;
                    select_host(hosts, name)?;
                }
                array(body, "expected_routes", 100)?;
                if !body["timeout_secs"].is_null()
                    && !body["timeout_secs"]
                        .as_u64()
                        .is_some_and(|n| (1..=60).contains(&n))
                {
                    return Err(invalid("Ping timeout must be between 1 and 60 seconds"));
                }
            }
            Self::LocalExec => {
                let host = instruction_field(body, "host")?;
                if !agent2ssh::types::is_local_host(host) {
                    return Err(invalid("Select an environment on the selected daemon"));
                }
                if !body["force"].is_null() && body["force"] != false {
                    return Err(err(
                        StatusCode::FORBIDDEN,
                        "Remote workflow cannot bypass approval",
                    ));
                }
                let container = host
                    .strip_prefix("local:")
                    .and_then(|rest| rest.split_once(':'))
                    .and_then(|(kind, _)| {
                        agent2ssh::container_runtime::ContainerRuntime::from_id(kind)
                    });
                if container.is_some() && !body["container_target"].is_object() {
                    return Err(invalid(
                        "Select a current container from discovery before running a command",
                    ));
                }
                body["force"] = json!(false);
            }
            Self::LocalRisk => {
                if !body["host"].is_null()
                    && !body["host"]
                        .as_str()
                        .is_some_and(agent2ssh::types::is_local_host)
                {
                    return Err(invalid("Select an environment on the selected daemon"));
                }
                // Risk checks accept only these fields and never run a command.
                *body = json!({"host": body["host"], "command": body["command"]});
                return Ok(());
            }
            Self::TransferStart => {
                if body["operation"] != "exchange" || body.get("local_path").is_some() {
                    return Err(invalid(
                        "Remote managed transfers require two SSH endpoints",
                    ));
                }
                select_host(hosts, instruction_field(body, "host")?)?;
                select_host(hosts, instruction_field(body, "destination_host")?)?;
                array(body, "expected_routes", 2)?;
            }
            Self::BatchResult | Self::TransferRead | Self::TransferControl => unreachable!(),
        }
        body["source"] = json!(SOURCE);
        Ok(())
    }
}

fn invalid(message: &'static str) -> Failure {
    err(StatusCode::BAD_REQUEST, message)
}

fn array<'a>(body: &'a Value, field: &str, max: usize) -> Result<&'a [Value], Failure> {
    body[field]
        .as_array()
        .filter(|rows| (1..=max).contains(&rows.len()))
        .map(Vec::as_slice)
        .ok_or_else(|| invalid("Missing or invalid workflow selection"))
}

fn file_target(body: &Value, hosts: &[Value]) -> Result<(), Failure> {
    let host = instruction_field(body, "host")?;
    select_host(hosts, host)?;
    if !body["expected_route"].is_object() {
        return Err(invalid(
            "An explicit SSH route is required for each file operation",
        ));
    }
    Ok(())
}

pub(super) fn check_scope(scope: &Option<DaemonScope>) -> Result<(), Failure> {
    if scope.is_none() {
        return Ok(());
    }
    Err(coded(
        StatusCode::FORBIDDEN,
        "remote_workflow_scoped",
        "Advanced remote operations require an unrestricted registration and token.",
    ))
}

async fn check_access(
    target: &Target,
    instance: Uuid,
    operation: &Operation,
    body: &Value,
) -> Result<(), Failure> {
    check_scope(&target.scope)?;
    let access = target.read("/remote-workflow/access", instance).await?;
    match access["advanced"].as_bool() {
        Some(true)
            if (*operation == Operation::TreeResolve && body["action"] == "fingerprint"
                || *operation == Operation::TransferStart && !body["directory_copy"].is_null())
                && access["managed_batch_preview"] != true =>
        {
            Err(coded(
                StatusCode::PRECONDITION_FAILED,
                "managed_batch_preview_unsupported",
                "Update the selected daemon before sending a bound directory transfer.",
            ))
        }
        Some(true)
            if matches!(
                operation,
                Operation::TreeEntries | Operation::TreeResolve | Operation::TreeMkdir
            ) && access["managed_exchange_tree"] != true =>
        {
            Err(coded(
                StatusCode::PRECONDITION_FAILED,
                "remote_exchange_tree_unsupported",
                "Update the selected daemon before previewing a directory exchange.",
            ))
        }
        Some(true) => Ok(()),
        Some(false) => Err(coded(
            StatusCode::FORBIDDEN,
            "remote_workflow_scoped",
            "Advanced remote operations require an unrestricted registration and token.",
        )),
        None => Err(coded(
            StatusCode::PRECONDITION_FAILED,
            "remote_workflow_advanced_unsupported",
            "The selected daemon does not support advanced remote operations.",
        )),
    }
}

pub(super) async fn dispatch(
    operation: Operation,
    registration: Registration,
    target: Target,
    instance: Uuid,
    method: Method,
    path: &str,
    uri: &Uri,
    headers: &HeaderMap,
    bytes: &[u8],
) -> Result<Response, Failure> {
    if uri.query().is_some() {
        return Err(invalid(
            "This remote operation does not accept query parameters",
        ));
    }
    let mut body = parse_body(bytes)?;
    check_access(&target, instance, &operation, &body).await?;
    let hosts = match operation {
        Operation::LocalExec
        | Operation::LocalRisk
        | Operation::BatchResult
        | Operation::TransferRead
        | Operation::TransferControl => Vec::new(),
        _ => target.hosts(instance).await?,
    };
    operation.validate(&mut body, &hosts)?;
    let mut request = target
        .bound_request(method, &format!("/{path}"), instance)?
        .timeout(Duration::from_secs(3600));
    if !body.is_null() {
        request = request.json(&body);
    }
    if let Some(trace) = headers.get("x-agent2ssh-trace-id") {
        request = request.header("x-agent2ssh-trace-id", trace);
    }
    registration.still_selects(&target)?;
    http_response(request.send().await.map_err(|_| transport_failed())?).await
}
