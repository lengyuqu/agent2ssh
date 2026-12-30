//! Harness-owned setup. Reports are local assertions, never inputs to the
//! adapter registry, MCP authentication, or filesystem operations.
use super::{recommended_mcp_command, resolve_path_command, write_config_atomic};
use crate::store;
use anyhow::{ensure, Context, Result};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Serialize)]
pub struct Prompts {
    pub mcp: String,
    pub skill: String,
    pub both: String,
    pub report: String,
}

pub fn prompts(english: bool) -> Prompts {
    let cli = crate::cli_path::bundled_cli_dir()
        .ok()
        .map(|dir| dir.join(format!("agent2ssh{}", std::env::consts::EXE_SUFFIX)))
        .filter(|p| p.is_file())
        .or_else(|| resolve_path_command("agent2ssh"))
        .map(|p| p.display().to_string())
        .unwrap_or_else(|| "agent2ssh".into());
    render(english, &cli, &recommended_mcp_command())
}

fn render(english: bool, cli: &str, mcp: &str) -> Prompts {
    // Pass paths as data. The harness knows its own shell and config format.
    let (intro, server, skill, finish, report) = if english {
        (
            "Set up Agent2SSH for yourself on this machine, at user scope. Identify your supported configuration format and location first. Use your own setup commands if available. Verify program paths and quote them for your shell. Back up before editing, preserve unrelated settings and existing bindings, and avoid duplicate entries. Ask before replacing conflicting or customized files. If unsupported or blocked, explain what is needed instead of guessing.",
            format!("MCP — Register the stdio server agent2ssh with no arguments. Program path: {mcp}\nCLI program path: {cli}\nPreserve a working binding. For a new entry in a private UTF-8 user config file, choose your stable <id> (1–64 lowercase letters, digits, _ or -). Replace <id> throughout. Set the server environment strings AGENT2SSH_SOURCE=guided-<id> and AGENT2SSH_BINDING_KEY=__AGENT2SSH_BIND_<id>__. Before reloading, run the CLI with arguments integrate bind <id> --config <absolute config file>. It fills the placeholder locally. Never print the file or key. If you cannot use a private text config, stop and explain. After reload check tools/list for ssh_exec and call ssh_load_tools with empty arguments for discovery. Only a successful call verifies the binding. Do not connect to hosts or run remote commands."),
            format!("Skill — CLI program path: {cli}\nRun it with arguments integrate skill install --dir <DIR>. Replace <DIR> with your absolute user skill directory ending in agent2ssh, not the parent. Check SKILL.md and references/ with integrate skill status --dir <DIR> --json and confirm your skill loader recognizes agent2ssh."),
            "Tell me what changed, how you verified each item, any reload or restart still needed, and how to undo it. Never print secrets.",
            format!("Also record each requested component separately on this machine. CLI program path: {cli}\nArguments: integrate report <id> <kind> <status>\nReplace all placeholders. Use your stable lowercase client ID (a-z, 0-9, _ or -, up to 64 characters), mcp or skill, and verified (confirmed by your loader), configured (written but unverified), or failed. Send no paths, logs or secrets. If reporting fails, tell me separately. Do not repeat setup."),
        )
    } else {
        (
            "请在本机为你自己接入 Agent2SSH，使用当前用户范围。先确认你支持的配置格式和位置，优先使用自己的配置命令。核对程序路径，按当前 shell 正确引用。修改前先备份，保留无关配置和已有绑定，避免重复添加。遇到冲突或自定义内容先询问。能力不支持或权限不足时说明原因和所需步骤，不要猜测路径。",
            format!("MCP — 注册名为 agent2ssh 的 stdio 服务，不传参数。程序路径为 {mcp}\nCLI 程序路径为 {cli}\n保留有效绑定。新接入时，选定稳定的客户端标识 <id>（1 至 64 位小写字母、数字、下划线或短横线），替换下文所有 <id>。在个人私有 UTF-8 配置文件中为该服务设置两个字符串环境变量 AGENT2SSH_SOURCE=guided-<id> 和 AGENT2SSH_BINDING_KEY=__AGENT2SSH_BIND_<id>__。重载前，用上述 CLI 执行 integrate bind <id> --config <配置文件绝对路径>，由它在本机填入占位符。不要输出文件内容或密钥。无法使用私有文本配置时请停止并说明原因。重载后检查 tools/list 中是否有 ssh_exec，并用空参数调用 ssh_load_tools 查询工具组。调用成功才算验证通过。不要连接主机或执行远程命令。"),
            format!("Skill — CLI 程序路径为 {cli}\n请传入参数 integrate skill install --dir <DIR>，将 <DIR> 替换为你用户级技能目录下以 agent2ssh 结尾的绝对路径，不能填父目录。用 integrate skill status --dir <DIR> --json 检查 SKILL.md 和 references/，并确认你的技能加载器能识别 agent2ssh。"),
            "请逐项说明修改位置、验证结果、还需重载或重启的步骤和撤销方法。不要输出任何密钥或凭据。",
            format!("请额外在本机逐项登记本次接入结果。CLI 程序路径为 {cli}\n参数为 integrate report <id> <kind> <status>\n替换所有占位符。id 用你稳定的客户端标识（小写字母、数字、下划线或短横线，最多 64 位），kind 取 mcp 或 skill，status 取 verified（已确认加载）、configured（已写入但未验证）或 failed（失败）。不要附加路径、日志或凭据。登记失败时单独告知我，不要重复安装。"),
        )
    };
    Prompts {
        mcp: format!("{intro}\n\n{server}\n\n{finish}"),
        skill: format!("{intro}\n\n{skill}\n\n{finish}"),
        both: format!("{intro}\n\n{server}\n\n{skill}\n\n{finish}"),
        report,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Mcp,
    Skill,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum Status {
    Configured,
    Verified,
    Failed,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Report {
    pub receipt: Uuid,
    pub id: String,
    pub kind: Kind,
    pub status: Status,
    pub updated: chrono::DateTime<Utc>,
}

const FILE: &str = "integration_reports.json";
const LOCK: &str = ".integration_reports.lock";

fn load() -> Result<Vec<Report>> {
    match std::fs::read(store::config_dir()?.join(FILE)) {
        Ok(bytes) => serde_json::from_slice(&bytes).context("invalid integration reports"),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e.into()),
    }
}

pub fn reports() -> Result<Vec<Report>> {
    let _lock = store::lock_config_file_shared(LOCK)?;
    load()
}

fn save(rows: &[Report]) -> Result<()> {
    write_config_atomic(
        &store::config_dir()?.join(FILE),
        &serde_json::to_vec_pretty(rows)?,
    )
}

fn check_id(id: &str) -> Result<()> {
    ensure!(
        (1..=64).contains(&id.len())
            && id
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-')),
        "expected a client id of 1–64 lowercase letters, digits, underscores or hyphens"
    );
    Ok(())
}

/// Only replace the reserved marker. No JSON/TOML/YAML adapter required and
/// no key ever crosses the clipboard, stdout or an argument boundary.
pub fn bind(id: &str, config: &std::path::Path) -> Result<()> {
    check_id(id)?;
    ensure!(
        config.is_absolute(),
        "expected an absolute config file path"
    );
    let config = config
        .canonicalize()
        .context("cannot resolve client config")?;
    let _lock = store::lock_config_file(".guided_bind.lock")?;
    let original = std::fs::read_to_string(&config).context("expected a UTF-8 config file")?;
    let source = format!("guided-{id}");
    let marker = format!("__AGENT2SSH_BIND_{id}__");
    ensure!(
        original.matches(&marker).count() == 1
            && original.contains("AGENT2SSH_SOURCE")
            && original.contains("AGENT2SSH_BINDING_KEY")
            && original
                .split(|c: char| !c.is_ascii_alphanumeric() && c != '_' && c != '-')
                .any(|part| part == source),
        "expected the matching guided source and exactly one binding placeholder"
    );
    crate::mcp_binding::bind_new_client(&source, |key| {
        ensure!(
            std::fs::read(&config)? == original.as_bytes(),
            "client config changed; review before continuing"
        );
        write_config_atomic(&config, original.replace(&marker, key).as_bytes())
    })
}

pub fn report(id: String, kind: Kind, status: Status) -> Result<Report> {
    check_id(&id)?;
    let _lock = store::lock_config_file(LOCK)?;
    let mut rows = load()?;
    rows.retain(|r| r.id != id || r.kind != kind);
    rows.insert(
        0,
        Report {
            receipt: Uuid::new_v4(),
            id,
            kind,
            status,
            updated: Utc::now(),
        },
    );
    save(&rows)?;
    Ok(rows.remove(0))
}

/// A refreshed report has a new receipt, so an old confirmation cannot remove it.
pub fn forget(receipt: Uuid) -> Result<bool> {
    let _lock = store::lock_config_file(LOCK)?;
    let mut rows = load()?;
    let Some(index) = rows.iter().position(|r| r.receipt == receipt) else {
        return Ok(false);
    };
    rows.remove(index);
    save(&rows)?;
    Ok(true)
}
