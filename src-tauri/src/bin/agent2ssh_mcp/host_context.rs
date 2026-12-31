use super::agent2ssh_mcp_output::{tool_success_formatted, OutputFormat};
use super::host_context_client::Operation;
use super::{McpError, McpTool};
use agent2ssh::host_context::{HostContextError, HostContextErrorCode as Code, HostContextResult};
use serde_json::{json, Value};

pub(super) async fn call(tool: McpTool, args: Value) -> Result<Value, McpError> {
    let outcome = dispatch(tool, args).await;
    match outcome {
        Ok((response, format)) => Ok(tool_success_formatted(false, response, 0, format)?),
        Err(error) => Ok(error_result(error)),
    }
}

async fn dispatch(tool: McpTool, args: Value) -> HostContextResult<(Value, OutputFormat)> {
    let format = OutputFormat::from_args(&args).map_err(|_| Code::InvalidRequest)?;
    let Value::Object(mut body) = args else {
        return Err(Code::InvalidRequest.into());
    };
    body.remove("output_format");
    let alias = body
        .remove("daemon_alias")
        .map(serde_json::from_value::<String>)
        .transpose()
        .map_err(|_| Code::InvalidRequest)?;
    let lookup = body.contains_key("request_id") || body.contains_key("operation");
    let body = Value::Object(body);

    let operation = match tool {
        McpTool::SshHostInfo if lookup => serde_json::from_value(body).map(Operation::Receipt),
        McpTool::SshHostInfo => serde_json::from_value(body).map(Operation::Info),
        McpTool::SshHostUpdate => serde_json::from_value(body).map(Operation::Patch),
        McpTool::SshMemorySearch => serde_json::from_value(body).map(Operation::Search),
        McpTool::SshMemoryRead => serde_json::from_value(body).map(Operation::Read),
        McpTool::SshMemoryWrite => serde_json::from_value(body).map(Operation::Write),
        McpTool::SshMemoryHistory => serde_json::from_value(body).map(Operation::History),
        _ => unreachable!("caller dispatches host context tools only"),
    }
    .map_err(|_| Code::InvalidRequest)?;
    Ok((operation.execute(alias.as_deref()).await?, format))
}

fn error_result(error: HostContextError) -> Value {
    let mut text = format!("Error [{}]", error.code.as_str());
    if error.code == Code::ResultUnknown {
        text.push_str(
            "\nLook up the original request with ssh_host_info using request_id and operation.",
        );
    }
    if let Some(revision) = &error.current_revision {
        text.push_str(&format!("\nCurrent revision: {revision}"));
    }
    json!({
        "isError": true,
        "content": [{"type": "text", "text": text}],
        "structuredContent": {"error": error}
    })
}
