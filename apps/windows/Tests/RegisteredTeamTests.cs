using System;
using System.IO;
using System.Text.Json;
using System.Threading;
using Agent2SSHNative;

internal static class RegisteredTeamTests
{
    internal static void Verify()
    {
        const string current = """
            {"hosts":[{"name":"shared","host":"peer-before","tags":["old"]},{"name":"same","host":"same-host"}],"risk_rules":"# old\n","playbooks":null}
            """;
        const string input = """
            {"hosts":[{"name":"shared","host":"peer-after","tags":["new"],"password":"fixture-hidden"},{"name":"added","host":"fixture"},{"name":"same","host":"same-host"}],"risk_rules":"# new\n","playbooks":null}
            """;
        var source = RegisteredTeamInput.FromConfig(Json(input));
        var delta = new ConfigDiffPreview(["added"], ["same"], ["shared"], "overwrite", null, "fixture summary");
        RegisteredTeamModel.CheckBundle(source.Bundle);
        RegisteredTeamModel.CheckDelta(delta, source.Bundle);
        var plan = new RegisteredTeamPreview(source, Json(current), delta);
        var description = plan.Describe();
        Check(description.Contains("新增 added") && description.Contains("peer-before:22 → peer-after:22") &&
            description.Contains("标签：old → new") && description.Contains("risk_rules.toml") && description.Contains("SHA-256") &&
            !description.Contains("fixture-hidden"), "show concrete change without credentials");
        Check(plan.SameRemoteState(plan with { Delta = delta with { HostsToAdd = ["added"], Summary = "display only" } }),
            "equal refreshed diff");
        Check(!plan.SameRemoteState(plan with { Baseline = Json(current.Replace("peer-before", "peer-concurrent")) }),
            "same host counts and names do not conceal remote edits");
        Check(!plan.SameRemoteState(plan with { Delta = delta with { RiskRulesChange = "new" } }), "reject changed file operation");
        Reject<InvalidDataException>(() => RegisteredTeamModel.CheckDelta(delta with { HostsToAdd = ["shared"] }, source.Bundle),
            "diff must cover exact hosts");
        Reject<InvalidDataException>(() => RegisteredTeamModel.CheckBundle(source.Bundle, exporting: true), "block credential export");
        Check(RegisteredTeamModel.MatchesReceipt(plan, new(1, 1, 1, true, false)) &&
            !RegisteredTeamModel.MatchesReceipt(plan, new(1, 1, 1, false, false)), "check exact receipt counts and files");

        var preview = RegisteredTeamPrefill.Parse("ssh_config_import_preview", $"{{\"config\":{input}}}");
        Check(preview.Section == RegisteredTeamSection.ImportPreview && preview.Config != null && preview.Path == null,
            "MCP preview link keeps its draft only");
        Check(RegisteredTeamPrefill.Parse("ssh_config_import", """{"path":"C:/fixture/import.json"}""").Path?.EndsWith("import.json") == true,
            "Windows file prefill");
        Reject<ArgumentException>(() => RegisteredTeamPrefill.Parse("ssh_config_import", $"{{\"path\":\"C:/fixture\",\"config\":{input}}}"),
            "ambiguous link inputs");
        Check(RegisteredTeamPrefill.Parse("templates", """{"id":"development"}""").Template == "development", "exact template link");

        var local = Health("C:/fixture/broker", 3001);
        var peer = Health("C:/fixture/peer", 3002);
        var bound = new RegisteredConnectionBinding("registered-peer", new(new string('a', 64), [new("registered-peer")]), local, peer, true);
        var target = new RegisteredManagementBinding(bound, [], true, true, true, true, true, true, true);
        RegisteredTeamModel.RequireAccess(target, templates: true);
        Reject<MonitorReadException>(() => RegisteredTeamModel.RequireAccess(target with { Settings = false }), "complete management");
        Reject<InvalidOperationException>(() => RegisteredTeamModel.RequireAccess(target with { Trusted = false }), "trusted transport");
        Reject<MonitorReadException>(() => RegisteredTeamModel.RequireAccess(target with
        { Connection = bound with { Local = local with { Capabilities = [RegisteredSettingsBinding.Capability] } } }), "broker capability");
        Reject<MonitorReadException>(() => RegisteredTeamModel.RequireAccess(target with
        { Connection = bound with { Peer = peer with { Capabilities = [RegisteredTeamModel.Capability, RegisteredSettingsBinding.Capability] } } }, true),
            "template and snapshot capabilities on peer");

        var template = new ConfigTemplateInfo("development", "Development", "Fixture", ["policy.toml", "execution_limits.toml"]);
        var rollback = new ConfigSnapshotInfo("snapshot-exact", "pre-template", DateTimeOffset.UnixEpoch, ["policy.toml"]);
        var receipt = new ConfigTemplateApplyResponse(template.Id, template.Files, rollback.Id, rollback);
        RegisteredTeamModel.CheckTemplateReceipt(template, receipt);
        Reject<InvalidDataException>(() => RegisteredTeamModel.CheckTemplateReceipt(template,
            receipt with { RollbackSnapshotId = "snapshot-other" }), "reject mismatched rollback id");
        Check(!RegisteredTeamModel.SameTemplate(template, template with { Files = ["execution_limits.toml"] }), "reject changed template manifest");

        string path = Path.GetTempFileName();
        try
        {
            File.WriteAllText(path, input);
            var file = RegisteredTeamInput.ReadFile(path, CancellationToken.None).GetAwaiter().GetResult();
            file.RequireUnchanged(CancellationToken.None).GetAwaiter().GetResult();
            File.AppendAllText(path, "\n");
            Reject<InvalidOperationException>(() => file.RequireUnchanged(CancellationToken.None).GetAwaiter().GetResult(), "frozen file bytes");
        }
        finally { File.Delete(path); }
        Console.WriteLine("RegisteredTeamTests PASS");
    }

    private static JsonElement Json(string raw)
    {
        using var document = JsonDocument.Parse(raw);
        return document.RootElement.Clone();
    }

    private static MonitorHealth Health(string dir, int pid) => new(true, "0.6.0", pid, dir, Guid.NewGuid(),
        30, true, null, null, [RegisteredTeamModel.Capability, RegisteredSettingsBinding.Capability, "config.templates", "config.snapshots"]);

    private static void Reject<T>(Action test, string name) where T : Exception
    {
        try { test(); }
        catch (T) { return; }
        Check(false, name);
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Registered team regression: {message}");
    }
}
