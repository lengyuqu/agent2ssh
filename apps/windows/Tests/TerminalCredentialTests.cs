namespace Agent2SSHNative;

internal static class TerminalCredentialTests
{
    private sealed class Clock : TimeProvider
    {
        public override long TimestampFrequency => 1000;
        internal long Time;
        public override long GetTimestamp() => Time;
    }

    internal static async Task Verify()
    {
        var clock = new Clock();
        var left = new TerminalCredentialActions(clock);
        var right = new TerminalCredentialActions(clock);
        var login = TerminalCredentialKind.LoginPassword;
        var su = TerminalCredentialKind.SuPassword;
        var live = TerminalCredentialAvailability.Ready(new(
            Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid(), 37, 1,
            "fixture-lab", "fixture-ops", "fixture-route", "fixture-revision"));
        var original = live.Binding!;
        var other = TerminalCredentialAvailability.Ready(original with { Pane = Guid.NewGuid(), Terminal = Guid.NewGuid() });
        List<TerminalCredentialIntent> submitted = [];
        List<string> shown = [];
        var pending = new TaskCompletionSource<TerminalCredentialReceipt>(TaskCreationOptions.RunContinuationsAsynchronously);
        Task<TerminalCredentialReceipt> Send(TerminalCredentialIntent intent)
        {
            submitted.Add(intent);
            return pending.Task;
        }

        var leftChoice = left.Prepare(() => live)!;
        var rightChoice = right.Prepare(() => other)!;
        var wait = right.Submit(rightChoice, login, () => other, Send, shown.Add);
        Check(right.Prepare(() => other) == null, "second right gesture is disabled while waiting");
        await right.Submit(rightChoice, login, () => other, Send, shown.Add);

        live = TerminalCredentialAvailability.Ready(original with { ConnectionGeneration = 38 });
        await left.Submit(leftChoice, su, () => live, Send, shown.Add);
        Check(submitted.Count == 1 && submitted[0].Binding.Pane == other.Binding!.Pane && submitted[0].Kind == login, "clicked pane and credential fixed");
        Check(shown.Contains(TerminalCredentialActions.Message(TerminalCredentialReceipt.Stale)), "stale generation feedback");
        pending.SetResult(TerminalCredentialReceipt.Unknown);
        await wait;
        await right.Submit(rightChoice, login, () => other, Send, shown.Add);
        Check(submitted.Count == 1 && shown.Last() == TerminalCredentialActions.Message(TerminalCredentialReceipt.Unknown),
            "unknown result remains visible and no retry");

        var expired = left.Prepare(() => live)!;
        clock.Time = 20000;
        await left.Submit(expired, su, () => live, Send, shown.Add);
        Check(submitted.Count == 1 && shown.Last() == TerminalCredentialActions.Message(TerminalCredentialReceipt.Expired), "expiry");
        var cancelled = left.Prepare(() => live)!;
        left.Invalidate();
        await left.Submit(cancelled, su, () => live, Send, shown.Add);
        Check(submitted.Count == 1, "invalidated selection");
        Check(left.Prepare(() => TerminalCredentialAvailability.Blocked("fixture legacy service")) == null, "old daemon");
        Check(TerminalCredentialActions.Shortcut(true, true, true, false, 'P') == login, "login shortcut");
        Check(TerminalCredentialActions.Shortcut(true, true, true, false, 'U') == su, "su shortcut");
        Check(TerminalCredentialActions.Shortcut(true, true, false, false, 'P') == null, "command palette chord");
        Check(TerminalCredentialActions.Shortcut(true, true, true, true, 'U') == null, "AltGr composition");
        async Task<TerminalCredentialActions.Choice> Missing()
        {
            var choice = left.Prepare(() => live)!;
            await left.Submit(choice, su, () => live, _ => Task.FromResult(TerminalCredentialReceipt.Missing), shown.Add);
            Check(left.OffersFallback(choice), "missing allows scoped continuation");
            return choice;
        }
        var manual = await Missing();
        int manualCount = 0;
        Task<TerminalCredentialReceipt> SendManual(TerminalCredentialIntent intent, string value)
        {
            Check(intent.Binding == manual.Binding && intent.Gesture == manual.Gesture && value == "fixture-entry",
                "typed entry stays on the original missing choice");
            manualCount++;
            return Task.FromResult(TerminalCredentialReceipt.Sent);
        }
        await left.SubmitMissing(manual, "fixture-entry", () => live, SendManual, null, shown.Add);
        await left.SubmitMissing(manual, "fixture-entry", () => live, SendManual, null, shown.Add);
        Check(manualCount == 1, "manual continuation is used once");
        var abandoned = await Missing();
        bool cancelledMissing = false;
        left.CloseMissing(abandoned, () => live, _ => cancelledMissing = true, shown.Add);
        await left.SubmitMissing(abandoned, "fixture-entry", () => live, SendManual, null, shown.Add);
        Check(cancelledMissing && manualCount == 1, "cancel sends no input");
        var editor = await Missing();
        TerminalCredentialBinding? edited = null;
        left.CloseMissing(editor, () => live, null, shown.Add, binding => { edited = binding; return true; });
        Check(edited == editor.Binding && manualCount == 1, "edit keeps the original host binding");
        Console.WriteLine("PASS terminal credential choice binding, expiry, in-flight exclusion, unknown receipt, shortcuts and old daemon");
    }

    private static void Check(bool condition, string scope)
    {
        if (!condition) throw new InvalidOperationException(scope);
    }
}
