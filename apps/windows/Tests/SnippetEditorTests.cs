using System.Text.Json;
using Agent2SSHNative;

internal static class SnippetEditorTests
{
    internal static void Verify()
    {
        VerifyParameterPayload();
        VerifyRowErrors();
        VerifyOneShotPreview();
        VerifyMultiHostRoutes();
        VerifyMultiHostOutcomes();
        Console.WriteLine("Snippet editor: parameter payload, ordered routing, one-shot preview and per-host outcomes OK");
    }

    private static void VerifyParameterPayload()
    {
        const string notes = "  中文 | 说明\r\n第二行\n ";
        const string defaultValue = "  第一行|值\n第二行 ";
        var parameters = new SnippetParameter[]
        {
            new("空 默认", Description: "", Default: "", Required: true),
            new("缺省|参数", Description: null, Default: null),
            new("中文", Description: notes, Default: defaultValue)
        };
        var original = new Snippet("旧定义", "echo {{中文}}", null) { Params = parameters, Favorite = false };
        var reordered = new[] { parameters[2], parameters[0], parameters[1] };
        var edited = original with { Params = SnippetModel.ParametersForSave(original, reordered) };
        var payload = JsonSerializer.Serialize(edited, DaemonClient.ReviewJson);
        var restored = JsonSerializer.Deserialize<Snippet>(payload, DaemonClient.ReviewJson);
        Check(restored?.Params?.SequenceEqual(reordered) == true && restored.Favorite == false, "special values and row order survive JSON round trip");
        Check(SnippetModel.EditedText(notes, notes.ReplaceLineEndings("\r"), notes.ReplaceLineEndings("\r")) == notes,
            "an untouched field retains its original newline spelling");
        Check(SnippetModel.EditedText(null, "", "") == null && SnippetModel.EditedText("", "", "") == "",
            "absent and empty values stay distinct");
        Check(SnippetModel.EditedText(null, "", "  一|二\r三  ") == "  一|二\n三  ", "new field keeps spaces and line breaks");
        Check(SnippetModel.ParametersForSave(original, []) is { Length: 0 }, "clearing definitions sends an explicit empty list");
        Check(SnippetModel.ParametersForSave(original with { Params = null }, []) == null, "legacy definition can still omit params");
        var clear = JsonSerializer.Serialize(edited with { Params = SnippetModel.ParametersForSave(original, []) }, DaemonClient.ReviewJson);
        using var clearDoc = JsonDocument.Parse(clear);
        Check(clearDoc.RootElement.GetProperty("params").GetArrayLength() == 0, "clear payload reaches daemon as []");
        Check(SnippetModel.RequiredMissing(edited, new Dictionary<string, string>()) == null, "empty default satisfies required parameter");
    }

    private static void VerifyRowErrors()
    {
        SnippetParameter[] rows = [new("重复"), new(""), new("重复"), new("空格 "), new("x}}"), new("合法 | 名称", Default: "", Required: true)];
        var errors = SnippetModel.ParameterErrors(rows);
        Check(errors.Length == rows.Length && errors.Take(5).All(error => error != null) && errors[5] == null,
            "blank, padded, duplicate and unaddressable names have row-local errors");
    }

    private static void VerifyOneShotPreview()
    {
        var definition = new Snippet("name", "echo {{a}}", null);
        var route = SharedHostRoute.Create("host", [new HostEntry("host", "127.0.0.1", "user", 22)], [])!;
        var parameters = new Dictionary<string, string> { ["a"] = "one\u001fb\u001dtwo" };
        var selected = new[] { "host", "other" };
        var input = new SnippetRunInput(selected, parameters, false);
        parameters["a"] = "changed";
        selected[0] = "changed";
        var preview = new SnippetPreviewState();
        var plan = new SnippetRunBinding(input, [route.Expectation], definition, "echo one");
        preview.Bind(plan);
        Check(preview.Take(new(["host", "other"], parameters, false), plan) == null, "changing values blocks submission");
        Check(preview.Take(new(["other", "host"], input.Parameters, false), plan) == null, "changing target order blocks submission");
        Check(preview.Take(new(["other"], input.Parameters, false), plan) == null, "changing target selection blocks submission");
        Check(preview.Take(new(["host", "other"], input.Parameters, true), plan) == null, "changing force blocks submission");
        Check(preview.Take(new(["host", "other"], new Dictionary<string, string> { ["a"] = "one", ["b"] = "two" }, false), plan) == null,
            "control characters cannot create an equivalent binding");
        Check(preview.Take(input, plan with { }) == null, "a different confirmation cannot consume this preview");
        Check(preview.Take(input, plan) is { Definition.Name: "name" } frozen && frozen.Input.Hosts[0] == "host",
            "dispatch uses the frozen hosts and definition");
        Check(preview.Take(input, plan) == null, "the same preview can only be submitted once");
        preview.Bind(plan);
        preview.Clear();
        Check(preview.Take(input, plan) == null, "invalidation also consumes unused previews");
    }

    private static void VerifyMultiHostRoutes()
    {
        var jump = new HostEntry("jump", "localhost", "dev", 2202);
        var first = new HostEntry("first", "127.0.0.1", "dev", 2201, ["prod"], JumpHost: "jump", Group: "g");
        var second = new HostEntry("second", "127.0.0.1", "dev", 2202, ["stage"], Group: "g");
        HostEntry[] hosts = [first, second, jump];
        var inventory = new SnippetInventory(hosts,
            hosts.Select(host => SharedHostRoute.Create(host.Name, hosts, [])!.Expectation).ToArray());
        HostGroup[] groups = [new("g", "Ops", "", 0)];
        var visible = SnippetTargetModel.Visible(hosts, groups, "Ops 2202", "g", "stage");
        Check(visible.Select(host => host.Name).SequenceEqual(["second"]), "filters combine label, address, group and tag");
        Check(SnippetTargetModel.Routes(inventory, []) == null, "empty target selection stays empty");
        Check(SnippetTargetModel.Routes(inventory, ["first", "missing"]) == null, "a missing host invalidates the whole target set");
        Check(SnippetTargetModel.Routes(inventory, ["first", "first"]) == null, "duplicate targets are invalid");
        var ordered = SnippetTargetModel.Routes(inventory, ["second", "first"])!;
        Check(ordered.Select(route => route.Profiles[0].Name).SequenceEqual(["second", "first"]),
            "route order follows explicit target order");
        var changed = ordered[1] with { Profiles = [first, jump with { Port = 9999 }] };
        Check(!SnippetTargetModel.SameRoutes(ordered, [ordered[0], changed]), "changing a jump host invalidates the route");
        Check(!SnippetTargetModel.SameRoutes(ordered, ordered.Reverse().ToArray()), "reordering routes invalidates the plan");
        var modifiedTags = new SnippetInventory([first with { Tags = ["stage"] }, second, jump], inventory.Routes);
        Check(!SnippetTargetModel.SameTargetSettings(inventory, modifiedTags, ["first"]), "changes to target tags invalidate the plan");
        var definition = new Snippet("check", "echo hi", null) { Params = [new("input")] };
        Check(SnippetTargetModel.SameDefinition(definition, definition with { Params = [new("input")] }) &&
            !SnippetTargetModel.SameDefinition(definition, definition with { Params = [new("input", Default: "changed")] }),
            "equivalence checks complete parameter definitions by value");
        var input = new SnippetRunInput(["second", "first"], new Dictionary<string, string>(), false);
        var request = DaemonClient.SnippetRunBody(definition, input, false, ordered);
        Check(request["expected_routes"]?[1]?["profiles"]?[1]?["name"]?.GetValue<string>() == "jump" &&
            request["expected_snippet"]?["name"]?.GetValue<string>() == "check" &&
            request["hosts"]?[0]?.GetValue<string>() == "second", "execution wires the expected definition and ordered full routes");
        Check(DaemonClient.SnippetRunBody(definition, input, true)["expected_routes"] == null, "preview makes no route-validation claim");
    }

    private static void VerifyMultiHostOutcomes()
    {
        var input = new SnippetRunInput(["ok", "failed", "pre", "unknown", "missing", "duplicate"],
            new Dictionary<string, string>(), false);
        var plan = new SnippetRunBinding(input, [], new("check", "echo hi", null), "echo hi");
        var failed = new ExecResult("failed", "echo hi", 7, "out", "err", 1, "low", false, 0, false);
        var response = new SnippetRunResponse(Guid.NewGuid(), new(
            [
                new("failed", failed, null),
                new("ok", failed with { Host = "ok", ExitCode = 0 }, null),
                new("pre", null, "ssh connection failed") { ErrorDetails = new() { Dispatched = false, OutcomeUnknown = false } },
                new("unknown", null, "connection lost") { ErrorDetails = new() { Dispatched = true, OutcomeUnknown = true } },
                new("duplicate", null, "first result"), new("duplicate", failed, null)
            ], 6, 1, 5, 0, false, 1, 1));
        var results = SnippetHostOutcome.FromResponse(plan, response);
        Check(results.Select(row => row.Host).SequenceEqual(input.Hosts), "render targets in the confirmed order");
        Check(results.Select(row => row.State).SequenceEqual([SnippetHostState.Succeeded, SnippetHostState.Failed,
            SnippetHostState.NotDispatched, SnippetHostState.Unknown, SnippetHostState.Unknown, SnippetHostState.Unknown]),
            "distinguish success, failed exit, pre-dispatch failure, unknown, missing and duplicate rows");
        Check(results.Where(row => row.Retryable).Select(row => row.Host).SequenceEqual(["failed", "pre"]),
            "only failures with conclusive evidence are eligible for retry");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException("Snippet editor: " + message);
    }
}
