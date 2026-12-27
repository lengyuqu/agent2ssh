using System;
using System.Text.Json;

namespace Agent2SSHNative;

internal static class RemoteEnvironmentTests
{
    internal static void Verify()
    {
        const string response = """
            {"revision":"initial","definitions":[{"id":"probe","cwd":"/srv/probe","base":"default",
                "env_names":["KEEP","REMOVE"],"has_prelude":true}],"diagnostic":null}
            """;
        var snapshot = JsonSerializer.Deserialize<RemoteEnvironmentSnapshot>(response, DaemonClient.ReviewJson)!.Verify();
        var original = snapshot.Definitions[0];
        var visible = original.VisibleDefinition;
        Check(visible.Env.Count == 0 && visible.Prelude == null, "protected fields are absent from the editor baseline");
        Check(LocalEnvironmentEditorModel.Validate(visible, "probe", snapshot.VisibleSnapshot, remote: true) == null,
            "a Unix path reaches the peer validator");
        Check(LocalEnvironmentEditorModel.Validate(visible with { Base = "wsl" }, "probe", snapshot.VisibleSnapshot,
            remote: true, retainedVariables: 1) != null, "the WSL constraint also applies to retained variables");

        var clean = RemoteEnvironmentEdit.Preserve(new("save", "initial", "probe", visible), original,
            ["REMOVE", "KEEP", "NOT_FROM_THIS_ROW"], prelude: true);
        Check(clean.SameDraft(visible, original) && clean.RetainEnv.Length == 2, "untouched hidden fields remain retained");

        var changed = visible with { Description = "updated" };
        changed.Env.Add("NEW", "new fixture value");
        var edit = RemoteEnvironmentEdit.Preserve(new("save", "initial", "probe", changed), original,
            ["KEEP"], prelude: true);
        Check(!edit.SameDraft(visible, original), "a replacement changes the draft");
        using var wire = JsonDocument.Parse(JsonSerializer.Serialize(edit, LocalEnvironmentEditorApi.EditorJson));
        var request = wire.RootElement.GetProperty("request");
        var definition = request.GetProperty("definition");
        Check(request.GetProperty("expected_revision").GetString() == "initial" &&
            definition.GetProperty("env").GetProperty("NEW").GetString() == "new fixture value" &&
            !definition.GetProperty("env").TryGetProperty("KEEP", out _) && !definition.TryGetProperty("prelude", out _) &&
            wire.RootElement.GetProperty("retain_env")[0].GetString() == "KEEP" &&
            wire.RootElement.GetProperty("retain_prelude").GetBoolean(), "remote wire retains by name, without placeholder values");
        var remove = RemoteEnvironmentEdit.Preserve(new("delete", "initial", Id: "probe"), original, ["KEEP"], true);
        Check(remove.RetainEnv.Length == 0 && !remove.RetainPrelude, "deletes send no protected-field references");

        var preview = snapshot with { Definitions = [original with { Description = "updated", EnvNames = ["KEEP", "NEW"] }] };
        Check(!preview.MatchesPreview("initial", preview), "a matching projection at the original revision is insufficient");
        Check((preview with { Revision = "new" }).MatchesPreview("initial", preview),
            "read-back can report matching visible fields at a new revision");
        Check(!(preview with { Revision = "new", Definitions = [original] }).MatchesPreview("initial", preview),
            "a different projection cannot corroborate the preview");

        var local = new MonitorHealth(true, "0.6.0", 1, @"C:\local", Guid.NewGuid(), 5, true, null, null, []);
        var remote = local with { InstanceId = Guid.NewGuid(), ConfigDir = "/srv/peer", Pid = 2 };
        var target = new RemoteEnvironmentBinding(local, remote, "peer/test", "registry", true);
        Check(target.Prefix == $"remote-workflow/peer%2Ftest/registry/{remote.InstanceId:D}/" &&
            target.File == "/srv/peer/environments.toml", "route and file use the bound service identity");
        Check(!target.SameTarget(target with { Alias = "other" }) &&
            !target.SameTarget(target with { Registry = "changed" }) &&
            !target.SameTarget(target with { Remote = remote with { InstanceId = Guid.NewGuid() } }) &&
            !target.SameTarget(target with { Local = local with { InstanceId = Guid.NewGuid() } }),
            "a stale draft cannot cross an alias, registration or either daemon instance");
        Console.WriteLine("Remote environment editor checks passed.");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException("Remote environment editor: " + message);
    }
}
