using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Agent2SSHNative;

internal sealed record DatasetTarget(string ServiceId, Guid ServiceInstanceId, string Url, string Username,
    string RemotePath, bool Enabled)
{
    internal void Check(Guid instance)
    {
        if (instance == Guid.Empty || ServiceInstanceId != instance || ServiceId != "local" ||
            !Uri.TryCreate(Url, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https") ||
            uri.UserInfo.Length != 0 || uri.Query.Length != 0 || uri.Fragment.Length != 0 ||
            Username == null || string.IsNullOrWhiteSpace(RemotePath))
            throw new InvalidDataException("WebDAV V2 目标无效或服务实例已变化。");
    }

    internal string Fingerprint => DatasetModel.Fingerprint(new { ServiceId, Url, Username, RemotePath, Enabled });
    internal string Display => $"{Url}\n账号：{Username}\n路径：{RemotePath}";
}

internal sealed record DatasetConfig([property: JsonRequired] DatasetTarget ExpectedTarget,
    [property: JsonRequired] bool PasswordConfigured, [property: JsonRequired] bool SyncPasswordConfigured)
{
    internal bool Ready => ExpectedTarget.Enabled && SyncPasswordConfigured;

    // Keep both service and target fixed until the original receipt resolves.
    internal bool CanRejoin(DatasetRoute route, DatasetJournalEntry pending, DatasetSettings draft) =>
        route.Local && Ready && !pending.Undo && route.ServiceInstance == ExpectedTarget.ServiceInstanceId &&
        pending.Service == route.ServiceBinding && pending.Target == ExpectedTarget.Fingerprint &&
        !string.IsNullOrEmpty(draft.SyncPassword) && draft == new DatasetSettings(
            ExpectedTarget.Enabled, ExpectedTarget.Url, ExpectedTarget.Username, ExpectedTarget.RemotePath,
            null, draft.SyncPassword, false, false);
}

internal sealed record DatasetSettings(bool Enabled, string Url, string Username, string RemotePath,
    string? Password, string? SyncPassword, bool ClearPassword, bool ClearSyncPassword);
internal sealed record DatasetPlanRequest(string Operation, DatasetTarget ExpectedTarget, string[] Scope,
    Guid? DatasetId = null, Guid? DownloadId = null);
internal sealed record DatasetObject(string Kind, Guid Id);
internal sealed record DatasetChoice(string Type, DatasetObject? Target = null);
internal sealed record DatasetConflict(Guid ConflictId, DatasetObject Object, string Label, string Reason,
    DatasetChoice[] Decisions, DatasetObject[] Dependencies);
internal sealed record DatasetChanges(int Received, int Published, int Merged, int Unchanged, int Conflicts,
    int NeedsCredentials, int NeedsConfirmation, int Deletions)
{
    internal bool HasChanges => Received > 0 || Published > 0 || Merged > 0 || Deletions > 0;
    internal string Display => $"接收 {Received} · 发布 {Published} · 合并 {Merged} · 相同 {Unchanged}\n" +
        $"冲突 {Conflicts} · 待补录 {NeedsCredentials} · 待确认 {NeedsConfirmation} · 拟删除 {Deletions}";
}

internal sealed record DatasetPlan(Guid PlanId, string Operation, DatasetTarget ExpectedTarget, Guid DatasetId,
    string[] Scope, DateTimeOffset ExpiresAt, DatasetChanges Changes, DatasetConflict[] Conflicts)
{
    internal void Check(DatasetPlanRequest request)
    {
        if (PlanId == Guid.Empty || DatasetId == Guid.Empty || Operation != request.Operation ||
            ExpectedTarget != request.ExpectedTarget || (request.DatasetId is { } required && required != DatasetId) ||
            Scope == null || !Scope.Order(StringComparer.Ordinal).SequenceEqual(request.Scope.Order(StringComparer.Ordinal)) ||
            Changes == null || Conflicts == null || Conflicts.Select(item => item.ConflictId).Distinct().Count() != Conflicts.Length ||
            Conflicts.Any(item => item.ConflictId == Guid.Empty || item.Object is not { Id: var id } || id == Guid.Empty ||
                !DatasetModel.Kinds.Contains(item.Object.Kind) || item.Decisions == null || item.Dependencies == null))
            throw new InvalidDataException("WebDAV V2 计划与预览请求不匹配。");
    }

    internal DatasetApply Confirm(Guid operationId, DatasetDecision[] decisions, DateTimeOffset now)
    {
        if (ExpiresAt <= now) throw new InvalidOperationException("预览已过期。请生成新计划并重新选择冲突处理方式。");
        if (decisions.Select(item => item.ConflictId).Distinct().Count() != decisions.Length || decisions.Any(item =>
            !Conflicts.Any(row => row.ConflictId == item.ConflictId && Scope.Contains(row.Object.Kind) &&
                row.Decisions.Contains(item.Choice) && (item.Choice.Type == "defer" ||
                row.Dependencies.All(dependency => Scope.Contains(dependency.Kind))))))
            throw new InvalidOperationException("冲突选项或依赖超出当前计划范围，请重新预览。");
        return new(PlanId, operationId, Scope, decisions);
    }
}

internal sealed record DatasetDecision(Guid ConflictId, DatasetChoice Choice);
internal sealed record DatasetApply(Guid PlanId, Guid OperationId, string[] ConfirmedScope, DatasetDecision[] Decisions);
internal sealed record DatasetPending(int Conflicts, int NeedsCredentials, int NeedsConfirmation)
{
    internal string Display => $"待处理：冲突 {Conflicts} · 待补录 {NeedsCredentials} · 待确认 {NeedsConfirmation}";
}
internal sealed record DatasetRemote([property: JsonRequired] string Status, Guid? CommitId, Guid? BackupId);
internal sealed record DatasetReceipt(Guid OperationId, Guid PlanId, [property: JsonRequired] string Status,
    [property: JsonRequired] string SyncEffect, [property: JsonRequired] DatasetRemote Remote,
    [property: JsonRequired] string Local, [property: JsonRequired] DatasetPending Remaining, string? Error)
{
    internal bool Terminal => Status is "completed" or "partial" or "blocked" or "failed" or "cancelled";
    internal bool Applied => Local == "applied";
    internal void Check(DatasetJournalEntry entry)
    {
        if (OperationId != entry.OperationId || PlanId != entry.PlanId || Remote == null || Remaining == null)
            throw new InvalidDataException("WebDAV V2 操作回执与原请求不匹配。");
    }
    internal string Display => $"操作 {OperationId} · {DatasetModel.ReceiptState(Status)} · {DatasetModel.Effect(SyncEffect)}\n" +
        $"云端：{DatasetModel.RemoteState(Remote.Status)} · 本机：{DatasetModel.LocalState(Local)}\n" +
        (Remote.BackupId is { } backup ? $"备份 ID：{backup}\n" : "") + Remaining.Display +
        (Error == null ? "" : "\n" + DatasetModel.Problem(Error));
}

internal sealed record DatasetStatus([property: JsonRequired] string State, DatasetTarget? ExpectedTarget,
    Guid? DatasetId, Guid? VerifiedCommitId, string? SyncEffect, [property: JsonRequired] DatasetPending Remaining,
    string? Error)
{
    internal string Display => $"{DatasetModel.Health(State)} · {DatasetModel.Effect(SyncEffect)}\n{Remaining.Display}" +
        (Error == null ? "" : "\n" + DatasetModel.Problem(Error));
}
internal sealed record DatasetDownloadRequest(DatasetTarget ExpectedTarget, Guid? BackupId = null,
    string? LegacyDownloadId = null, string? LegacyCliUrl = null);
internal sealed record DatasetDownload(Guid DownloadId, Guid DatasetId, int Objects, int NeedsCredentials);
internal sealed record DatasetBackup(Guid BackupId, DateTimeOffset CreatedAt, Guid? CommitId);
internal sealed record DatasetLocalVersion(Guid DownloadId, DateTimeOffset CreatedAt, string[] Scope, int Objects, int Connections)
{
    internal string Display => $"{CreatedAt.ToLocalTime():G} · {Connections} 个连接 · {Objects} 个对象";
    internal string[] RestoreScope(string[] selected)
    {
        var scope = selected.Intersect(Scope, StringComparer.Ordinal).ToArray();
        if (scope.Length == 0) throw new InvalidOperationException("请勾选备份中包含的同步范围。");
        return scope;
    }
}
internal sealed record DatasetLocalHistory(int Limit, DatasetLocalVersion[] Backups);
internal sealed record DatasetBackups([property: JsonRequired] DatasetBackup[] Backups, int Unavailable = 0);
internal sealed record DatasetUndoRequest(DatasetTarget ExpectedTarget, Guid OperationId);
internal sealed record DatasetUndo(Guid OperationId, bool Undone);

internal static class DatasetModel
{
    internal const string Capability = "webdav.dataset.v2";
    internal static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };
    internal static readonly string[] Kinds = ["connection", "group", "proxy", "managed_key", "credential", "profile",
        "memory", "snippet", "playbook", "preference", "behavior_setting"];
    internal static readonly string[] DefaultScope = Kinds.Where(kind => kind != "behavior_setting").ToArray();
    internal static bool ValidScope(string[]? scope) => scope is { Length: > 0 } &&
        scope.Distinct(StringComparer.Ordinal).Count() == scope.Length && scope.All(Kinds.Contains);
    internal static string Fingerprint<T>(T input) => Convert.ToHexString(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(input)));
    internal static bool DefinitiveFailure(Exception error) => error is HttpRequestException
    {
        StatusCode: HttpStatusCode.BadRequest or HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or
            HttpStatusCode.Conflict or HttpStatusCode.PreconditionFailed or HttpStatusCode.Locked or
            HttpStatusCode.NotFound or HttpStatusCode.RequestEntityTooLarge or HttpStatusCode.UnprocessableEntity
    };
    internal static string Error(Exception error) => error switch
    {
        DaemonApiException { Code: { } code } => Problem(code),
        DaemonInstanceChangedException or MonitorReadException { Issue: MonitorIssue.Changed } => Problem("target_changed"),
        MonitorReadException { Issue: MonitorIssue.Unsupported } => Problem("unsupported"),
        MonitorReadException { Issue: MonitorIssue.Refused } => Problem("access_denied"),
        HttpRequestException { StatusCode: HttpStatusCode.Forbidden or HttpStatusCode.Unauthorized } => Problem("access_denied"),
        HttpRequestException { StatusCode: HttpStatusCode.Locked } => Problem("locked"),
        InvalidDataException => error.Message,
        IOException or UnauthorizedAccessException => "无法读取或写入本机同步记录。请检查目录权限、磁盘空间或文件占用。",
        OperationCanceledException => "等待已取消。若已提交，请按原操作 ID 回查。",
        InvalidOperationException or ArgumentException => error.Message,
        _ => "无法核对 WebDAV V2 服务或结果。请检查当前服务后重试读操作。"
    };
    internal static string Problem(string code) => code switch
    {
        "unsupported" or "unsupported_feature" or "unsupported_schema" => "所选服务或 WebDAV 端点不支持此 V2 操作。请检查版本或服务能力。",
        "access_denied" or "remote_workflow_scoped" or "remote_service_transport_required" => "所选服务拒绝访问。需要完整管理权限；登记服务须使用 HTTPS 或回环连接。",
        "target_changed" or "remote_instance_changed" or "remote_missing" => "同步目标、路径或运行实例已变化，或路径与现有备份冲突。请重新核对配置。",
        "remote_changed" or "plan_expired" or "plan_stale" => "预览已失效。请重新预览并确认差异及冲突。",
        "locked" => "凭据库已锁定。请在所选服务解锁后重新预览。",
        "needs_credentials" => "缺少凭据。请在所选服务补录后重新预览。",
        "authentication_failed" => "无法认证加密包。请核对同步加密口令及备份来源。",
        "invalid_package" or "migration_required" => "备份格式不匹配。请核对来源或使用旧版备份导入。",
        "conditional_write_unsupported" => "WebDAV 端点缺少条件写支持，无法安全更新同步头。",
        "unreachable" => "无法连接所选 WebDAV 端点。",
        "local_backup_failed" => "本机备份失败，同步已停止。请检查磁盘空间和目录权限后重试。",
        "local_recovery_required" or "recovery_required" => "本机提交需要恢复。请检查所选服务和文件占用，再回查原操作。",
        "operation_not_found" => "在当前服务和目标未找到该操作或下载。请核对 ID 和原目标。",
        "operation_id_reused" => "操作 ID 已用于其他请求。",
        "outcome_unknown" => "结果未知。请保留操作 ID 并回查原请求。",
        _ => "WebDAV V2 请求未完成，请重新检查配置和预览。"
    };
    internal static string Kind(string kind) => kind switch
    {
        "connection" => "连接", "group" => "分组", "proxy" => "代理", "managed_key" => "受管密钥",
        "credential" => "凭据", "profile" => "连接档案", "memory" => "共享记忆", "snippet" => "片段",
        "playbook" => "剧本", "preference" => "可移植偏好", "behavior_setting" => "行为设置", _ => "对象"
    };
    internal static string Reason(string reason) => reason switch
    {
        "association_required" => "关联待确认", "identity_changed" => "连接身份已变更", "concurrent_edit" => "两端均有更改",
        "credential_changed" => "凭据存在差异", "delete_versus_edit" => "删除与编辑冲突", "referenced_object" => "存在引用",
        "name_collision" => "名称或路径冲突（含大小写）", "behavior_approval" => "行为变更需确认", _ => "需要决定"
    };
    internal static string Choice(DatasetChoice choice) => choice.Type switch
    {
        "keep_local" => "保留本机", "use_remote" => "使用云端", "keep_both" => "保留两份",
        "associate" when choice.Target is { } target => $"关联 {Kind(target.Kind)} {target.Id}", _ => "暂缓"
    };
    internal static string Effect(string? effect) => effect switch
    {
        "unchanged" => "未变更", "received" => "已接收", "uploaded" => "已上传", "merged" => "已合并", _ => "暂无效果"
    };
    internal static string Health(string state) => state switch
    {
        "in_sync" => "已同步", "local_ahead" => "本机有更新", "remote_ahead" => "云端有更新", "partial" => "部分同步",
        "conflict" => "有冲突", "needs_credentials" => "待补录", "locked" => "凭据库已锁定", "target_changed" => "目标已变化",
        "outcome_unknown" => "结果未知", "unsupported" => "不支持", "recovery_required" => "需要恢复", _ => "尚未配置"
    };
    internal static string ReceiptState(string state) => state switch
    {
        "completed" => "已完成", "partial" => "部分完成", "blocked" => "有待处理项", "failed" => "失败",
        "cancelled" => "已取消", "in_progress" => "处理中", "recovery_required" => "需要恢复", _ => "结果未知"
    };
    internal static string RemoteState(string state) => state switch
    {
        "verified_head" => "已验证同步头", "verified_backup" => "已验证备份", "pending" => "待完成",
        "not_committed" => "未提交", "not_required" => "无需写入", _ => "未知"
    };
    internal static string LocalState(string state) => state switch
    {
        "applied" => "已应用", "pending" => "待应用", "not_required" => "无需应用", "recovery_required" => "需要恢复", _ => "未知"
    };
}
