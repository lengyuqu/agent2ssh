using System;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record RemoteContainerService(string Alias, string Revision, MonitorHealth Local, MonitorHealth Remote,
    bool CanDiscover, bool CanExecute)
{
    internal const string Workflow = "remote.workflow";
    internal const string DiscoveryWorkflow = "remote.workflow.service_management";
    internal const string ExecutionWorkflow = "remote.workflow.advanced";
    internal const string Discovery = "containers.discover";
    internal const string Capture = "containers.capture-target";

    internal string Prefix => $"remote-workflow/{Uri.EscapeDataString(Alias)}/{Revision}/{Remote.InstanceId:D}/";

    internal bool Matches(RemoteContainerService current) =>
        Alias == current.Alias && Revision == current.Revision &&
        !current.Local.RestartedSince(Local) && !current.Remote.RestartedSince(Remote);

    internal static bool Supports(MonitorHealth health, string capability) => health.Capabilities?.Contains(capability) == true;

    internal static string ContainersPath(bool includeStopped, string? runtime) =>
        $"containers?includeStopped={(includeStopped ? "true" : "false")}" +
        (string.IsNullOrEmpty(runtime) ? "" : $"&runtime={Uri.EscapeDataString(runtime)}");

    internal static bool ValidReceipt(ExecRequest request, ExecResult reply) =>
        reply.Host == request.Host && reply.Command == request.Command &&
        reply.Stdout != null && reply.Stderr != null && !string.IsNullOrEmpty(reply.RiskLevel);
}

internal sealed record ContainerSelection(ContainerDiscoveryTarget Target, RemoteContainerService? Service)
{
    internal string ServiceLabel => Service is { } remote ? $"已登记服务 {remote.Alias}" : "本机";

    internal string Description => $"{ServiceLabel} · {Target.ContainerName} · {Target.Platform} · {Target.Context} · {Target.ContainerId}";

    internal string Confirmation(string command) =>
        $"服务：{ServiceLabel}\n容器：{Target.ContainerName}\n运行时：{Target.Platform}\n" +
        $"上下文：{(string.IsNullOrEmpty(Target.Context) ? "（默认）" : Target.Context)}\n" +
        $"容器 ID：{Target.ContainerId}\n" +
        (string.IsNullOrEmpty(Target.InstanceId) ? "" : $"创建标识：{Target.InstanceId}\n") +
        $"\n{command}";

    internal ExecRequest BindRequest(ExecRequest request)
    {
        var evidence = ContainerCaptureTarget.From(Target);
        if (request.Host != evidence.Host || request.Stdin != null)
            throw new InvalidOperationException("容器执行目标或标准输入已变化。");
        return request with { ContainerTarget = evidence, Force = Service == null ? request.Force : false };
    }
}
