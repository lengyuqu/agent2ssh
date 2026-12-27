using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

internal enum RegisteredNotificationProblem { ChangedService, ChangedAccess, Unavailable, Locked, Busy, Gone, Expired, Decided, GatePaused }

internal sealed class RegisteredNotificationException(RegisteredNotificationProblem problem) : InvalidOperationException
{
    internal RegisteredNotificationProblem Problem { get; } = problem;

    public override string Message => Problem switch
    {
        RegisteredNotificationProblem.ChangedService => "通知所属的登记服务、选择或实例已变化。",
        RegisteredNotificationProblem.ChangedAccess => "登记服务的权限、授权或主机访问已变化。",
        RegisteredNotificationProblem.Locked => "请先解锁当前 Windows 会话，再查看登记服务通知。",
        RegisteredNotificationProblem.Busy => "请先完成当前复核或操作。",
        RegisteredNotificationProblem.Gone => "通知对应的记录已不在服务的当前列表中。",
        RegisteredNotificationProblem.Expired => "通知对应的审批已过期。",
        RegisteredNotificationProblem.Decided => "通知对应的审批已有决定。",
        RegisteredNotificationProblem.GatePaused => "登记服务已暂停执行，请先在服务内核对执行开关。",
        _ => "当前无法核对登记服务通知，请检查事件流和服务连接。"
    };

    internal static string Explain(Exception error) => error is RegisteredNotificationException selected ? selected.Message :
        new RegisteredNotificationException(DaemonClient.MonitorFailure(error) switch
        {
            MonitorIssue.Changed => RegisteredNotificationProblem.ChangedService,
            MonitorIssue.Refused or MonitorIssue.Unsupported => RegisteredNotificationProblem.ChangedAccess,
            _ => RegisteredNotificationProblem.Unavailable
        }).Message;
}

internal sealed record RegisteredNotificationSource(string Alias, string Registry, Guid Broker, Guid Instance)
{
    internal static RegisteredNotificationSource From(RegisteredConnectionBinding target) =>
        new(target.Alias, target.Registry.Revision, target.Local.InstanceId!.Value, target.Peer.InstanceId!.Value);
}

internal enum RegisteredNotificationKind { Approval, Activity }

internal sealed record RegisteredNotificationKey(RegisteredNotificationSource Source, RegisteredNotificationKind Kind, Guid Id);

internal sealed record RegisteredNotification(Guid Activation, Guid Selection, RegisteredNotificationKey Key,
    DateTimeOffset Timestamp, string? Host)
{
    internal ExpectedExecRoute? HostRoute { get; init; }
    internal string Title => Key.Kind == RegisteredNotificationKind.Approval ? "登记服务有新的审批请求" : "登记服务活动需要关注";
    internal const string SystemBody = "打开 Agent2SSH 查看通知。";

    public override string ToString() => $"{Timestamp.ToLocalTime():HH:mm:ss} · {Key.Source.Alias} · {Title}";

    internal static RegisteredNotification? From(RegisteredNotificationSource source, Guid selection, RegisteredActivityEvent value)
    {
        if (!value.NeedsNotification || value.Id is not { } eventId || eventId == Guid.Empty || value.Timestamp is not { } timestamp)
            return null;
        if (value.Type == "approval_requested")
            return value.ApprovalId is { } approval && approval != Guid.Empty && !string.IsNullOrWhiteSpace(value.Host)
                ? new(Guid.NewGuid(), selection, new(source, RegisteredNotificationKind.Approval, approval), timestamp, value.Host) : null;
        return new(Guid.NewGuid(), selection, new(source, RegisteredNotificationKind.Activity, eventId), timestamp, value.Host);
    }

    internal void RequireCurrent(RegisteredNotificationSource? current, Guid? selection)
    {
        if (Key.Source != current || Selection != selection)
            throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedService);
    }

    internal Approval FindApproval(Approval[] rows)
    {
        if (rows.Where(row => row.Id == Key.Id).Take(2).ToArray() is not [var row] || row.Host != Host)
            throw new RegisteredNotificationException(RegisteredNotificationProblem.Gone);
        return row;
    }

    internal Approval RequirePending(Approval[] rows, DateTimeOffset now)
    {
        var request = FindApproval(rows);
        if (request.Status is "approved" or "rejected" or "revoked")
            throw new RegisteredNotificationException(RegisteredNotificationProblem.Decided);
        if (request.Status == "timed_out" || request.Status == "pending" && !ApprovalRewritePlan.IsPending(request, now))
            throw new RegisteredNotificationException(RegisteredNotificationProblem.Expired);
        if (request.Status != "pending")
            throw new RegisteredNotificationException(RegisteredNotificationProblem.Unavailable);
        return request;
    }
}

internal sealed class RegisteredNotificationHistory
{
    internal const int Capacity = 300;
    private const int RememberedDeliveries = 4096;
    private readonly LinkedList<RegisteredNotification> rows = new();
    private readonly Dictionary<Guid, RegisteredNotification> routes = new();
    private readonly HashSet<RegisteredNotificationKey> seen = [];
    private readonly Queue<RegisteredNotificationKey> order = new();

    internal RegisteredNotification[] Rows => rows.ToArray();
    internal RegisteredNotification? Resolve(Guid activation) => routes.GetValueOrDefault(activation);

    internal bool Add(RegisteredNotification value)
    {
        if (!seen.Add(value.Key)) return false;
        order.Enqueue(value.Key);
        if (order.Count > RememberedDeliveries) seen.Remove(order.Dequeue());
        rows.AddFirst(value);
        routes.Add(value.Activation, value);
        if (rows.Count > Capacity)
        {
            routes.Remove(rows.Last!.Value.Activation);
            rows.RemoveLast();
        }
        return true;
    }
}
