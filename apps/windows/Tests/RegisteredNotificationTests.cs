using System;

namespace Agent2SSHNative;

internal static class RegisteredNotificationTests
{
    internal static void Verify()
    {
        RegisteredNotificationSession.RequireActiveSession(1, 0, 1);
        foreach (var (level, state, flags) in new[] { (1, 0, 0), (1, 0, -1), (1, 4, 1), (2, 0, 1) })
            Expect(RegisteredNotificationProblem.Locked, () =>
                RegisteredNotificationSession.RequireActiveSession(level, state, flags));
        Console.WriteLine("PASS B18 locked, unknown and disconnected session notification refusal");
        var now = DateTimeOffset.UtcNow;
        var broker = Guid.NewGuid();
        var peer = Guid.NewGuid();
        var selection = Guid.NewGuid();
        var eventId = Guid.NewGuid();
        var requestId = Guid.NewGuid();
        var source = new RegisteredNotificationSource("peer", new string('a', 64), broker, peer);
        const string privateMarker = "notice-private-fixture";
        var approval = RegisteredActivityEvent.Parse($$"""
            {"id":"{{eventId:D}}","event_type":"approval_requested","timestamp":"{{now:O}}",
             "data":{"id":"{{requestId:D}}","host":"host","command":"{{privateMarker}}","reason":"{{privateMarker}}"}
            }
            """)!;
        var route = RegisteredNotification.From(source, selection, approval)!;
        Check(route.Key.Id == requestId && route.Key.Kind == RegisteredNotificationKind.Approval, "Approval route uses data.id.");
        Check(!(route.ToString() + route.Title + RegisteredNotification.SystemBody).Contains(privateMarker, StringComparison.Ordinal),
            "Visible notification fields do not include event details.");
        Check(RegisteredNotification.From(source, selection, approval with { ApprovalId = null }) == null,
            "An event without an approval ID cannot create an approval notification.");
        Check(RegisteredNotification.From(source, selection, approval with { Id = null }) == null,
            "Synthetic stream gaps have no notification route.");

        var otherSelection = Guid.NewGuid();
        var history = new RegisteredNotificationHistory();
        Check(history.Add(route), "First delivery is shown.");
        Check(!history.Add(RegisteredNotification.From(source, selection, approval with { Id = Guid.NewGuid() })!),
            "Replay of the same approval remains a single delivery.");
        Check(history.Add(RegisteredNotification.From(source with { Alias = "other" }, otherSelection, approval)!), "Other alias is isolated.");
        Check(history.Add(RegisteredNotification.From(source with { Registry = new string('b', 64) }, otherSelection, approval)!),
            "A changed registry is isolated.");
        Check(history.Add(RegisteredNotification.From(source with { Instance = Guid.NewGuid() }, otherSelection, approval)!),
            "A restarted peer is isolated.");
        Check(history.Add(RegisteredNotification.From(source with { Broker = Guid.NewGuid() }, otherSelection, approval)!),
            "A replacement broker is isolated.");
        var anomaly = approval with { Id = requestId, Type = "anomaly_detected", ApprovalId = null };
        Check(history.Add(RegisteredNotification.From(source, selection, anomaly)!), "Same activity and approval IDs are disjoint.");

        Check(history.Resolve(route.Activation) == route && history.Resolve(requestId) == null,
            "Activation resolves an opaque route, never a bare backend ID.");
        route.RequireCurrent(source, selection);
        Expect(RegisteredNotificationProblem.ChangedService, () => route.RequireCurrent(source, otherSelection));
        Expect(RegisteredNotificationProblem.ChangedService, () => route.RequireCurrent(source with { Instance = Guid.NewGuid() }, selection));
        Expect(RegisteredNotificationProblem.ChangedService, () => route.RequireCurrent(null, null));

        var row = new Approval(requestId, "host", privateMarker, "high", now, 30, "pending", null);
        Check(route.RequirePending([row], now) == row, "The current pending request can be located.");
        Expect(RegisteredNotificationProblem.Gone, () => route.RequirePending([], now));
        Expect(RegisteredNotificationProblem.Gone, () => route.RequirePending([row with { Host = "other" }], now));
        Expect(RegisteredNotificationProblem.Gone, () => route.RequirePending([row, row], now));
        Expect(RegisteredNotificationProblem.Expired, () => route.RequirePending([row], now.AddSeconds(30)));
        Expect(RegisteredNotificationProblem.Decided, () => route.RequirePending([row with { Status = "approved" }], now));

        for (var index = 0; index < RegisteredNotificationHistory.Capacity; index++)
            history.Add(RegisteredNotification.From(source, selection, anomaly with { Id = Guid.NewGuid() })!);
        Check(history.Rows.Length == RegisteredNotificationHistory.Capacity && history.Resolve(route.Activation) == null,
            "A history entry removed from the notification center cannot be opened from a stale activation.");
        Check(!history.Add(route), "Evicting a visible row does not immediately re-enable duplicate delivery.");
    }

    private static void Expect(RegisteredNotificationProblem problem, Action action)
    {
        try { action(); }
        catch (RegisteredNotificationException error) when (error.Problem == problem) { return; }
        throw new InvalidOperationException($"Expected registered notification refusal {problem}.");
    }

    private static void Check(bool condition, string description)
    {
        if (!condition) throw new InvalidOperationException(description);
    }
}
