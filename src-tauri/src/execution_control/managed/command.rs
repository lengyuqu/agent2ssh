//! V1 supports a single literal command without shell composition. This is
//! a check on the request shape. Host/method support remains a separate gate.

use crate::{privilege_contract::PrivilegeMethodV1, sanitize::analyze_command};

/// Stable policy forms. Sudo keeps the ordinary "sudo <operation>" spelling
/// so existing sudo approval patterns still match. The transport consumes
/// the structured method and business command, never this review text.
pub(super) fn policy_form(method: PrivilegeMethodV1, business: &str) -> String {
    match method {
        PrivilegeMethodV1::Sudo => format!("sudo {business}"),
        PrivilegeMethodV1::Su => {
            format!("su -c '{}' root", business.replace('\'', "'\\''"))
        }
    }
}

pub(super) fn is_supported(command: &str) -> bool {
    if command.trim().is_empty() || command.chars().any(char::is_control) {
        return false;
    }
    let mut parser = tree_sitter::Parser::new();
    if parser
        .set_language(&tree_sitter_bash::LANGUAGE.into())
        .is_err()
    {
        return false;
    }
    let Some(tree) = parser.parse(command, None) else {
        return false;
    };
    let root = tree.root_node();
    let text = command.trim();
    let Some(invocation) = root.child(0) else {
        return false;
    };
    if root.has_error()
        || root.child_count() != 1
        || invocation.kind() != "command"
        || invocation.utf8_text(command.as_bytes()).ok() != Some(text)
    {
        return false;
    }
    let Some(head) = invocation.child_by_field_name("name") else {
        return false;
    };
    let Ok(program) = head.utf8_text(command.as_bytes()) else {
        return false;
    };
    if !is_literal_word(program) || program.starts_with('-') || is_indirect(program) {
        return false;
    }

    let mut cursor = invocation.walk();
    invocation.children(&mut cursor).all(|node| {
        if node == head {
            return true;
        }
        let Ok(argument) = node.utf8_text(command.as_bytes()) else {
            return false;
        };
        match node.kind() {
            "word" | "number" => is_literal_word(argument),
            "raw_string" => true,
            "string" => !argument.contains(['$', '`', '\\']),
            _ => false,
        }
    }) && analyze_command(command).shape.is_none()
}

fn is_literal_word(text: &str) -> bool {
    !text.is_empty()
        && text
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"/._-=:,+@%".contains(&byte))
}

fn is_indirect(program: &str) -> bool {
    let name = program
        .rsplit('/')
        .next()
        .unwrap_or(program)
        .to_ascii_lowercase();
    matches!(
        name.as_str(),
        "" | "."
            | "alias"
            | "awk"
            | "bash"
            | "busybox"
            | "command"
            | "csh"
            | "dash"
            | "doas"
            | "env"
            | "eval"
            | "exec"
            | "expect"
            | "find"
            | "fish"
            | "gawk"
            | "ksh"
            | "lua"
            | "mawk"
            | "newgrp"
            | "nice"
            | "nohup"
            | "node"
            | "perl"
            | "pkexec"
            | "pwsh"
            | "ruby"
            | "run0"
            | "runuser"
            | "setpriv"
            | "sh"
            | "source"
            | "ssh"
            | "su"
            | "sudo"
            | "sudoedit"
            | "systemd-run"
            | "tcsh"
            | "time"
            | "timeout"
            | "unshare"
            | "xargs"
            | "zsh"
    ) || ["python", "php", "powershell", "nodejs"]
        .iter()
        .any(|prefix| name.starts_with(prefix))
}
