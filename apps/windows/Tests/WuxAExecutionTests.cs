using System.Text.Json;

namespace Agent2SSHNative;

internal static class WuxAExecutionTests
{
    internal static void Verify()
    {
        var alpha = new HostEntry("alpha", "127.0.0.1", "test", 2222, JumpHost: "jump");
        var beta = new HostEntry("beta", "127.0.0.1", "test", 2223);
        var jump = new HostEntry("jump", "127.0.0.1", "test", 2224, ProxyId: "hop");
        var proxy = new HostProxy("hop", "测试代理", "socks5", "127.0.0.1", 1080, null);
        HostEntry[] hosts = [alpha, beta, jump, new("delta", "127.0.0.1"), new("epsilon", "127.0.0.1")];
        HostProxy[] proxies = [proxy];
        var pane = SharedHostRoute.Create(alpha.Name, hosts, proxies)!;
        Check(ReferenceEquals(ExecutionModel.ResolveEntryRoute(alpha, pane, hosts, proxies), pane), "terminal keeps bound route");
        Check(ExecutionModel.ResolveEntryRoute(beta, null, hosts, proxies)?.Host == beta, "host row uses its own host");
        Check(ExecutionModel.ResolveEntryRoute(beta, pane, hosts, proxies) == null, "pane route cannot become sidebar alias");
        Check(ExecutionModel.ResolveEntryRoute(alpha, pane, [alpha, beta, jump with { Port = 2225 }], proxies) == null,
            "jump change invalidates terminal route");
        Check(ExecutionModel.ResolveEntryRoute(alpha, pane, hosts, [proxy with { Port = 1081 }]) == null,
            "proxy change invalidates terminal route");
        Check(ExecutionModel.ResolveEntryRoute(alpha, pane, [.. hosts, alpha], proxies) == null,
            "ambiguous saved host requires reselection");
        Check(ExecutionModel.ResolveEntryRoute(alpha, pane, [beta], proxies) == null, "removed terminal target does not fall back");

        var empty = new ExecutionDraftInput("", "", false, "", "", "", false, false);
        var draft = empty with { Command = "printf for-alpha", Stdin = "draft\n", HasPreview = true };
        Check(!empty.RequiresChoice(false, null), "clean draft opens directly");
        Check(draft.RequiresChoice(false, null), "target or mode change requires a choice");
        Check(draft.RequiresChoice(true, "printf selection"), "selection overwrite on same target requires a choice");
        Check(!draft.RequiresChoice(true, null), "opening the same target preserves the draft");
        Check((empty with { FileInput = true }).RequiresChoice(false, null), "file stdin is draft content");
        Check((empty with { HasPreview = true }).RequiresChoice(false, null), "preview is draft content");
        Check(ExecutionDraftInput.NextCommand(draft.Command, "replacement", ExecutionDraftChoice.Keep) == draft.Command,
            "cancel preserves the existing command");
        Check(ExecutionDraftInput.NextCommand(draft.Command, null, ExecutionDraftChoice.StartNew) == "",
            "new target starts clean");
        Check(ExecutionDraftInput.NextCommand(draft.Command, null, ExecutionDraftChoice.Carry) == draft.Command,
            "explicit carry preserves the existing command");
        Check(ExecutionDraftInput.NextCommand(draft.Command, "replacement", ExecutionDraftChoice.Carry) == "replacement",
            "explicit selection prefill replaces the command");

        var selected = ExecutionBatchSelection.Create(hosts.Select(item => item.Name), ["alpha"]);
        var routes = selected.All.Select(name => SharedHostRoute.Create(name, hosts, proxies)!).ToArray();
        Check(selected.All.Length == 5 && selected.Visible.SequenceEqual(["alpha"]), "filter preserves four hidden choices");
        Check(ExecutionBatchScope.Create(selected, routes, ExecutionBatchChoice.Cancel) == null, "cancel confirms no scope");
        var visible = ExecutionBatchScope.Create(selected, routes, ExecutionBatchChoice.Visible)!;
        var all = ExecutionBatchScope.Create(selected, routes, ExecutionBatchChoice.All)!;
        Check(visible.Targets.SequenceEqual(["alpha"]) && all.Targets.SequenceEqual(selected.All), "explicit visible and all scopes");
        Check(ExecutionBatchScope.Create(ExecutionBatchSelection.Create(selected.All, ["other"]), routes,
            ExecutionBatchChoice.Visible) == null, "cannot confirm an empty visible set");
        Check(ExecutionBatchScope.Create(selected, routes.Skip(1).ToArray(), ExecutionBatchChoice.All) == null,
            "cannot confirm a partial route directory");
        Check(ExecutionBatchScope.Create(selected, routes.Reverse().ToArray(), ExecutionBatchChoice.All) == null,
            "cannot pair target names with the wrong route");

        foreach (var scope in new[] { visible, all })
        {
            string[] shown = JsonSerializer.SerializeToElement(scope.Preview("echo scope", 15)).GetProperty("hosts")
                .EnumerateArray().Select(item => item.GetString()!).ToArray();
            var foreground = scope.Request("echo scope", false, 15);
            var background = scope.Request("echo scope", false, 15) with { RequestId = "model-only" };
            Check(shown.SequenceEqual(foreground.Hosts) && shown.SequenceEqual(background.Hosts),
                "preview, foreground and background share exactly the confirmed targets");
            Check(foreground.ExpectedRoutes!.Select(route => route.Profiles[0].Name).SequenceEqual(shown),
                "foreground route aliases match the request");
            Check(ReferenceEquals(background.ExpectedRoutes, foreground.ExpectedRoutes), "background reuses the frozen routes");
            Check(scope.IsCurrent(selected, hosts, proxies), "unchanged directory retains confirmation");
            Check(!scope.IsCurrent(ExecutionBatchSelection.Create(selected.All, selected.All), hosts, proxies),
                "changing filter visibility requires confirmation again");
            Check(!scope.IsCurrent(selected, hosts.Select(item => item == beta ? beta with { Port = 9999 } : item).ToArray(), proxies),
                "changed hidden route invalidates the confirmation");
        }
        Console.WriteLine("PASS WUX-A pane/row routes, draft decisions and shared 5→1 batch scope");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"WUX-A: {message}");
    }
}
