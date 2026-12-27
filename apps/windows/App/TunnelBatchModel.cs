using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record TunnelBatchDraft(Guid Id, string Direction, string BindPort, string TargetHost,
    string TargetPort, string? Via);

internal sealed record TunnelBatchRow(Guid Id, ForwardRequest Request, string? Via, SharedHostRoute Route)
{
    internal string Summary
    {
        get
        {
            bool remote = Request.Direction == "remote";
            string port = Request.BindPort == 0 ? "自动分配" : Request.BindPort.ToString(CultureInfo.InvariantCulture);
            string target = Request.TargetHost.Contains(':') && !Request.TargetHost.StartsWith('[')
                ? $"[{Request.TargetHost}]" : Request.TargetHost;
            string path = string.Join(" → ", Route.Profiles.Reverse().Select(profile => $"{profile.Name} ({profile.Address})"));
            return $"{(remote ? "远端 -R" : "本机 -L")} · 绑定 {port} → {target}:{Request.TargetPort}\nSSH 路径 · {path}";
        }
    }

    internal bool Matches(ForwardRule rule) => rule.Host == Request.Host && rule.Direction == Request.Direction &&
        rule.BindPort == Request.BindPort && rule.TargetHost == Request.TargetHost && rule.TargetPort == Request.TargetPort &&
        rule.Via == Via;

    internal bool RouteMatches(TunnelBatchSnapshot snapshot) =>
        Route.Matches(TunnelBatchModel.WithJump(Request.Host, Via, snapshot.Hosts), snapshot.Proxies);
}

internal enum TunnelBatchOutcome { Sending, Created, Failed, Unknown, Unsent }
internal sealed record TunnelBatchReceipt(TunnelBatchOutcome Outcome, string Text, Guid? RuleId = null);
internal enum TunnelBatchStage { Editing, Reviewing, Running, Finished }

internal sealed class TunnelBatchModel
{
    private TunnelBatchRow[] plan = [];
    private Guid plannedInstance;
    private readonly Dictionary<Guid, TunnelBatchReceipt> receipts = new();

    internal TunnelBatchStage Stage { get; private set; }
    internal IReadOnlyList<TunnelBatchRow> Plan => Array.AsReadOnly(plan);
    internal IReadOnlyDictionary<Guid, TunnelBatchReceipt> Receipts => receipts;
    internal bool CancelRequested { get; private set; }
    internal string? Error { get; private set; }
    internal bool CanRetry => receipts.Values.Any(receipt => receipt.Outcome == TunnelBatchOutcome.Failed);
    internal int Completed => plan.Count(row => receipts.TryGetValue(row.Id, out var receipt) &&
        receipt.Outcome != TunnelBatchOutcome.Sending);

    internal bool Preview(string? host, IReadOnlyList<TunnelBatchDraft> drafts, TunnelBatchSnapshot snapshot)
    {
        if (Stage is not (TunnelBatchStage.Editing or TunnelBatchStage.Finished)) return false;
        var rows = Stage == TunnelBatchStage.Finished
            ? drafts.Where(draft => receipts.TryGetValue(draft.Id, out var receipt) &&
                receipt.Outcome == TunnelBatchOutcome.Failed).ToArray()
            : drafts.ToArray();
        Error = null;
        plan = [];
        if (rows.Length == 0 || host == null || snapshot.Hosts.All(profile => profile.Name != host))
        {
            Error = "请选择可用主机并至少保留一条规则。";
            return false;
        }
        var draftOrder = drafts.Select((draft, index) => (draft.Id, Number: index + 1))
            .ToDictionary(item => item.Id, item => item.Number);
        var candidates = new List<TunnelBatchRow>();
        var ports = new HashSet<(string Direction, int Port)>();
        foreach (var draft in rows)
        {
            try
            {
                var row = Build(host, draft, snapshot);
                int bind = row.Request.BindPort;
                if (bind != 0 && !ports.Add((row.Request.Direction, bind)))
                    throw new ArgumentException($"同一方向的批量规则重复使用绑定端口 {bind}。");
                if (Conflict(row, snapshot))
                    throw new ArgumentException($"绑定端口 {bind} 已被现有隧道使用。");
                candidates.Add(row);
            }
            catch (ArgumentException error)
            {
                Error = $"规则 {draftOrder[draft.Id]} · {error.Message}";
                return false;
            }
        }
        plan = candidates.ToArray();
        plannedInstance = snapshot.Instance;
        Stage = TunnelBatchStage.Reviewing;
        return true;
    }

    internal void Back()
    {
        if (Stage != TunnelBatchStage.Reviewing) return;
        plan = [];
        Error = null;
        Stage = receipts.Count == 0 ? TunnelBatchStage.Editing : TunnelBatchStage.Finished;
    }

    internal void Cancel()
    {
        if (Stage == TunnelBatchStage.Running) CancelRequested = true;
    }

    internal async Task Run(Func<Guid, Task<TunnelBatchSnapshot>> read,
        Func<Guid, TunnelBatchRow, Task<ForwardRule>> add, Action changed, Func<bool> isCurrent)
    {
        if (Stage != TunnelBatchStage.Reviewing || plan.Length == 0) return;
        Stage = TunnelBatchStage.Running;
        CancelRequested = false;
        Error = null;
        foreach (var row in plan) receipts.Remove(row.Id);
        changed();

        try
        {
            foreach (var row in plan)
            {
                if (CancelRequested) break;
                if (!isCurrent()) throw new DaemonInstanceChangedException();
                var before = await read(plannedInstance);
                if (CancelRequested) break;
                if (!isCurrent() || before.Instance != plannedInstance) throw new DaemonInstanceChangedException();
                if (!row.RouteMatches(before))
                {
                    Error = "主机、跳板或代理配置已变化。请重新打开编辑器并预览。";
                    break;
                }
                if (Conflict(row, before))
                {
                    receipts[row.Id] = new(TunnelBatchOutcome.Failed,
                        $"绑定端口 {row.Request.BindPort} 已被现有隧道使用。");
                    changed();
                    continue;
                }

                receipts[row.Id] = new(TunnelBatchOutcome.Sending, "已提交请求，正在等待 daemon 回执或审批。");
                changed();
                try
                {
                    var created = await add(plannedInstance, row);
                    if (created.Id == Guid.Empty || before.Rules.Any(rule => rule.Id == created.Id) || !row.Matches(created))
                        throw new InvalidDataException("daemon 回执与提交的规则不一致。");
                    receipts[row.Id] = new(TunnelBatchOutcome.Created, $"规则 ID · {created.Id:D}", created.Id);
                }
                catch (DaemonApiException error) when (error.Code == "remote_instance_changed")
                {
                    receipts[row.Id] = new(TunnelBatchOutcome.Failed, "目标 daemon 已拒绝此请求，实例已变化。");
                    Error = "daemon 实例已变化。请重新打开编辑器，后续规则未发送。";
                    break;
                }
                catch (DaemonApiException error) when (IsRefusal(error))
                {
                    receipts[row.Id] = new(TunnelBatchOutcome.Failed, error.Message);
                }
                catch (Exception error)
                {
                    receipts[row.Id] = new(TunnelBatchOutcome.Unknown, "正在只读核对规则列表…");
                    changed();
                    string evidence = await ReadEvidence(before, row, read, isCurrent);
                    string detail = error is ManagementResultUnknownException ? "未收到可确认的创建回执。" : error.Message;
                    receipts[row.Id] = new(TunnelBatchOutcome.Unknown, $"{detail}\n{evidence}");
                    break;
                }
                changed();
            }
        }
        catch (DaemonInstanceChangedException)
        {
            Error = "daemon 实例已变化，请重新打开编辑器并预览。";
        }
        catch (Exception error)
        {
            Error = $"发送前核对失败 · {error.Message}";
        }
        finally
        {
            foreach (var row in plan)
                if (!receipts.TryGetValue(row.Id, out var receipt) || receipt.Outcome == TunnelBatchOutcome.Sending)
                    receipts[row.Id] = new(TunnelBatchOutcome.Unsent, "此规则的创建请求未发出。");
            Stage = TunnelBatchStage.Finished;
            changed();
        }
    }

    private static async Task<string> ReadEvidence(TunnelBatchSnapshot before, TunnelBatchRow row,
        Func<Guid, Task<TunnelBatchSnapshot>> read, Func<bool> isCurrent)
    {
        try
        {
            if (isCurrent())
            {
                var after = await read(before.Instance);
                if (isCurrent() && after.Instance == before.Instance)
                {
                    var previousIds = before.Rules.Select(rule => rule.Id).ToHashSet();
                    var matches = after.Rules.Where(rule => !previousIds.Contains(rule.Id) && row.Matches(rule))
                        .Select(rule => rule.Id.ToString("D")).ToArray();
                    return matches.Length == 0 ? "当前列表没有新增的匹配规则。结果仍待确认。"
                        : $"列表中出现可能匹配的规则 · {string.Join("、", matches)}。无法确认归属。";
                }
            }
        }
        catch (Exception) { }
        return "无法从原 daemon 实例核对规则，结果仍待确认。";
    }

    private static bool IsRefusal(DaemonApiException error) => error.StatusCode is
        HttpStatusCode.BadRequest or HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or
        HttpStatusCode.NotFound or HttpStatusCode.UnprocessableEntity or HttpStatusCode.TooManyRequests;

    private static TunnelBatchRow Build(string host, TunnelBatchDraft draft, TunnelBatchSnapshot snapshot)
    {
        if (draft.Direction is not ("local" or "remote")) throw new ArgumentException("请选择转发方向。");
        int bind = Port(draft.BindPort, "绑定端口", allowAuto: true);
        int targetPort = Port(draft.TargetPort, "目标端口", allowAuto: false);
        string target = draft.TargetHost.Trim();
        if (target.Length == 0 || target.Any(char.IsWhiteSpace) || target.Any(char.IsControl))
            throw new ArgumentException("请输入有效的目标主机。");
        // .NET accepts shortened numeric IPv4. The daemon only accepts full IPv4 literals.
        if (target.StartsWith('[') && target.EndsWith(']')) target = target[1..^1];
        if (draft.Direction == "remote" && !IsLoopback(target))
            throw new ArgumentException("远端转发的目标主机必须是回环地址。");
        if (draft.Via == host) throw new ArgumentException("跳板与所选主机相同。");
        var route = SharedHostRoute.Create(host, WithJump(host, draft.Via, snapshot.Hosts), snapshot.Proxies);
        if (route == null) throw new ArgumentException("主机路径不可用。请检查跳板和代理配置。");
        return new(draft.Id, new(Guid.NewGuid(), host, draft.Direction, bind, target, targetPort), draft.Via, route);
    }

    private static int Port(string text, string label, bool allowAuto)
    {
        text = text.Trim();
        if (allowAuto && text.Length == 0) return 0;
        if (ushort.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out ushort port) &&
            (allowAuto || port > 0))
            return port;
        throw new ArgumentException($"{label}须为 {(allowAuto ? 0 : 1)} 到 65535 的整数。");
    }

    private static bool IsLoopback(string target)
    {
        if (target.Equals("localhost", StringComparison.OrdinalIgnoreCase)) return true;
        if (!IPAddress.TryParse(target, out var address) || !IPAddress.IsLoopback(address)) return false;
        return target.Contains(':') ? !target.Contains('%') : target.Equals(address.ToString(), StringComparison.Ordinal);
    }

    internal static HostEntry[] WithJump(string host, string? via, HostEntry[] profiles) => via == null
        ? profiles
        : profiles.Select(profile => profile.Name == host ? profile with { JumpHost = via } : profile).ToArray();

    private static bool Conflict(TunnelBatchRow row, TunnelBatchSnapshot snapshot)
    {
        int port = row.Request.BindPort;
        if (port == 0) return false;
        var live = snapshot.Statuses.Where(status => status.Listening && status.EffectivePort == port)
            .Select(status => status.Id).ToHashSet();
        foreach (var rule in snapshot.Rules)
        {
            if (rule.Direction != row.Request.Direction || (rule.BindPort != port && !live.Contains(rule.Id))) continue;
            if (!rule.Remote || rule.Host == row.Request.Host) return true;
            var other = SharedHostRoute.Create(rule.Host, WithJump(rule.Host, rule.Via, snapshot.Hosts), snapshot.Proxies);
            if (other != null && SameRemoteListener(row.Route, other)) return true;
        }
        return false;
    }

    private static bool SameRemoteListener(SharedHostRoute left, SharedHostRoute right) =>
        StringComparer.OrdinalIgnoreCase.Equals(left.Host.Host, right.Host.Host) &&
        (left.Host.Port ?? 22) == (right.Host.Port ?? 22) &&
        left.Host.ProxyId == right.Host.ProxyId &&
        left.Profiles.Skip(1).Select(profile => profile.Name)
            .SequenceEqual(right.Profiles.Skip(1).Select(profile => profile.Name), StringComparer.Ordinal);
}
