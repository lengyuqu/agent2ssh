use super::privileged_task_client::{ManagedTask, TaskClient, TaskError, TaskRead};
use agent2ssh::privilege_contract::{OutputModeV1, PrivilegeMethodV1, PrivilegedTaskRequestV1};
use anyhow::Result;
use clap::{Args, Subcommand, ValueEnum};
use serde_json::Value;

#[derive(Clone, Copy, Debug, ValueEnum)]
enum Method {
    Sudo,
    Su,
}

#[derive(Clone, Copy, Debug, ValueEnum)]
enum OutputMode {
    Separate,
    Combined,
}

#[derive(Debug, Args)]
pub(super) struct ManagedExecArgs {
    /// Request a managed SSH task through the local daemon (method defaults to sudo)
    #[arg(long, requires = "request_id", conflicts_with_all = ["force", "stdin", "stdin_file", "plan", "max_output_bytes"])]
    pub privileged: bool,
    /// Stable ID for this operation and read-only recovery
    #[arg(long, requires = "privileged")]
    request_id: Option<String>,
    /// Select sudo or explicitly select su for this task
    #[arg(long, value_enum, requires = "privileged")]
    method: Option<Method>,
    /// Return the managed task ID without waiting
    #[arg(long, requires = "privileged")]
    background: bool,
    /// Require separate or combined business output
    #[arg(long, value_enum, requires = "privileged")]
    required_output_mode: Option<OutputMode>,
    /// Describe the expected side effect for the desktop review and audit
    #[arg(long, requires = "privileged")]
    side_effect: Option<String>,
}

impl ManagedExecArgs {
    pub async fn run(
        &self,
        alias: Option<&str>,
        mut request: PrivilegedTaskRequestV1,
        json: bool,
    ) -> Result<()> {
        check_route(alias)?;
        request.request_id = self.request_id.clone().expect("clap requires request_id");
        request.method = match self.method {
            Some(Method::Su) => PrivilegeMethodV1::Su,
            _ => PrivilegeMethodV1::Sudo,
        };
        request.required_output_mode = self.required_output_mode.map(|mode| match mode {
            OutputMode::Separate => OutputModeV1::Separate,
            OutputMode::Combined => OutputModeV1::Combined,
        });
        request.side_effect.clone_from(&self.side_effect);
        let task = TaskClient::local()?
            .submit(&request, !self.background)
            .await?;
        print_task(task, json, !self.background)
    }
}

#[derive(Debug, Subcommand)]
pub(super) enum ManagedTaskCommands {
    /// Show the original managed task and its current phase
    Status {
        task_id: String,
        #[arg(long)]
        json: bool,
    },
    /// Read the original managed task's output pages and next offsets as JSON
    Poll {
        task_id: String,
        #[arg(long, default_value_t = 0)]
        stdout_offset: u64,
        #[arg(long, default_value_t = 0)]
        stderr_offset: u64,
        #[arg(long, default_value_t = 16384, value_parser = clap::value_parser!(u64).range(1..=65536))]
        max_bytes: u64,
    },
    /// Read the result or terminal error for the original managed task
    Result {
        task_id: String,
        #[arg(long)]
        json: bool,
    },
    /// Request cancellation and show the resulting status
    Stop {
        task_id: String,
        #[arg(long)]
        json: bool,
    },
    /// Recover a retained managed task after acknowledgement loss (read-only)
    Lookup {
        request_id: String,
        #[arg(long)]
        json: bool,
    },
}

impl ManagedTaskCommands {
    pub async fn run(&self, alias: Option<&str>) -> Result<()> {
        check_route(alias)?;
        let (id, read, json) = match self {
            Self::Lookup { request_id, json } => {
                let task =
                    TaskClient::lookup(request_id, &agent2ssh::source_from_transport()).await?;
                return print_task(task, *json, false);
            }
            Self::Status { task_id, json } => (task_id, TaskRead::Status, *json),
            Self::Poll {
                task_id,
                stdout_offset,
                stderr_offset,
                max_bytes,
            } => (
                task_id,
                TaskRead::Poll {
                    stdout_offset: *stdout_offset,
                    stderr_offset: *stderr_offset,
                    max_bytes: *max_bytes,
                },
                true,
            ),
            Self::Result { task_id, json } => (task_id, TaskRead::Result, *json),
            Self::Stop { task_id, json } => (task_id, TaskRead::Stop, *json),
        };
        let value = TaskClient::local()?.task(id, read).await?;
        let task = ManagedTask::parse(&value).ok_or_else(|| TaskError::unknown_task(id))?;
        print_task(task, json, matches!(read, TaskRead::Result))
    }
}

fn check_route(alias: Option<&str>) -> Result<(), TaskError> {
    if super::remote_alias(alias).is_some() {
        return Err(TaskError::unsupported_local_only());
    }
    Ok(())
}

fn print_task(task: ManagedTask, json: bool, report_result: bool) -> Result<()> {
    if report_result {
        if let Some(error) = task.failure() {
            return Err(error.into());
        }
    }
    let payload = task.into_payload();
    if json {
        println!("{}", serde_json::to_string_pretty(&payload)?);
    } else if let Some(exit_code) = payload["result"]["exit_code"]
        .as_i64()
        .filter(|_| report_result)
    {
        print!(
            "{}",
            payload["result"]["stdout"].as_str().unwrap_or_default()
        );
        eprint!(
            "{}",
            payload["result"]["stderr"].as_str().unwrap_or_default()
        );
        std::process::exit(exit_code as i32);
    } else {
        let display = |value: &Value| value.as_str().unwrap_or_default().to_owned();
        let id = display(&payload["task_id"]);
        print!("Task {id} is {}", display(&payload["status"]));
        if let Some(phase) = payload["phase"].as_str() {
            print!(" ({phase})");
        }
        if let Some(code) = payload["error"]["code"].as_str() {
            print!(" [{code}]");
        }
        println!(
            ". Business command started: {}. Outcome unknown: {}.",
            display(&payload["command_started"]),
            payload["outcome_unknown"]
        );
        if let Some(expiry) = payload["waiting_user_until"].as_str() {
            println!("Desktop verification expires at {expiry}.");
        }
        if let Some(next_action) = payload["next_action"].as_str() {
            println!("{next_action}");
        }
        println!("Query the original task with agent2ssh task status {id}.");
    }
    Ok(())
}
