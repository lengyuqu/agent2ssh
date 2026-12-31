//! Loopback bearer requests share a daemon principal and source. A client
//! cannot select a desktop identity or supply a password through JSON.
use super::{coordinator::*, AppState, AuthContext, Code, VerifiedTransport};
use crate::agent2ssh_daemon_auth::token_principal;
use agent2ssh::{
    approval::managed::{
        desktop_review_channel, DesktopReviewDecision, DesktopReviewIssuer, VerifiedDesktopReview,
    },
    execution_control::managed::{
        ManagedBusinessDispatch, ManagedContext, ManagedMethodSupport, ManagedSource,
    },
    privilege_contract::{ChallengeKindV1, DesktopApprovalViewV1, OutputModeV1, PrivilegeMethodV1},
    prompt_waiter::privilege::{
        credential_use::{
            native::{Frame, NativeChannel, Output},
            CredentialUseService, CredentialUseStatus, HostCredentialBinding,
            TaskCredentialContext,
        },
        CredentialWriteback, PrivilegePromptWaiter, PromptEnd, SaveResult,
    },
    remote::{load_scoped_daemon_tokens, resolve_scoped_daemon_token},
};
use std::{
    sync::Arc,
    time::{Duration, Instant},
};
use uuid::Uuid;

#[cfg(windows)]
#[path = "windows_review.rs"]
mod windows_review;

pub(super) const METHODS: [PrivilegeMethodV1; 2] = [PrivilegeMethodV1::Sudo, PrivilegeMethodV1::Su];

fn methods() -> Vec<ManagedMethodSupport> {
    METHODS
        .into_iter()
        .map(|method| ManagedMethodSupport {
            method,
            output_modes: vec![OutputModeV1::Separate],
        })
        .collect()
}

pub(super) fn adapter(state: &AppState, auth: &AuthContext) -> VerifiedTransport {
    let instance = crate::APPROVAL_INSTANCE.to_string();
    let (issuer, reviews) = desktop_review_channel(instance.clone());
    let (prompts, _) = PrivilegePromptWaiter::new(instance.clone());
    let driver = NativeDriver {
        auth: auth.clone(),
        admin: token_principal(&state.token) == auth.principal,
        issuer: Arc::new(issuer),
        credentials: CredentialUseService::new(instance),
    };
    VerifiedTransport::new(
        methods(),
        ManagedSource::Daemon,
        Arc::new(Coordinator {
            driver,
            reviews,
            prompts,
        }),
    )
}

struct NativeDriver {
    auth: AuthContext,
    admin: bool,
    issuer: Arc<DesktopReviewIssuer>,
    credentials: CredentialUseService,
}

struct Review {
    issuer: Arc<DesktopReviewIssuer>,
    view: DesktopApprovalViewV1,
    #[cfg(target_os = "macos")]
    dialog: tokio::process::Child,
    #[cfg(windows)]
    dialog: tokio::sync::oneshot::Receiver<bool>,
}

impl ReviewLease for Review {
    async fn next(&mut self) -> Option<VerifiedDesktopReview> {
        #[cfg(target_os = "macos")]
        let approved = self.dialog.wait().await.ok()?.success();
        #[cfg(windows)]
        let approved = (&mut self.dialog).await.ok()?;
        #[cfg(not(any(target_os = "macos", windows)))]
        let approved = false;
        let decision = if approved {
            DesktopReviewDecision::Approve
        } else {
            DesktopReviewDecision::Reject
        };
        Some(
            self.issuer
                .record_user_decision(self.view.clone(), decision),
        )
    }
}

impl Driver for NativeDriver {
    type Reviews = Review;
    type Session = NativeChannel;
    type PreparedCredential = TaskCredentialContext;

    async fn resolve(&self, name: &str) -> Result<ManagedContext, Code> {
        if !self.admin
            && !load_scoped_daemon_tokens()
                .map_err(|_| Code::PolicyDenied)?
                .iter()
                .any(|token| {
                    resolve_scoped_daemon_token(token).is_some_and(|value| {
                        token_principal(&value) == self.auth.principal
                            && token.scope == self.auth.scope
                    })
                })
        {
            return Err(Code::PolicyDenied);
        }
        let name = name.to_owned();
        let (profile, binding) =
            tokio::task::spawn_blocking(move || HostCredentialBinding::snapshot(&name))
                .await
                .map_err(|_| Code::DaemonUnavailable)?
                .map_err(|_| Code::UnsupportedOperation)?;
        Ok(ManagedContext {
            host: profile.name,
            source: ManagedSource::Daemon,
            login_account: binding.login_account().into(),
            host_tags: profile.tags,
            risk_override: profile.risk_override,
            ai_allowed: profile.ai_allowed,
            scope: self.auth.scope.clone(),
            authorization_revision: format!("{:02x?}", self.auth.principal),
            route_revision: binding.revision().into(),
            credential_revision: binding.revision().into(),
            supported_methods: methods(),
        })
    }
    fn review(
        &self,
        view: &DesktopApprovalViewV1,
        _revocation: ReviewRevocation,
    ) -> Result<Review, Code> {
        #[cfg(not(any(target_os = "macos", windows)))]
        {
            let _ = view;
            Err(Code::UnsupportedOperation)
        }
        #[cfg(any(target_os = "macos", windows))]
        {
            #[cfg(target_os = "macos")]
            use std::process::Stdio;
            let plan = &view.preview.plan;
            let method = match plan.identity {
                agent2ssh::privilege_contract::OperationIdentityV1::Privileged {
                    method: PrivilegeMethodV1::Su,
                    ..
                } => "su",
                agent2ssh::privilege_contract::OperationIdentityV1::Privileged {
                    method: PrivilegeMethodV1::Sudo,
                    ..
                } => "sudo",
                _ => return Err(Code::PlanChanged),
            };
            #[cfg(windows)]
            let dialog = windows_review::open(view, method)?;
            #[cfg(target_os = "macos")]
            let dialog = {
                let text = format!(
                    "{} · {} → root ({method})\nSource: {} · {:?}\nReason: {}\nEffect: {}\n\nCommand:\n{}",
                    plan.host,
                    plan.login_account,
                    plan.source,
                    view.preview.effective_risk,
                    plan.reason.as_deref().unwrap_or("—"),
                    plan.side_effect.as_deref().unwrap_or("—"),
                    plan.command
                );
                // Fixed script, data on argv, no general approval or MCP response.
                // Only an explicit click permits this exact plan. Cancellation
                // drops the child even if the user never interacted with it.
                const REVIEW: &str = r#"on run argv
display dialog (item 1 of argv) with title (item 2 of argv) buttons {"Deny", "Approve"} default button "Deny" cancel button "Deny" with icon caution
end run"#;
                tokio::process::Command::new("/usr/bin/osascript")
                    .args(["-e", REVIEW])
                    .arg(text)
                    .arg(format!("Agent2SSH · {method}"))
                    .kill_on_drop(true)
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn()
                    .map_err(|_| Code::DaemonUnavailable)?
            };
            Ok(Review {
                issuer: self.issuer.clone(),
                view: view.clone(),
                dialog,
            })
        }
    }
    async fn open(
        &self,
        target: &ManagedContext,
        method: PrivilegeMethodV1,
    ) -> Result<NativeChannel, Code> {
        let target = target.clone();
        tokio::task::spawn_blocking(move || NativeChannel::open(&target, method))
            .await
            .map_err(|_| Code::DaemonUnavailable)?
    }
    async fn prepare_saved(
        &self,
        binding: &CredentialBinding<'_>,
    ) -> Result<TaskCredentialContext, Code> {
        let host =
            HostCredentialBinding::capture(&binding.current.host, &binding.current.login_account)
                .map_err(|_| Code::PlanChanged)?;
        let principal = format!("{:02x?}", binding.principal);
        TaskCredentialContext::authorized(
            binding.authorization,
            binding.current,
            &principal,
            binding.channel_id,
            host,
            &binding.challenge.account,
            binding.expires_at.into(),
        )
        .await
        .map_err(|_| Code::PlanChanged)
    }
    fn use_saved(
        &self,
        prepared: TaskCredentialContext,
        binding: CredentialBinding<'_>,
        receiver: TaskReceiver<'_, NativeChannel>,
    ) -> SavedUse {
        if binding.current.credential_revision != binding.current.route_revision
            || receiver.session.id() != binding.channel_id
        {
            return SavedUse::Stale;
        }
        let delivery = match receiver.session.use_saved(&self.credentials, &prepared) {
            CredentialUseStatus::Sent => Delivery::Sent,
            CredentialUseStatus::Stale => return SavedUse::Stale,
            CredentialUseStatus::Expired => return SavedUse::Expired,
            CredentialUseStatus::Cancelled => return SavedUse::Cancelled,
            CredentialUseStatus::Unknown => Delivery::Unknown,
            // No manual prompt capability on this adapter.
            _ => Delivery::NotSent,
        };
        *receiver.receipt = Some(delivery);
        SavedUse::Delivery(delivery)
    }
    fn persist(&self, _: CredentialWriteback<'_>) -> Result<(), ()> {
        Err(())
    }
    fn report_save(&self, _: &str, _: Result<SaveResult<()>, PromptEnd>) {}
}

impl Session for NativeChannel {
    fn channel_id(&self) -> Uuid {
        self.id()
    }
    fn output_mode(&self) -> OutputModeV1 {
        OutputModeV1::Separate
    }
    async fn begin_verification(
        &mut self,
        approval: &agent2ssh::execution_control::managed::AuthorizedManagedOperation,
    ) -> Verification {
        match self.begin(approval).await {
            Frame::Ask => Verification::Challenge(Challenge {
                account: self.verification_account().into(),
                kind: ChallengeKindV1::AccountPassword,
                expires_at: Instant::now() + Duration::from_secs(15),
            }),
            Frame::Ready => Verification::NoInputRequired,
            Frame::Refused => Verification::Refused,
            Frame::Interrupted => Verification::Interrupted,
            _ => Verification::Unbound,
        }
    }
    fn receive(&mut self, _: &str) -> Delivery {
        Delivery::NotSent
    }
    async fn verification_result(&mut self) -> VerificationResult {
        match self.verify().await {
            Frame::Ready => VerificationResult::Accepted,
            Frame::Refused => VerificationResult::Refused,
            _ => VerificationResult::Interrupted,
        }
    }
    async fn dispatch(&mut self, plan: ManagedBusinessDispatch) -> Dispatch {
        match NativeChannel::dispatch(self, plan).await {
            Frame::Submitted => Dispatch::Submitted,
            Frame::Refused => Dispatch::Refused,
            _ => Dispatch::Unknown,
        }
    }
    async fn next_business_event(&mut self) -> BusinessEvent {
        match self.output().await {
            Output::Stdout(bytes) => BusinessEvent::Stdout(bytes),
            Output::Stderr(bytes) => BusinessEvent::Stderr(bytes),
            Output::Exit(code) => BusinessEvent::Exited(code),
            Output::Lost => BusinessEvent::Disconnected,
        }
    }
}
