//! Process-local managed prompts. Keep the desktop adapter in the trusted
//! native management path. A prompt binding identifies work and grants no
//! authority to submit answers on a daemon route.

use crate::privilege_contract::{
    ChallengeKindV1, CredentialStateV1, DesktopPrivilegePromptV1, DesktopPromptBindingV1,
    DesktopPromptReceiptV1, OperationIdentityV1, OperationPlanV1, PrivilegeMethodV1, SaveTargetV1,
};
use chrono::{DateTime, Utc};
use std::{
    collections::{HashMap, VecDeque},
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};
use tokio::{runtime::Handle, sync::watch, time::Instant};
use uuid::Uuid;
use zeroize::Zeroizing;

pub mod credential_use;

use credential_use::{
    CredentialUseService, CredentialUseStatus, HostCredentialError, ProtectedCredentialReceiver,
    TaskCredentialContext,
};

const INPUT_WINDOW: Duration = Duration::from_secs(120);
const RECENT_RECEIPTS: usize = 256;

/// The daemon task side. Use one pair per daemon instance and create a fresh
/// instance ID on startup. Give the adapter only to the trusted desktop bridge.
#[derive(Clone)]
pub struct PrivilegePromptWaiter(Arc<Shared>);

#[derive(Clone)]
pub struct DesktopPromptAdapter(Arc<Shared>);

struct Shared {
    instance_id: String,
    registry: Mutex<Registry>,
}

#[derive(Default)]
struct Registry {
    active: HashMap<String, Arc<Prompt>>,
    receipts: VecDeque<(DesktopPromptBindingV1, DesktopPromptReceiptV1)>,
}

struct Prompt {
    view: DesktopPrivilegePromptV1,
    input_deadline: Instant,
    auth_deadline: Instant,
    save_revision: Option<String>,
    bound_options: Option<BoundOptions>,
    state: Mutex<State>,
    // The value is whether the card is still waiting. Snapshots can read
    // this without waiting behind a verifier or revision-guarded write.
    waiting: watch::Sender<bool>,
}

enum State {
    Waiting,
    Received(AnswerIntent),
    Claimed(Option<AnswerIntent>),
    Verifying(Option<Submission>),
    Closed(PromptEnd),
}

enum AnswerIntent {
    Manual(Submission),
    UseSaved,
}

struct Submission {
    value: Zeroizing<String>,
    save: bool,
    allow_replacement: bool,
}

struct BoundOptions {
    task: TaskCredentialContext,
    credential_state: CredentialStateV1,
    offer_saved: bool,
}

/// Trusted native management projection of an existing AUTH-07 prompt.
/// This stays separate from the public v1 fixture and AI status.
pub struct DesktopCredentialPrompt {
    pub prompt: DesktopPrivilegePromptV1,
    pub credential_state: CredentialStateV1,
    pub saved_choice: Option<SaveTargetV1>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum RegisterError {
    #[error("managed prompt requires a privileged plan")]
    LoginPlan,
    #[error("authentication deadline already elapsed")]
    Expired,
    #[error("task already has an active prompt")]
    AlreadyActive,
    #[error("managed prompt requires an active Tokio runtime")]
    RuntimeUnavailable,
    #[error("challenge no longer matches the authorized task")]
    BindingMismatch,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum PromptEnd {
    #[error("authentication input expired")]
    Expired,
    #[error("task cancelled")]
    Cancelled,
    #[error("operation plan changed")]
    PlanChanged,
    #[error("prompt consumer dropped")]
    Abandoned,
    #[error("prompt already completed")]
    Completed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum SubmissionError {
    #[error("this challenge does not allow saving an answer")]
    SaveNotAllowed,
    #[error("saved password is not offered for this challenge")]
    SavedNotAllowed,
    #[error("replacing the existing password requires an explicit choice")]
    ReplacementNotAllowed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AuthenticationOutcome {
    Confirmed,
    Failed,
    Unknown,
}

#[derive(Debug, PartialEq, Eq)]
pub enum SaveResult<E> {
    NotRequested,
    AuthenticationUnconfirmed,
    Saved,
    Failed(E),
}

/// Borrowed save input for AUTH-05's guarded write. The receiver must compare
/// the expected revision atomically as part of the write. Keep it off all
/// task, log and transport payloads.
pub struct CredentialWriteback<'a> {
    pub binding: &'a DesktopPromptBindingV1,
    pub plan: &'a OperationPlanV1,
    pub target: SaveTargetV1,
    pub expected_revision: &'a str,
    pub value: &'a str,
    allow_replacement: bool,
}

impl PrivilegePromptWaiter {
    pub fn new(instance_id: String) -> (Self, DesktopPromptAdapter) {
        let shared = Arc::new(Shared {
            instance_id,
            registry: Mutex::new(Registry::default()),
        });
        (Self(shared.clone()), DesktopPromptAdapter(shared))
    }

    /// Register under the task's current frozen plan. Supply the server's
    /// redacted operation for display and the actual remaining authentication
    /// deadline. A trusted, single-account password challenge may supply the
    /// bound host revision to offer an optional save. OTP always omits it.
    pub fn register(
        &self,
        task_id: String,
        plan_id: String,
        display_plan: OperationPlanV1,
        challenge: ChallengeKindV1,
        auth_deadline: Instant,
        save_revision: Option<String>,
    ) -> Result<PendingPrompt, RegisterError> {
        self.register_impl(
            task_id,
            plan_id,
            display_plan,
            challenge,
            auth_deadline,
            save_revision,
            None,
        )
    }

    /// This card is bound to a positively identified, still active account
    /// challenge. Set offer_saved only if no saved answer has already been
    /// used for this task. An OTP uses the ordinary AUTH-07 registration.
    pub fn register_bound_password(
        &self,
        task_id: String,
        plan_id: String,
        display_plan: OperationPlanV1,
        task: TaskCredentialContext,
        offer_saved: bool,
    ) -> Result<PendingPrompt, RegisterError> {
        if !task.matches_prompt(&self.0.instance_id, &task_id, &plan_id, &display_plan) {
            return Err(RegisterError::BindingMismatch);
        }
        let credential_state = task
            .host()
            .state(task.purpose())
            .map_err(|_| RegisterError::BindingMismatch)?;
        let save_revision = (credential_state != CredentialStateV1::Unavailable)
            .then(|| task.host().editor_revision().to_owned());
        let deadline = task.deadline();
        self.register_impl(
            task_id,
            plan_id,
            display_plan,
            ChallengeKindV1::AccountPassword,
            deadline,
            save_revision,
            Some(BoundOptions {
                task,
                credential_state,
                offer_saved,
            }),
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn register_impl(
        &self,
        task_id: String,
        plan_id: String,
        display_plan: OperationPlanV1,
        challenge: ChallengeKindV1,
        auth_deadline: Instant,
        save_revision: Option<String>,
        bound_options: Option<BoundOptions>,
    ) -> Result<PendingPrompt, RegisterError> {
        let OperationIdentityV1::Privileged { method, .. } = display_plan.identity else {
            return Err(RegisterError::LoginPlan);
        };
        let runtime = Handle::try_current().map_err(|_| RegisterError::RuntimeUnavailable)?;
        let now = Instant::now();
        if auth_deadline <= now {
            return Err(RegisterError::Expired);
        }
        let input_deadline = auth_deadline.min(now + INPUT_WINDOW);
        let save_revision = save_revision.filter(|revision| {
            challenge == ChallengeKindV1::AccountPassword && !revision.trim().is_empty()
        });
        let view = DesktopPrivilegePromptV1 {
            binding: DesktopPromptBindingV1 {
                daemon_instance_id: self.0.instance_id.clone(),
                task_id,
                plan_id,
                prompt_id: Uuid::new_v4().to_string(),
            },
            plan: display_plan,
            challenge,
            expires_at: Utc::now() + input_deadline.duration_since(now),
            save_target: save_revision.as_ref().map(|_| match method {
                PrivilegeMethodV1::Sudo => SaveTargetV1::LoginPassword,
                PrivilegeMethodV1::Su => SaveTargetV1::SuPassword,
            }),
        };
        let (waiting, mut updates) = watch::channel(true);
        let prompt = Arc::new(Prompt {
            view,
            input_deadline,
            auth_deadline,
            save_revision,
            bound_options,
            state: Mutex::new(State::Waiting),
            waiting,
        });
        let task_id = &prompt.view.binding.task_id;
        {
            let mut registry = self.0.registry.lock().unwrap();
            if registry.active.contains_key(task_id) {
                return Err(RegisterError::AlreadyActive);
            }
            registry.active.insert(task_id.clone(), prompt.clone());
        }

        let weak_shared = Arc::downgrade(&self.0);
        let weak_prompt = Arc::downgrade(&prompt);
        runtime.spawn(async move {
            loop {
                let deadline = {
                    let (Some(shared), Some(prompt)) =
                        (weak_shared.upgrade(), weak_prompt.upgrade())
                    else {
                        return;
                    };
                    shared.update(&prompt, |state| prompt.deadline(state))
                };
                let Some(deadline) = deadline else { return };
                tokio::select! {
                    _ = tokio::time::sleep_until(deadline) => {},
                    _ = updates.changed() => {},
                }
            }
        });

        Ok(PendingPrompt(PromptLease {
            shared: self.0.clone(),
            prompt,
        }))
    }

    /// AUTH-08 calls this for task cancellation. Invalidate before replacing
    /// a plan or starting its replacement prompt. The coordinator serializes
    /// registration with the lifetime and revision of its task.
    pub fn cancel_task(&self, task_id: &str, plan_id: &str) -> bool {
        self.close_task(task_id, plan_id, PromptEnd::Cancelled)
    }

    pub fn invalidate_plan(&self, task_id: &str, plan_id: &str) -> bool {
        self.close_task(task_id, plan_id, PromptEnd::PlanChanged)
    }

    fn close_task(&self, task_id: &str, plan_id: &str, end: PromptEnd) -> bool {
        self.0.task_prompt(task_id).is_some_and(|prompt| {
            prompt.view.binding.plan_id == plan_id
                && self.0.update(&prompt, |state| state.close(end))
        })
    }

    /// The only prompt datum for the v1 AI task projection. The task owns
    /// its phase and final error code. Receipt of input ends desktop waiting.
    pub fn waiting_user_until(&self, task_id: &str, plan_id: &str) -> Option<DateTime<Utc>> {
        let prompt = self.0.task_prompt(task_id)?;
        (prompt.view.binding.plan_id == plan_id && prompt.is_waiting())
            .then_some(prompt.view.expires_at)
    }
}

impl DesktopPromptAdapter {
    pub fn pending_snapshot(&self) -> Vec<DesktopPrivilegePromptV1> {
        let prompts: Vec<_> = self
            .0
            .registry
            .lock()
            .unwrap()
            .active
            .values()
            .cloned()
            .collect();
        prompts
            .into_iter()
            .filter(|prompt| prompt.is_waiting())
            .map(|prompt| prompt.view.clone())
            .collect()
    }

    pub fn credential_snapshot(&self) -> Vec<DesktopCredentialPrompt> {
        let prompts: Vec<_> = self
            .0
            .registry
            .lock()
            .unwrap()
            .active
            .values()
            .cloned()
            .collect();
        prompts
            .into_iter()
            .filter_map(|prompt| {
                let options = prompt.bound_options.as_ref()?;
                prompt.is_waiting().then(|| DesktopCredentialPrompt {
                    prompt: prompt.view.clone(),
                    credential_state: options.credential_state,
                    saved_choice: (options.offer_saved
                        && options.credential_state == CredentialStateV1::Configured)
                        .then(|| options.task.purpose()),
                })
            })
            .collect()
    }

    /// Record only the intent. No credential lookup or transmission happens
    /// on the desktop management path.
    pub fn use_saved(
        &self,
        binding: &DesktopPromptBindingV1,
    ) -> Result<DesktopPromptReceiptV1, SubmissionError> {
        let prompt = match self.0.find(binding) {
            Ok(prompt) => prompt,
            Err(receipt) => return Ok(receipt),
        };
        self.0.update(&prompt, |state| {
            if let Some(receipt) = state.receipt() {
                return Ok(receipt);
            }
            if !prompt.bound_options.as_ref().is_some_and(|options| {
                options.offer_saved && options.credential_state == CredentialStateV1::Configured
            }) {
                return Err(SubmissionError::SavedNotAllowed);
            }
            *state = State::Received(AnswerIntent::UseSaved);
            prompt.waiting.send_replace(false);
            Ok(DesktopPromptReceiptV1::Received)
        })
    }

    /// Wrap the native input on ingress and never reuse it after an uncertain
    /// acknowledgement. Refresh the task and pending snapshot instead.
    pub fn respond(
        &self,
        binding: &DesktopPromptBindingV1,
        value: Zeroizing<String>,
        save: bool,
    ) -> Result<DesktopPromptReceiptV1, SubmissionError> {
        self.respond_with_replacement(binding, value, save, false)
    }

    pub fn respond_with_replacement(
        &self,
        binding: &DesktopPromptBindingV1,
        value: Zeroizing<String>,
        save: bool,
        allow_replacement: bool,
    ) -> Result<DesktopPromptReceiptV1, SubmissionError> {
        let prompt = match self.0.find(binding) {
            Ok(prompt) => prompt,
            Err(receipt) => return Ok(receipt),
        };
        self.0.update(&prompt, |state| {
            if let Some(receipt) = state.receipt() {
                return Ok(receipt);
            }
            if save && prompt.view.save_target.is_none() {
                return Err(SubmissionError::SaveNotAllowed);
            }
            if save
                && !allow_replacement
                && prompt.bound_options.as_ref().is_some_and(|options| {
                    options.credential_state == CredentialStateV1::Configured
                })
            {
                return Err(SubmissionError::ReplacementNotAllowed);
            }
            *state = State::Received(AnswerIntent::Manual(Submission {
                value,
                save,
                allow_replacement,
            }));
            prompt.waiting.send_replace(false);
            Ok(DesktopPromptReceiptV1::Received)
        })
    }

    /// A desktop cancellation applies to the exact challenge and wakes its
    /// worker. The dispatcher must still drive AUTH-08 task cancellation.
    pub fn cancel(&self, binding: &DesktopPromptBindingV1) -> Result<(), DesktopPromptReceiptV1> {
        let prompt = self.0.find(binding)?;
        self.0.update(&prompt, |state| {
            if state.close(PromptEnd::Cancelled) {
                Ok(())
            } else {
                Err(state.receipt().unwrap_or(DesktopPromptReceiptV1::Stale))
            }
        })
    }
}

impl State {
    fn close(&mut self, end: PromptEnd) -> bool {
        if matches!(self, Self::Closed(_)) {
            return false;
        }
        *self = Self::Closed(end);
        true
    }

    fn receipt(&self) -> Option<DesktopPromptReceiptV1> {
        use DesktopPromptReceiptV1 as Receipt;
        match self {
            Self::Waiting => None,
            Self::Closed(PromptEnd::Expired) => Some(Receipt::Expired),
            Self::Closed(PromptEnd::Cancelled | PromptEnd::PlanChanged | PromptEnd::Abandoned) => {
                Some(Receipt::Stale)
            }
            Self::Received(_)
            | Self::Claimed(_)
            | Self::Verifying(_)
            | Self::Closed(PromptEnd::Completed) => Some(Receipt::AlreadyHandled),
        }
    }
}

impl Prompt {
    fn is_waiting(&self) -> bool {
        *self.waiting.borrow() && Instant::now() < self.input_deadline
    }

    fn deadline(&self, state: &State) -> Option<Instant> {
        match state {
            State::Waiting | State::Received(_) => Some(self.input_deadline),
            State::Claimed(_) | State::Verifying(_) => Some(self.auth_deadline),
            State::Closed(_) => None,
        }
    }
}

impl Shared {
    fn task_prompt(&self, task_id: &str) -> Option<Arc<Prompt>> {
        self.registry.lock().unwrap().active.get(task_id).cloned()
    }

    fn find(
        &self,
        binding: &DesktopPromptBindingV1,
    ) -> Result<Arc<Prompt>, DesktopPromptReceiptV1> {
        if binding.daemon_instance_id != self.instance_id {
            return Err(DesktopPromptReceiptV1::Stale);
        }
        let registry = self.registry.lock().unwrap();
        if let Some(prompt) = registry.active.get(&binding.task_id) {
            if prompt.view.binding == *binding {
                return Ok(prompt.clone());
            }
            if prompt.view.binding.plan_id != binding.plan_id {
                return Err(DesktopPromptReceiptV1::Stale);
            }
        }
        Err(registry
            .receipts
            .iter()
            .rev()
            .find_map(|(key, receipt)| (key == binding).then_some(*receipt))
            .unwrap_or(DesktopPromptReceiptV1::Stale))
    }

    fn update<T>(&self, prompt: &Prompt, action: impl FnOnce(&mut State) -> T) -> T {
        // Only this prompt is locked during a trusted sink callback. Recover
        // the lock for lease cleanup if that callback unwinds.
        let mut state = prompt.state.lock().unwrap_or_else(PoisonError::into_inner);
        if prompt
            .deadline(&state)
            .is_some_and(|deadline| deadline <= Instant::now())
        {
            state.close(PromptEnd::Expired);
        }
        let output = action(&mut state);
        if let State::Closed(_) = *state {
            let key = &prompt.view.binding;
            let mut registry = self.registry.lock().unwrap();
            if registry
                .active
                .get(&key.task_id)
                .is_some_and(|entry| entry.view.binding == *key)
            {
                registry.active.remove(&key.task_id);
                let receipt = state.receipt().expect("closed prompts have receipts");
                if registry.receipts.len() == RECENT_RECEIPTS {
                    registry.receipts.pop_front();
                }
                registry.receipts.push_back((key.clone(), receipt));
                prompt.waiting.send_replace(false);
            }
        }
        output
    }
}

struct PromptLease {
    shared: Arc<Shared>,
    prompt: Arc<Prompt>,
}

impl Drop for PromptLease {
    fn drop(&mut self) {
        self.shared
            .update(&self.prompt, |state| state.close(PromptEnd::Abandoned));
    }
}

/// The task keeps this lease while waiting. Dropping it invalidates the
/// challenge and releases any queued input.
pub struct PendingPrompt(PromptLease);

impl PendingPrompt {
    pub async fn wait(self) -> Result<PrivilegeAnswer, PromptEnd> {
        let prompt = &self.0.prompt;
        let mut updates = prompt.waiting.subscribe();
        loop {
            let claimed = self.0.shared.update(prompt, |state| match state {
                State::Waiting => Ok(false),
                State::Received(_) => {
                    let State::Received(response) = std::mem::replace(state, State::Claimed(None))
                    else {
                        unreachable!("state is held under the prompt lock");
                    };
                    *state = State::Claimed(Some(response));
                    prompt.waiting.send_replace(false);
                    Ok(true)
                }
                State::Closed(end) => Err(*end),
                State::Claimed(_) | State::Verifying(_) => Err(PromptEnd::Completed),
            })?;
            if claimed {
                return Ok(PrivilegeAnswer(self.0));
            }
            updates.changed().await.map_err(|_| PromptEnd::Abandoned)?;
        }
    }
}

/// Task-only lease for the submitted input. Its value stays under the prompt
/// lock so cancellation, expiry and plan invalidation can drop it even while
/// this lease still exists. The lease has no serialization or Debug output.
pub struct PrivilegeAnswer(PromptLease);

impl PrivilegeAnswer {
    /// Hand the input to a trusted synchronous receiver once. Keep this callback
    /// short and avoid reentering the prompt. A password stays in memory only
    /// for an explicit save intent; other input is zeroized after this call.
    pub fn use_once<T>(&mut self, receive: impl FnOnce(&str) -> T) -> Result<T, PromptEnd> {
        self.0.shared.update(&self.0.prompt, |state| {
            let response = match state {
                State::Claimed(response @ Some(AnswerIntent::Manual(_))) => {
                    let Some(AnswerIntent::Manual(value)) = response.take() else {
                        unreachable!()
                    };
                    value
                }
                State::Closed(end) => return Err(*end),
                _ => return Err(PromptEnd::Completed),
            };
            *state = State::Verifying(None);
            let result = receive(response.value.as_str());
            *state = State::Verifying(response.save.then_some(response));
            Ok(result)
        })
    }

    /// The worker uses this after confirming the same task is still in that
    /// account verification phase and is about to send the answer.
    pub fn use_saved_once(
        &mut self,
        service: &CredentialUseService,
        current: &TaskCredentialContext,
        receiver: ProtectedCredentialReceiver<'_>,
    ) -> Result<CredentialUseStatus, PromptEnd> {
        let prompt = &self.0.prompt;
        self.0.shared.update(prompt, |state| {
            match state {
                State::Claimed(Some(AnswerIntent::UseSaved)) => {}
                State::Closed(end) => return Err(*end),
                _ => return Err(PromptEnd::Completed),
            }
            *state = State::Verifying(None);
            if !prompt
                .bound_options
                .as_ref()
                .is_some_and(|options| &options.task == current)
            {
                return Ok(CredentialUseStatus::Stale);
            }
            Ok(match service.issue_task(current) {
                Ok(action) => service.use_task(&action, current, receiver),
                Err(status) => status,
            })
        })
    }

    pub fn requested_saved(&self) -> bool {
        self.0.shared.update(&self.0.prompt, |state| {
            matches!(state, State::Claimed(Some(AnswerIntent::UseSaved)))
        })
    }

    /// AUTH-13 must recheck the final authorization before calling this
    /// after confirmed authentication. Saving never retries the command.
    pub fn finish_bound(
        self,
        outcome: AuthenticationOutcome,
        current: &TaskCredentialContext,
    ) -> Result<SaveResult<HostCredentialError>, PromptEnd> {
        if !self
            .0
            .prompt
            .bound_options
            .as_ref()
            .is_some_and(|options| &options.task == current)
        {
            return Err(PromptEnd::PlanChanged);
        }
        self.finish(outcome, |writeback| {
            current.host().write_confirmed(
                writeback.target,
                writeback.value,
                writeback.allow_replacement,
                current.deadline(),
            )
        })
    }

    /// The verifier alone reports whether this input actually authenticated
    /// the bound account. The optional writer must perform a revision-guarded
    /// compare and write. It runs once under this prompt's lock, so a prior
    /// cancellation or plan invalidation prevents it from running.
    pub fn finish<E>(
        self,
        outcome: AuthenticationOutcome,
        persist: impl FnOnce(CredentialWriteback<'_>) -> Result<(), E>,
    ) -> Result<SaveResult<E>, PromptEnd> {
        let prompt = &self.0.prompt;
        self.0.shared.update(prompt, |state| {
            let submission = match state {
                State::Verifying(submission) => submission.take(),
                State::Closed(end) => return Err(*end),
                _ => return Err(PromptEnd::Abandoned),
            };
            state.close(PromptEnd::Completed);
            if outcome != AuthenticationOutcome::Confirmed {
                return Ok(SaveResult::AuthenticationUnconfirmed);
            }
            let (Some(submission), Some(target), Some(revision)) = (
                submission,
                prompt.view.save_target,
                prompt.save_revision.as_deref(),
            ) else {
                return Ok(SaveResult::NotRequested);
            };
            Ok(
                match persist(CredentialWriteback {
                    binding: &prompt.view.binding,
                    plan: &prompt.view.plan,
                    target,
                    expected_revision: revision,
                    value: submission.value.as_str(),
                    allow_replacement: submission.allow_replacement,
                }) {
                    Ok(()) => SaveResult::Saved,
                    Err(err) => SaveResult::Failed(err),
                },
            )
        })
    }
}

#[cfg(test)]
mod tests;
