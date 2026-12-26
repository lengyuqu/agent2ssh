using System.Text.Json;
using Agent2SSHNative;

internal static class LocalEnvironmentCaptureTests
{
    internal static void Verify()
    {
        var current = new LocalEnvironmentDefinition("fixture", "description", "cmd", null,
            Path.GetFullPath(Path.GetTempPath()), "set A2S_READY=1", new() { ["A2S_VALUE"] = " spaced\nvalue " });
        var snapshot = new LocalEnvironmentSnapshot("initial", [current], null);
        Check(LocalEnvironmentEditorModel.Validate(current, "fixture", snapshot) == null, "complete cmd definition");
        Check(LocalEnvironmentEditorModel.Validate(current, null, snapshot) != null, "duplicate ID");
        Check(LocalEnvironmentEditorModel.Validate(current with { Id = "docker" }, null, snapshot) != null, "reserved ID");
        Check(LocalEnvironmentEditorModel.Validate(current with { Base = "wsl" }, "fixture", snapshot) != null, "WSL environment variables rejected");
        Check(LocalEnvironmentEditorModel.Validate(current with { Cwd = "relative" }, "fixture", snapshot) != null, "relative work directory rejected");
        Check(LocalEnvironmentEditorModel.Validate(current with { Prelude = "line1\nline2" }, "fixture", snapshot) != null, "multiline prelude rejected");
        var wanted = current with { Id = "renamed" };
        var save = new LocalEnvironmentEdit("save", snapshot.Revision, current.Id, wanted);
        using var payload = JsonDocument.Parse(LocalEnvironmentEditorApi.SerializeEdit(save));
        Check(payload.RootElement.GetProperty("expected_revision").GetString() == "initial" &&
            payload.RootElement.GetProperty("original_id").GetString() == current.Id &&
            payload.RootElement.GetProperty("definition").GetProperty("env").GetProperty("A2S_VALUE").GetString() == " spaced\nvalue " &&
            !payload.RootElement.TryGetProperty("id", out _), "CLI wire request preserves value and omits unrelated fields");
        Check(LocalEnvironmentEditorApi.SerializeEdit(new("snapshot")) == "{\"action\":\"snapshot\"}", "snapshot sends only action");
        Check(!LocalEnvironmentEditorModel.Observed(save, snapshot with { Revision = "new", Definitions = [current, wanted] }), "rename requires original ID gone");
        Check(LocalEnvironmentEditorModel.Observed(save, snapshot with { Revision = "new", Definitions = [wanted] }), "read-back recognizes applied rename");
        Check(!LocalEnvironmentEditorModel.Observed(save, snapshot with { Definitions = [wanted] }), "unchanged revision is insufficient");
        var delete = new LocalEnvironmentEdit("delete", snapshot.Revision, Id: current.Id);
        Check(LocalEnvironmentEditorModel.Observed(delete, snapshot with { Revision = "new", Definitions = [] }), "delete read-back checks ID and revision");

        var docker = new ContainerDiscoveryTarget("docker:old-id", "docker", "local", "old-id", "same-name",
            "fixture", "Up 5 seconds", ["exec", "-it", "old-id", "/bin/sh"], "docker.exe", null);
        Check(ContainerModel.CaptureChange(docker, [docker with { Status = "Up 6 seconds" }]) == null,
            "elapsed running time is not part of identity");
        Check(ContainerModel.CaptureChange(docker, [docker with { Id = "docker:new-id", ContainerId = "new-id" }]) == "同名容器已更换。",
            "same display name does not authorize a replacement");
        Check(ContainerModel.CaptureProblem(docker with { Status = "Up 6 seconds (Paused)" }) != null, "paused container rejected");
        Check(ContainerModel.CaptureChange(docker, [docker with { Status = "Exited (0)" }])?.Contains("未运行") == true, "stopped container rejected");
        Check(ContainerModel.CaptureChange(docker, [docker with { ExecArgs = ["exec", "other"] }]) != null, "runtime argv change rejected");
        Check(ContainerModel.CaptureProblem(docker with { Platform = "k8s", Status = "running" })?.Contains("交互式") == true,
            "interactive-only runtime explained");
        var apple = docker with { Platform = "apple", InstanceId = "first", Status = "running" };
        Check(ContainerModel.CaptureChange(apple, [apple with { InstanceId = "second" }]) != null, "creation identity change rejected");
        var target = ContainerCaptureTarget.From(docker);
        var request = new ExecRequest(target.Host, "printf fixture") { ContainerTarget = target };
        using var wire = JsonDocument.Parse(JsonSerializer.Serialize(request, DaemonClient.ReviewJson));
        var evidence = wire.RootElement.GetProperty("container_target");
        Check(wire.RootElement.GetProperty("host").GetString() == "local:docker:old-id" &&
            evidence.GetProperty("target_id").GetString() == docker.Id &&
            evidence.GetProperty("exec_args")[2].GetString() == docker.ContainerId &&
            !evidence.TryGetProperty("container_name", out _), "bound capture serializes exact discovery evidence");
        Console.WriteLine("local environment and container capture models passed");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new Exception("local environment/capture: " + message);
    }
}
