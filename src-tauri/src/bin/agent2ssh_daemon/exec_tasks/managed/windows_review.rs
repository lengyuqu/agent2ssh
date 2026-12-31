//! A per-request native dialog. The worker owns the window and its message
//! loop. Dropping the review lease (cancel, timeout, plan change) closes it.
use super::{Code, DesktopApprovalViewV1};
use agent2ssh::types::RiskLevel;
use std::ptr::null_mut;
use tokio::sync::oneshot;
use windows_sys::Win32::{
    Foundation::{HWND, LPARAM, WPARAM},
    System::LibraryLoader::GetModuleHandleW,
    UI::WindowsAndMessaging::*,
};

pub(super) fn open(
    view: &DesktopApprovalViewV1,
    method: &str,
) -> Result<oneshot::Receiver<bool>, Code> {
    let plan = &view.preview.plan;
    let risk = match view.preview.effective_risk {
        RiskLevel::Low => "低",
        RiskLevel::Medium => "中",
        RiskLevel::High => "高",
        RiskLevel::Blocked => return Err(Code::PolicyDenied),
    };
    let mut details = format!(
        "主机　{}\r\n账户　{} → root ({method})\r\n来源　{}　　风险　{risk}　　有效至　{}",
        plan.host,
        plan.login_account,
        plan.source,
        view.expires_at
            .with_timezone(&chrono::Local)
            .format("%H:%M:%S")
    );
    for (label, field) in [
        ("原因", &plan.reason),
        ("工单", &plan.change_id),
        ("影响", &plan.side_effect),
    ] {
        if let Some(value) = field {
            details.push_str(&format!("\r\n{label}　{value}"));
        }
    }
    details.push_str("\r\n\r\n命令\r\n");
    details.push_str(&plan.command);
    if details.contains('\0') {
        return Err(Code::PlanChanged);
    }
    let title = format!("Agent2SSH · {method} · 单次提权审批");
    let (send, receive) = oneshot::channel();
    std::thread::Builder::new()
        .name("managed-review".into())
        .spawn(move || {
            if send.is_closed() {
                return;
            }
            let template = dialog_template(&title);
            let state = State {
                text: details.encode_utf16().chain([0]).collect(),
                send,
            };
            // DialogBox runs synchronously. Both the DWORD-aligned template
            // and the immutable state outlive every callback on this thread.
            let result = unsafe {
                DialogBoxIndirectParamW(
                    GetModuleHandleW(std::ptr::null()),
                    template.as_ptr().cast(),
                    null_mut(),
                    Some(handle),
                    &state as *const State as LPARAM,
                )
            };
            if result != -1 {
                let _ = state.send.send(result == IDYES as isize);
            }
        })
        .map_err(|_| Code::DaemonUnavailable)?;
    Ok(receive)
}

struct State {
    text: Vec<u16>,
    send: oneshot::Sender<bool>,
}

const DETAILS: i32 = 101;

unsafe extern "system" fn handle(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> isize {
    match msg {
        WM_INITDIALOG => {
            let state = &*(l as *const State);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, l);
            let edit = GetDlgItem(hwnd, DETAILS);
            if state.send.is_closed()
                || SetWindowTextW(edit, state.text.as_ptr()) == 0
                || GetWindowTextLengthW(edit) as usize + 1 != state.text.len()
                || SetTimer(hwnd, 1, 200, None) == 0
            {
                EndDialog(hwnd, IDCANCEL as isize);
            }
            1
        }
        WM_TIMER => {
            let state = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const State;
            if state.is_null() || (*state).send.is_closed() {
                EndDialog(hwnd, IDCANCEL as isize);
            }
            1
        }
        WM_COMMAND if w == IDYES as usize && l != 0 && l as HWND == GetDlgItem(hwnd, IDYES) => {
            EndDialog(hwnd, IDYES as isize);
            1
        }
        WM_CLOSE | WM_COMMAND if msg == WM_CLOSE || w == IDCANCEL as usize => {
            EndDialog(hwnd, IDCANCEL as isize);
            1
        }
        _ => 0,
    }
}

// Standard DLGTEMPLATE followed by four DLGITEMTEMPLATEs in dialog units.
// Let the dialog manager scale the font, wrap long commands in a scrollable
// read-only edit, and place initial focus and the default action on Deny.
fn dialog_template(title: &str) -> Vec<u32> {
    let style = WS_POPUP | WS_CAPTION | WS_SYSMENU | (DS_CENTER | DS_SETFONT) as u32;
    let mut words = vec![
        style as u16,
        (style >> 16) as u16,
        0,
        0,
        4,
        0,
        0,
        322,
        184,
        0,
        0,
    ];
    words.extend(title.encode_utf16().chain([0, 10]));
    words.extend("Microsoft YaHei UI".encode_utf16().chain([0]));
    let mut item = |id: i32, class: u16, flags: u32, rect: [u16; 4], text: &str| {
        if words.len() % 2 != 0 {
            words.push(0);
        }
        let style = WS_VISIBLE | WS_CHILD | flags;
        words.extend([style as u16, (style >> 16) as u16, 0, 0]);
        words.extend(rect);
        words.extend([id as u16, 0xffff, class]);
        words.extend(text.encode_utf16().chain([0, 0]));
    };
    item(
        100,
        0x82,
        0,
        [10, 9, 302, 14],
        "允许在远程主机上以 root 身份执行以下命令吗？",
    );
    item(
        IDCANCEL,
        0x80,
        WS_TABSTOP | BS_DEFPUSHBUTTON as u32,
        [166, 154, 62, 20],
        "拒绝",
    );
    item(IDYES, 0x80, WS_TABSTOP, [234, 154, 78, 20], "仅批准本次");
    item(
        DETAILS,
        0x81,
        WS_TABSTOP | WS_BORDER | WS_VSCROLL | (ES_MULTILINE | ES_READONLY) as u32,
        [10, 26, 302, 120],
        "",
    );
    words
        .chunks(2)
        .map(|pair| u32::from(pair[0]) | (u32::from(*pair.get(1).unwrap_or(&0)) << 16))
        .collect()
}
