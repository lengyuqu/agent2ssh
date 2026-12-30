//! One-shot use of a saved host credential by a verified task or a local
//! desktop gesture. The daemon owns this service. The channel integration
//! must hold the current task or terminal's input boundary during delivery.

use std::{
    collections::HashMap,
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};

use tokio::time::Instant;
use uuid::Uuid;

use crate::{
    execution_control::managed::{AuthorizedManagedOperation, ManagedContext},
    privilege_contract::{OperationIdentityV1, OperationPlanV1, PrivilegeMethodV1, SaveTargetV1},
    types::RiskLevel,
};

pub use crate::store::host_privilege::{HostCredentialBinding, HostCredentialError};

pub mod native;

const ACTION_WINDOW: Duration = Duration::from_secs(120);
const RECEIPT_WINDOW: Duration = Duration::from_secs(300);
const MAX_LIVE_ACTIONS: usize = 4096;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CredentialUseStatus {
    Pending,
    Missing,
    Unavailable,
    Stale,
    Expired,
    Cancelled,
    NotSent,
    Sent,
    Unknown,
}

impl From<HostCredentialError> for CredentialUseStatus {
    fn from(error: HostCredentialError) -> Self {
        match error {
            HostCredentialError::Missing => Self::Missing,
            HostCredentialError::Unavailable => Self::Unavailable,
            HostCredentialError::Stale => Self::Stale,
        }
    }
}

impl CredentialUseStatus {
    fn audit_label(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Missing => "missing",
            Self::Unavailable => "unavailable",
            Self::Stale => "stale",
            Self::Expired => "expired",
            Self::Cancelled => "cancelled",
            Self::NotSent => "not_sent",
            Self::Sent => "sent",
            Self::Unknown => "unknown",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DeliveryReceipt {
    NotSent,
    Sent,
    Unknown,
}

impl From<DeliveryReceipt> for CredentialUseStatus {
    fn from(delivery: DeliveryReceipt) -> Self {
        match delivery {
            DeliveryReceipt::NotSent => Self::NotSent,
            DeliveryReceipt::Sent => Self::Sent,
            DeliveryReceipt::Unknown => Self::Unknown,
        }
    }
}

/// Only a protected transport in this library can supply the sink. This
/// type has no public constructor and its input cannot return to its caller.
pub struct ProtectedCredentialReceiver<'a> {
    pub(crate) endpoint: Context,
    pub(crate) send: Box<dyn FnOnce(&str) -> DeliveryReceipt + 'a>,
}

#[derive(Clone, PartialEq, Eq)]
pub struct TaskCredentialContext {
    instance_id: String,
    principal: String,
    task_id: String,
    plan_id: String,
    execution_channel: Uuid,
    host: HostCredentialBinding,
    purpose: SaveTargetV1,
    plan: OperationPlanV1,
    auth_deadline: Instant,
}

impl TaskCredentialContext {
    /// This requires an AUTH-06 authorization. The worker must call recheck
    /// and validate the live channel and positively identified account
    /// challenge under its own task guard.
    pub async fn authorized(
        permit: &AuthorizedManagedOperation,
        current: &ManagedContext,
        principal: &str,
        execution_channel: Uuid,
        host: HostCredentialBinding,
        verified_account: &str,
        auth_deadline: Instant,
    ) -> Result<Self, CredentialUseStatus> {
        let audit = permit.audit();
        let purpose = account_purpose(&audit.plan, &host, verified_account)?;
        if current.credential_revision != host.revision()
            || principal.is_empty()
            || execution_channel.is_nil()
        {
            return Err(CredentialUseStatus::Stale);
        }
        permit
            .recheck(current)
            .await
            .map_err(|_| CredentialUseStatus::Stale)?;
        Ok(Self {
            instance_id: audit.daemon_instance_id.clone(),
            principal: principal.to_owned(),
            task_id: audit.task_id.clone(),
            plan_id: audit.plan_id.to_string(),
            execution_channel,
            host,
            purpose,
            plan: audit.plan.clone(),
            auth_deadline,
        })
    }

    pub(super) fn matches_prompt(
        &self,
        instance: &str,
        task: &str,
        plan_id: &str,
        plan: &OperationPlanV1,
    ) -> bool {
        self.instance_id == instance
            && self.task_id == task
            && self.plan_id == plan_id
            && &self.plan == plan
    }

    pub(super) fn host(&self) -> &HostCredentialBinding {
        &self.host
    }

    pub(super) fn purpose(&self) -> SaveTargetV1 {
        self.purpose
    }

    pub(super) fn deadline(&self) -> Instant {
        self.auth_deadline
    }
}

fn account_purpose(
    plan: &OperationPlanV1,
    host: &HostCredentialBinding,
    account: &str,
) -> Result<SaveTargetV1, CredentialUseStatus> {
    if host.host() != plan.host || host.login_account() != plan.login_account {
        return Err(CredentialUseStatus::Stale);
    }
    match plan.identity {
        OperationIdentityV1::Privileged {
            method: PrivilegeMethodV1::Sudo,
            ..
        } if account == host.login_account() => Ok(SaveTargetV1::LoginPassword),
        OperationIdentityV1::Privileged {
            method: PrivilegeMethodV1::Su,
            ..
        } if account == "root" => Ok(SaveTargetV1::SuPassword),
        _ => Err(CredentialUseStatus::Stale),
    }
}

/// Constructed from the local management session and the original live input
/// endpoint, with the host snapshot captured when the connection opened.
#[derive(Clone, PartialEq, Eq)]
pub struct TerminalCredentialContext {
    pub instance_id: String,
    pub native_session: Uuid,
    pub window: Uuid,
    pub pane: Uuid,
    pub terminal_id: Uuid,
    pub connection_generation: u64,
    pub host: HostCredentialBinding,
    pub purpose: SaveTargetV1,
}

#[derive(Clone, PartialEq, Eq)]
pub(crate) enum Context {
    Task(TaskCredentialContext),
    Terminal(TerminalCredentialContext),
}

impl Context {
    fn instance(&self) -> &str {
        match self {
            Self::Task(binding) => &binding.instance_id,
            Self::Terminal(binding) => &binding.instance_id,
        }
    }

    fn credential(&self) -> (&HostCredentialBinding, SaveTargetV1) {
        match self {
            Self::Task(binding) => (&binding.host, binding.purpose),
            Self::Terminal(binding) => (&binding.host, binding.purpose),
        }
    }
}

#[derive(PartialEq, Eq, Hash)]
enum ActionKey {
    Task(String),
    Terminal(Uuid),
}

struct Entry {
    service: Uuid,
    binding: Context,
    deadline: Instant,
    retire_at: Instant,
    result: Mutex<CredentialUseStatus>,
}

/// Spend with the same trusted source that issued the action. This handle
/// contains no secret, and it cannot be reconstructed from a remote value.
pub struct CredentialAction(Arc<Entry>);

pub struct CredentialUseService {
    instance_id: String,
    owner: Uuid,
    entries: Mutex<HashMap<ActionKey, Arc<Entry>>>,
}

impl CredentialUseService {
    pub fn new(instance_id: String) -> Self {
        Self {
            instance_id,
            owner: Uuid::new_v4(),
            entries: Mutex::new(HashMap::new()),
        }
    }

    pub fn issue_task(
        &self,
        context: &TaskCredentialContext,
    ) -> Result<CredentialAction, CredentialUseStatus> {
        self.issue(
            ActionKey::Task(context.task_id.clone()),
            Context::Task(context.clone()),
            context.auth_deadline,
        )
    }

    /// Use the gesture's original deadline on every retry of the intent.
    /// The caller must derive it and the gesture ID from its trusted native
    /// interaction. Transport retries do not create a new gesture.
    pub fn issue_terminal(
        &self,
        gesture_id: Uuid,
        context: &TerminalCredentialContext,
        deadline: Instant,
    ) -> Result<CredentialAction, CredentialUseStatus> {
        if [
            gesture_id,
            context.native_session,
            context.window,
            context.pane,
            context.terminal_id,
        ]
        .iter()
        .any(Uuid::is_nil)
        {
            return Err(CredentialUseStatus::Stale);
        }
        self.issue(
            ActionKey::Terminal(gesture_id),
            Context::Terminal(context.clone()),
            deadline,
        )
    }

    fn issue(
        &self,
        key: ActionKey,
        binding: Context,
        deadline: Instant,
    ) -> Result<CredentialAction, CredentialUseStatus> {
        if binding.instance() != self.instance_id {
            return Err(CredentialUseStatus::Stale);
        }
        let mut entries = self.entries.lock().unwrap();
        let now = Instant::now();
        entries.retain(|_, entry| now < entry.retire_at);
        if let Some(entry) = entries.get(&key) {
            return if entry.binding == binding {
                Ok(CredentialAction(entry.clone()))
            } else {
                Err(CredentialUseStatus::Stale)
            };
        }
        if deadline <= now {
            return Err(CredentialUseStatus::Expired);
        }
        if entries.len() >= MAX_LIVE_ACTIONS {
            return Err(CredentialUseStatus::Unavailable);
        }
        let entry = Arc::new(Entry {
            service: self.owner,
            binding,
            deadline: deadline.min(now + ACTION_WINDOW),
            retire_at: deadline.checked_add(RECEIPT_WINDOW).unwrap_or(deadline),
            result: Mutex::new(CredentialUseStatus::Pending),
        });
        entries.insert(key, entry.clone());
        Ok(CredentialAction(entry))
    }

    pub fn use_task(
        &self,
        action: &CredentialAction,
        current: &TaskCredentialContext,
        receiver: ProtectedCredentialReceiver<'_>,
    ) -> CredentialUseStatus {
        self.use_action(action, &Context::Task(current.clone()), receiver)
    }

    /// The terminal writer holds the original endpoint's serial input guard.
    /// It supplies a live binding only while that pane is eligible and the
    /// protected sink can handle capture, recording and echo for this write.
    pub fn use_terminal(
        &self,
        action: &CredentialAction,
        current: &TerminalCredentialContext,
        receiver: ProtectedCredentialReceiver<'_>,
    ) -> CredentialUseStatus {
        self.use_action(action, &Context::Terminal(current.clone()), receiver)
    }

    fn use_action(
        &self,
        action: &CredentialAction,
        current: &Context,
        receiver: ProtectedCredentialReceiver<'_>,
    ) -> CredentialUseStatus {
        let Some(mut status) = self.result(action) else {
            return CredentialUseStatus::Stale;
        };
        if &action.0.binding != current || &receiver.endpoint != current {
            if *status == CredentialUseStatus::Pending {
                *status = CredentialUseStatus::Stale;
                audit(&action.0.binding, CredentialUseStatus::Stale);
            }
            return CredentialUseStatus::Stale;
        }
        if *status != CredentialUseStatus::Pending {
            return *status;
        }

        let (host, purpose) = current.credential();
        let terminal = matches!(current, Context::Terminal(_));
        *status = CredentialUseStatus::Unknown;
        let result = host
            .with_password(purpose, |value| {
                if Instant::now() >= action.0.deadline {
                    return CredentialUseStatus::Expired;
                }
                // A terminal action submits exactly one line. The task
                // adapter owns its protocol framing and receives no newline.
                if terminal
                    && value
                        .chars()
                        .any(|ch| ch.is_control() || matches!(ch, '\u{2028}' | '\u{2029}'))
                {
                    return CredentialUseStatus::Unavailable;
                }
                (receiver.send)(value).into()
            })
            .unwrap_or_else(Into::into);
        *status = result;
        drop(status);
        audit(current, result);
        result
    }

    pub fn status(&self, action: &CredentialAction) -> CredentialUseStatus {
        self.result(action)
            .map_or(CredentialUseStatus::Stale, |result| *result)
    }

    pub fn cancel(&self, action: &CredentialAction) -> CredentialUseStatus {
        let Some(mut result) = self.result(action) else {
            return CredentialUseStatus::Stale;
        };
        if *result == CredentialUseStatus::Pending {
            *result = CredentialUseStatus::Cancelled;
            drop(result);
            audit(&action.0.binding, CredentialUseStatus::Cancelled);
            return CredentialUseStatus::Cancelled;
        }
        *result
    }

    fn result<'a>(
        &self,
        action: &'a CredentialAction,
    ) -> Option<std::sync::MutexGuard<'a, CredentialUseStatus>> {
        if action.0.service != self.owner {
            return None;
        }
        let mut state = action
            .0
            .result
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if *state == CredentialUseStatus::Pending && Instant::now() >= action.0.deadline {
            *state = CredentialUseStatus::Expired;
            audit(&action.0.binding, CredentialUseStatus::Expired);
        }
        Some(state)
    }
}

fn audit(context: &Context, result: CredentialUseStatus) {
    let (host, purpose) = context.credential();
    let purpose = match purpose {
        SaveTargetV1::LoginPassword => "login_password",
        SaveTargetV1::SuPassword => "su_password",
    };
    let (source, endpoint) = match context {
        Context::Task(context) => (
            context.plan.source.as_str(),
            format!("task {}", context.task_id),
        ),
        Context::Terminal(context) => ("desktop", format!("pane {}", context.pane)),
    };
    crate::store::append_operation_audit(
        source,
        host.host(),
        &format!("credential use {purpose} {endpoint}"),
        RiskLevel::Low,
        None,
        0,
        Some(result.audit_label()),
    );
}

#[cfg(test)]
mod tests;
