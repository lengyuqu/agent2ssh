use super::*;
use crate::{
    privilege_contract::{PrivilegeTaskViewV1, TaskPhaseV1},
    prompt_waiter::PromptWaiter,
};
use serde_json::Value;
use tokio::sync::Barrier;

fn shared_fixture() -> Value {
    serde_json::from_str(include_str!("../../../tests/fixtures/privilege-v1.json")).unwrap()
}

fn view(name: &str) -> DesktopPrivilegePromptV1 {
    serde_json::from_value(shared_fixture()["desktop_prompts"][name].clone()).unwrap()
}

fn register(
    waiter: &PrivilegePromptWaiter,
    fixture: &DesktopPrivilegePromptV1,
    lifetime: Duration,
) -> PendingPrompt {
    waiter
        .register(
            fixture.binding.task_id.clone(),
            fixture.binding.plan_id.clone(),
            fixture.plan.clone(),
            fixture.challenge,
            Instant::now() + lifetime,
            Some("synthetic-host-revision".to_string()),
        )
        .unwrap()
}

fn input(value: &str) -> Zeroizing<String> {
    Zeroizing::new(value.to_string())
}

fn binding_for(adapter: &DesktopPromptAdapter, task_id: &str) -> DesktopPromptBindingV1 {
    adapter
        .pending_snapshot()
        .into_iter()
        .find(|entry| entry.binding.task_id == task_id)
        .unwrap()
        .binding
}

fn unexpected_write(_: CredentialWriteback<'_>) -> Result<(), ()> {
    panic!("credential write should not run");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn same_host_tasks_and_two_desktop_windows_claim_each_input_once() {
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    let sudo = view("sudo_password");
    let su = view("su_password");
    let sudo_prompt = register(&waiter, &sudo, Duration::from_secs(30));
    let su_prompt = register(&waiter, &su, Duration::from_secs(30));
    let sudo_key = binding_for(&desktop, &sudo.binding.task_id);
    let su_key = binding_for(&desktop, &su.binding.task_id);
    let mut crossed = sudo_key.clone();
    crossed.task_id.clone_from(&su_key.task_id);
    crossed.plan_id.clone_from(&su_key.plan_id);
    assert_eq!(
        desktop.respond(&crossed, input("synthetic-crossed"), false),
        Ok(DesktopPromptReceiptV1::Stale)
    );
    assert_eq!(sudo.plan.host, su.plan.host);
    assert_ne!(sudo.plan.identity, su.plan.identity);
    assert_eq!(desktop.pending_snapshot().len(), 2);

    let start = Arc::new(Barrier::new(3));
    let windows: Vec<_> = ["synthetic-window-one", "synthetic-window-two"]
        .into_iter()
        .map(|value| {
            let start = start.clone();
            let window = desktop.clone();
            let key = sudo_key.clone();
            tokio::spawn(async move {
                start.wait().await;
                (value, window.respond(&key, input(value), false).unwrap())
            })
        })
        .collect();
    start.wait().await;
    let mut accepted = None;
    for window in windows {
        let (value, receipt) = window.await.unwrap();
        match receipt {
            DesktopPromptReceiptV1::Received => {
                assert!(accepted.replace(value).is_none());
            }
            DesktopPromptReceiptV1::AlreadyHandled => {}
            _ => panic!("unexpected response"),
        }
    }

    let pending = desktop.pending_snapshot();
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].binding, su_key);
    assert_eq!(
        desktop.respond(&su_key, input("synthetic-su"), false),
        Ok(DesktopPromptReceiptV1::Received)
    );
    let mut sudo_answer = sudo_prompt.wait().await.unwrap();
    let mut su_answer = su_prompt.wait().await.unwrap();
    sudo_answer
        .use_once(|value| assert!(value == accepted.unwrap()))
        .unwrap();
    su_answer
        .use_once(|value| assert!(value == "synthetic-su"))
        .unwrap();
    assert_eq!(
        sudo_answer.use_once::<()>(|_| panic!()),
        Err(PromptEnd::Completed)
    );
    assert_eq!(
        sudo_answer.finish(AuthenticationOutcome::Confirmed, unexpected_write),
        Ok(SaveResult::NotRequested)
    );
    assert_eq!(
        su_answer.finish(AuthenticationOutcome::Confirmed, unexpected_write),
        Ok(SaveResult::NotRequested)
    );
    assert!(desktop.pending_snapshot().is_empty());
    assert!(waiter.0.registry.lock().unwrap().active.is_empty());
}

#[tokio::test]
async fn lost_ack_refreshes_pending_and_task_then_duplicate_stays_handled() {
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    let fixture = view("su_password");
    let pending = register(&waiter, &fixture, Duration::from_secs(30));
    let binding = binding_for(&desktop, &fixture.binding.task_id);
    let mut task: PrivilegeTaskViewV1 =
        serde_json::from_value(shared_fixture()["tasks"]["awaiting_su_password"].clone()).unwrap();
    assert_eq!(task.task_id, binding.task_id);
    assert_eq!(task.phase, Some(TaskPhaseV1::WaitingUser));
    task.waiting_user_until = waiter.waiting_user_until(&binding.task_id, &binding.plan_id);
    assert!(task.waiting_user_until.is_some());
    let before = serde_json::to_string(&task).unwrap();
    // Discard the response as the transport would after an acknowledgement loss.
    desktop
        .respond(&binding, input("synthetic-lost-receipt"), true)
        .unwrap();

    // The first client only queries after loss. Another stale window separately
    // illustrates that the server will not deliver a second answer.
    assert!(desktop.pending_snapshot().is_empty());
    task.waiting_user_until = waiter.waiting_user_until(&binding.task_id, &binding.plan_id);
    assert!(task.waiting_user_until.is_none());
    let after = serde_json::to_string(&task).unwrap();
    for serialized in [before, after] {
        for private in [
            binding.prompt_id.as_str(),
            "daemon-one",
            "synthetic-lost-receipt",
            "account_password",
            "save_target",
        ] {
            assert!(!serialized.contains(private));
        }
    }
    let mut answer = pending.wait().await.unwrap();
    answer
        .use_once(|value| assert!(value == "synthetic-lost-receipt"))
        .unwrap();
    assert_eq!(
        answer.finish(AuthenticationOutcome::Unknown, unexpected_write),
        Ok(SaveResult::AuthenticationUnconfirmed)
    );
    assert_eq!(
        desktop.respond(&binding, input("synthetic-second"), false),
        Ok(DesktopPromptReceiptV1::AlreadyHandled)
    );
}

#[tokio::test]
async fn daemon_and_plan_changes_reject_old_bindings_and_leave_other_tasks_alone() {
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    let fixture = view("su_password");
    let old = register(&waiter, &fixture, Duration::from_secs(30));
    let old_key = binding_for(&desktop, &fixture.binding.task_id);

    let (restarted, restarted_desktop) = PrivilegePromptWaiter::new("daemon-two".into());
    let new = register(&restarted, &fixture, Duration::from_secs(30));
    let restarted_key = binding_for(&restarted_desktop, &fixture.binding.task_id);
    let mut wrong_instance = restarted_key.clone();
    wrong_instance.daemon_instance_id = old_key.daemon_instance_id.clone();
    assert_eq!(
        restarted_desktop.respond(&wrong_instance, input("synthetic-stale-instance"), false),
        Ok(DesktopPromptReceiptV1::Stale)
    );
    assert_eq!(
        restarted_desktop.cancel(&old_key),
        Err(DesktopPromptReceiptV1::Stale)
    );
    assert!(waiter.invalidate_plan(&old_key.task_id, &old_key.plan_id));
    assert_eq!(old.wait().await.err(), Some(PromptEnd::PlanChanged));

    let mut changed = fixture.clone();
    changed.binding.plan_id = "replacement-plan".into();
    changed.plan.host = "synthetic-other-host".into();
    let replacement = register(&waiter, &changed, Duration::from_secs(30));
    let new_key = binding_for(&desktop, &fixture.binding.task_id);
    assert_ne!(old_key.prompt_id, new_key.prompt_id);
    let mut wrong_plan = new_key;
    wrong_plan.plan_id = old_key.plan_id.clone();
    assert_eq!(
        desktop.cancel(&wrong_plan),
        Err(DesktopPromptReceiptV1::Stale)
    );
    assert!(!waiter.cancel_task(&old_key.task_id, &old_key.plan_id));
    assert_eq!(
        desktop.respond(&old_key, input("synthetic-stale-plan"), false),
        Ok(DesktopPromptReceiptV1::Stale)
    );
    assert_eq!(desktop.pending_snapshot()[0].plan.host, changed.plan.host);
    drop(replacement);
    drop(new);
    assert!(restarted_desktop.pending_snapshot().is_empty());
    assert!(desktop.pending_snapshot().is_empty());
}

#[tokio::test]
async fn cancellation_and_plan_invalidation_revoke_queued_and_claimed_material() {
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    let fixture = view("su_password");

    let queued = register(&waiter, &fixture, Duration::from_secs(30));
    let key = binding_for(&desktop, &fixture.binding.task_id);
    assert_eq!(
        desktop.respond(&key, input("synthetic-queued"), true),
        Ok(DesktopPromptReceiptV1::Received)
    );
    assert_eq!(desktop.cancel(&key), Ok(()));
    assert_eq!(queued.wait().await.err(), Some(PromptEnd::Cancelled));
    assert_eq!(
        desktop.respond(&key, input("synthetic-cancelled"), true),
        Ok(DesktopPromptReceiptV1::Stale)
    );

    let pending = register(&waiter, &fixture, Duration::from_secs(30));
    let key = binding_for(&desktop, &fixture.binding.task_id);
    desktop
        .respond(&key, input("synthetic-claimed"), true)
        .unwrap();
    let mut claimed = pending.wait().await.unwrap();
    assert!(waiter.cancel_task(&key.task_id, &key.plan_id));
    assert_eq!(
        claimed.use_once::<()>(|_| panic!()),
        Err(PromptEnd::Cancelled)
    );
    assert_eq!(
        claimed.finish(AuthenticationOutcome::Confirmed, unexpected_write),
        Err(PromptEnd::Cancelled)
    );

    let pending = register(&waiter, &fixture, Duration::from_secs(30));
    let key = binding_for(&desktop, &fixture.binding.task_id);
    desktop
        .respond(&key, input("synthetic-verifying"), true)
        .unwrap();
    let mut verifying = pending.wait().await.unwrap();
    verifying.use_once(|_| ()).unwrap();
    assert!(waiter.invalidate_plan(&key.task_id, &key.plan_id));
    assert_eq!(
        verifying.finish(AuthenticationOutcome::Confirmed, unexpected_write),
        Err(PromptEnd::PlanChanged)
    );
    assert!(waiter.0.registry.lock().unwrap().active.is_empty());
}

async fn await_removal(waiter: &PrivilegePromptWaiter) {
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            if waiter.0.registry.lock().unwrap().active.is_empty() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("expiry timer did not retire the prompt");
}

#[tokio::test]
async fn deadline_retires_offline_prompt_without_polling_and_late_answer_is_expired() {
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    let fixture = view("su_password");
    let pending = register(&waiter, &fixture, Duration::from_millis(80));
    let key = pending.0.prompt.view.binding.clone();
    assert_eq!(
        pending.0.prompt.input_deadline,
        pending.0.prompt.auth_deadline
    );

    // Look at the registry without using a public snapshot, since a snapshot
    // can itself retire a timed-out prompt if it beats the timer.
    await_removal(&waiter).await;
    assert!(desktop.pending_snapshot().is_empty());
    assert_eq!(pending.wait().await.err(), Some(PromptEnd::Expired));
    assert_eq!(
        desktop.respond(&key, input("synthetic-expired"), false),
        Ok(DesktopPromptReceiptV1::Expired)
    );
    assert_eq!(desktop.cancel(&key), Err(DesktopPromptReceiptV1::Expired));
}

#[tokio::test]
async fn deadline_releases_queued_input_and_revokes_unconfirmed_save() {
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    let fixture = view("su_password");
    for claim in [false, true] {
        let pending = register(&waiter, &fixture, Duration::from_millis(250));
        let key = binding_for(&desktop, &fixture.binding.task_id);
        assert_eq!(
            desktop.respond(&key, input("synthetic-deadline"), true),
            Ok(DesktopPromptReceiptV1::Received)
        );
        let entry = pending.0.prompt.clone();
        if claim {
            let mut answer = pending.wait().await.unwrap();
            answer.use_once(|_| ()).unwrap();
            await_removal(&waiter).await;
            assert_eq!(
                answer.finish(AuthenticationOutcome::Confirmed, unexpected_write),
                Err(PromptEnd::Expired)
            );
        } else {
            await_removal(&waiter).await;
            assert_eq!(pending.wait().await.err(), Some(PromptEnd::Expired));
        }
        assert!(matches!(
            *entry.state.lock().unwrap(),
            State::Closed(PromptEnd::Expired)
        ));
    }
}

#[tokio::test]
async fn drop_retires_waiting_received_and_verifying_prompts() {
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    let fixture = view("su_password");
    for stage in 0..3 {
        let pending = register(&waiter, &fixture, Duration::from_secs(30));
        let key = binding_for(&desktop, &fixture.binding.task_id);
        let entry = pending.0.prompt.clone();
        if stage >= 1 {
            desktop
                .respond(&key, input("synthetic-dropped"), true)
                .unwrap();
        }
        if stage == 2 {
            let mut answer = pending.wait().await.unwrap();
            answer.use_once(|_| ()).unwrap();
            drop(answer);
        } else {
            drop(pending);
        }
        assert!(matches!(
            *entry.state.lock().unwrap(),
            State::Closed(PromptEnd::Abandoned)
        ));
        assert!(waiter.0.registry.lock().unwrap().active.is_empty());
        assert_eq!(
            desktop.respond(&key, input("synthetic-after-drop"), false),
            Ok(DesktopPromptReceiptV1::Stale)
        );
    }

    let pending = register(&waiter, &fixture, Duration::from_secs(30));
    let task = tokio::spawn(pending.wait());
    task.abort();
    assert!(task.await.err().unwrap().is_cancelled());
    assert!(desktop.pending_snapshot().is_empty());
}

#[tokio::test]
async fn save_requires_explicit_intent_confirmed_authentication_and_bound_revision() {
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    for (kind, target) in [
        ("sudo_password", SaveTargetV1::LoginPassword),
        ("su_password", SaveTargetV1::SuPassword),
    ] {
        let fixture = view(kind);
        let pending = register(&waiter, &fixture, Duration::from_secs(300));
        let entries = desktop.pending_snapshot();
        assert_eq!(entries[0].save_target, Some(target));
        assert_eq!(entries[0].plan.identity, fixture.plan.identity);
        assert!(
            pending.0.prompt.auth_deadline - pending.0.prompt.input_deadline
                > Duration::from_secs(179)
        );
        let key = &entries[0].binding;
        desktop
            .respond(key, input("synthetic-verified"), true)
            .unwrap();
        let mut answer = pending.wait().await.unwrap();
        answer.use_once(|_| ()).unwrap();
        let result = answer.finish(AuthenticationOutcome::Confirmed, |write| {
            assert_eq!(write.binding, key);
            assert_eq!(write.plan, &fixture.plan);
            assert_eq!(write.target, target);
            assert!(write.value == "synthetic-verified");
            if write.expected_revision == "synthetic-host-revision" {
                Ok(())
            } else {
                Err("revision changed")
            }
        });
        assert_eq!(result, Ok(SaveResult::Saved));

        let pending = register(&waiter, &fixture, Duration::from_secs(30));
        let key = binding_for(&desktop, &fixture.binding.task_id);
        desktop
            .respond(&key, input("synthetic-verified-old-revision"), true)
            .unwrap();
        let mut answer = pending.wait().await.unwrap();
        answer.use_once(|_| ()).unwrap();
        assert_eq!(
            answer.finish(AuthenticationOutcome::Confirmed, |write| {
                assert_ne!(write.expected_revision, "synthetic-current-revision");
                Err("revision changed")
            }),
            Ok(SaveResult::Failed("revision changed"))
        );

        let pending = register(&waiter, &fixture, Duration::from_secs(30));
        let key = binding_for(&desktop, &fixture.binding.task_id);
        desktop
            .respond(&key, input("synthetic-rejected"), true)
            .unwrap();
        let mut answer = pending.wait().await.unwrap();
        answer.use_once(|_| ()).unwrap();
        assert_eq!(
            answer.finish(AuthenticationOutcome::Failed, unexpected_write),
            Ok(SaveResult::AuthenticationUnconfirmed)
        );
    }
    assert!(waiter.0.registry.lock().unwrap().active.is_empty());
}

#[tokio::test]
async fn otp_never_offers_saving_and_legacy_login_registries_stay_isolated() {
    let legacy = PromptWaiter::new();
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    let fixture = view("one_time_code");
    let pending = register(&waiter, &fixture, Duration::from_secs(30));
    let card = desktop.pending_snapshot().pop().unwrap();
    assert_eq!(card.challenge, ChallengeKindV1::OneTimeCode);
    assert_eq!(card.save_target, None);
    let (guard, rx) = legacy
        .register_and_wait("synthetic SSH login challenge")
        .await
        .unwrap();
    assert_eq!(legacy.pending_snapshot().len(), 1);
    assert_eq!(desktop.pending_snapshot().len(), 1);
    assert!(legacy
        .respond(&card.binding.prompt_id, "synthetic-wrong-route".into())
        .await
        .is_err());
    let mut legacy_binding = card.binding.clone();
    legacy_binding.prompt_id = guard.nonce().to_string();
    assert_eq!(
        desktop.respond(&legacy_binding, input("synthetic-wrong-route"), false),
        Ok(DesktopPromptReceiptV1::Stale)
    );
    assert_eq!(
        desktop.respond(&card.binding, input("synthetic-otp"), true),
        Err(SubmissionError::SaveNotAllowed)
    );
    assert_eq!(desktop.pending_snapshot().len(), 1);
    assert_eq!(
        desktop.respond(&card.binding, input("synthetic-otp"), false),
        Ok(DesktopPromptReceiptV1::Received)
    );
    let mut answer = pending.wait().await.unwrap();
    answer
        .use_once(|value| assert!(value == "synthetic-otp"))
        .unwrap();
    assert_eq!(
        answer.finish(AuthenticationOutcome::Confirmed, unexpected_write),
        Ok(SaveResult::NotRequested)
    );

    legacy
        .respond(guard.nonce(), "synthetic-legacy".into())
        .await
        .unwrap();
    assert!(rx.await.unwrap().answer() == "synthetic-legacy");
    assert!(legacy.pending_snapshot().is_empty());
    assert!(desktop.pending_snapshot().is_empty());
}

#[tokio::test]
async fn handled_old_prompt_cannot_claim_the_next_prompt_of_the_same_task() {
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    let fixture = view("sudo_password");
    let first = register(&waiter, &fixture, Duration::from_secs(30));
    let old = binding_for(&desktop, &fixture.binding.task_id);
    let duplicate = waiter.register(
        old.task_id.clone(),
        old.plan_id.clone(),
        fixture.plan.clone(),
        fixture.challenge,
        Instant::now() + Duration::from_secs(30),
        None,
    );
    assert_eq!(duplicate.err(), Some(RegisterError::AlreadyActive));
    desktop
        .respond(&old, input("synthetic-first"), false)
        .unwrap();
    let mut answer = first.wait().await.unwrap();
    answer
        .use_once(|value| assert!(value == "synthetic-first"))
        .unwrap();
    answer
        .finish(AuthenticationOutcome::Confirmed, unexpected_write)
        .unwrap();

    let next = waiter
        .register(
            old.task_id.clone(),
            old.plan_id.clone(),
            fixture.plan,
            fixture.challenge,
            Instant::now() + Duration::from_secs(30),
            Some("   ".into()),
        )
        .unwrap();
    let card = desktop.pending_snapshot().pop().unwrap();
    assert_ne!(old.prompt_id, card.binding.prompt_id);
    assert_eq!(card.save_target, None);
    assert_eq!(
        desktop.respond(&old, input("synthetic-replay"), false),
        Ok(DesktopPromptReceiptV1::AlreadyHandled)
    );
    assert_eq!(
        desktop.cancel(&old),
        Err(DesktopPromptReceiptV1::AlreadyHandled)
    );
    assert_eq!(
        desktop.respond(&card.binding, input("synthetic-bad-save"), true),
        Err(SubmissionError::SaveNotAllowed)
    );
    assert_eq!(desktop.pending_snapshot().len(), 1);
    desktop
        .respond(&card.binding, input("synthetic-second"), false)
        .unwrap();
    let mut answer = next.wait().await.unwrap();
    answer
        .use_once(|value| assert!(value == "synthetic-second"))
        .unwrap();
    answer
        .finish(AuthenticationOutcome::Confirmed, unexpected_write)
        .unwrap();
}

#[tokio::test]
async fn writer_for_one_task_does_not_block_another_tasks_response() {
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    let fixture = view("sudo_password");
    let mut other = view("su_password");
    other.plan.host = "synthetic-concurrent-host".into();
    let pending = register(&waiter, &fixture, Duration::from_secs(30));
    let other_pending = register(&waiter, &other, Duration::from_secs(30));
    let key = binding_for(&desktop, &fixture.binding.task_id);
    let other_key = binding_for(&desktop, &other.binding.task_id);
    desktop
        .respond(&key, input("synthetic-write"), true)
        .unwrap();
    let mut answer = pending.wait().await.unwrap();
    answer.use_once(|_| ()).unwrap();

    std::thread::scope(|scope| {
        let (writer_entered, entered) = std::sync::mpsc::channel();
        let (other_finished, finished) = std::sync::mpsc::channel();
        let writer = scope.spawn(move || {
            answer.finish(AuthenticationOutcome::Confirmed, |_| {
                writer_entered.send(()).unwrap();
                finished.recv_timeout(Duration::from_secs(3)).unwrap();
                Ok::<_, ()>(())
            })
        });
        entered.recv_timeout(Duration::from_secs(3)).unwrap();
        let cards = desktop.pending_snapshot();
        assert_eq!(cards.len(), 1);
        assert_eq!(cards[0].binding, other_key);
        assert!(waiter
            .waiting_user_until(&key.task_id, &key.plan_id)
            .is_none());
        assert_eq!(
            desktop.respond(&other_key, input("synthetic-other"), false),
            Ok(DesktopPromptReceiptV1::Received)
        );
        other_finished.send(()).unwrap();
        assert_eq!(writer.join().unwrap(), Ok(SaveResult::Saved));
    });

    let mut answer = other_pending.wait().await.unwrap();
    answer
        .use_once(|value| assert!(value == "synthetic-other"))
        .unwrap();
    answer
        .finish(AuthenticationOutcome::Confirmed, unexpected_write)
        .unwrap();
}

#[tokio::test]
async fn unwinding_save_callback_retires_the_prompt_and_releases_the_slot() {
    let (waiter, desktop) = PrivilegePromptWaiter::new("daemon-one".into());
    let fixture = view("su_password");
    let pending = register(&waiter, &fixture, Duration::from_secs(30));
    let key = binding_for(&desktop, &fixture.binding.task_id);
    desktop
        .respond(&key, input("synthetic-panic"), true)
        .unwrap();
    let mut answer = pending.wait().await.unwrap();
    answer.use_once(|_| ()).unwrap();
    let worker = tokio::spawn(async move {
        answer.finish::<()>(AuthenticationOutcome::Confirmed, |_| {
            panic!("simulated writer panic")
        })
    });
    assert!(worker.await.unwrap_err().is_panic());
    assert!(desktop.pending_snapshot().is_empty());
    assert!(waiter.0.registry.lock().unwrap().active.is_empty());
    assert_eq!(
        desktop.respond(&key, input("synthetic-post-panic"), false),
        Ok(DesktopPromptReceiptV1::AlreadyHandled)
    );
    drop(register(&waiter, &fixture, Duration::from_secs(30)));
}
