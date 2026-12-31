using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

internal sealed partial class LocalEnvironmentEditorWindow
{
    private static readonly EnvironmentSource LocalSource = new(null);
    private readonly ComboBox sources = Id(new ComboBox { Header = "环境来源", MinWidth = 190 }, "Source");
    private readonly Button refreshSources = MakeButton("刷新来源", "RefreshSources");
    private readonly TextBlock registryStatus = MakeText("RegistryStatus");
    private readonly CheckBox keepPrelude = Id(new CheckBox { Content = "保留服务上的隐藏前置命令" }, "KeepPrelude");
    private RemoteEnvironmentBinding? remoteBinding;
    private RemoteEnvironmentSnapshot? remoteSnapshot;
    private RemoteEnvironmentSnapshot? unconfirmedPreview;
    private DaemonClient? remoteSource;
    private string? serviceAlias;
    private bool loadingSources, paintingSources;

    private sealed record EnvironmentSource(string? Alias)
    {
        public override string ToString() => Alias == null ? "本机" : $"登记服务 · {Alias}";
    }

    private bool IsRemote => serviceAlias != null;
    private string SourceLabel => IsRemote ? $"登记服务「{serviceAlias}」" : "本机";
    private string[] RetainedNames => variableRows.Where(row => row.Replace?.IsChecked == false)
        .Select(row => row.Name.Text).ToArray();

    private RemoteEnvironmentDefinition? RemoteFields(LocalEnvironmentDefinition? item) =>
        item == null ? null : remoteSnapshot?.Definitions.FirstOrDefault(row => row.Id == item.Id);

    private RemoteEnvironmentEdit BuildRemoteEdit(LocalEnvironmentEdit edit) =>
        RemoteEnvironmentEdit.Preserve(edit, RemoteFields(original), RetainedNames, keepPrelude.IsChecked == true);

    private void ShowSources(string[]? aliases = null)
    {
        paintingSources = true;
        if (aliases != null || sources.Items.Count == 0)
        {
            var options = (aliases ?? []).AsEnumerable();
            if (serviceAlias != null) options = options.Append(serviceAlias);
            sources.ItemsSource = options.Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal)
                .Select(alias => new EnvironmentSource(alias)).Prepend(LocalSource).ToArray();
        }
        sources.SelectedItem = sources.Items.Cast<EnvironmentSource>().First(source => source.Alias == serviceAlias);
        paintingSources = false;
    }

    private async Task ReadSources()
    {
        if (closed || loadingSources) return;
        ShowSources();
        loadingSources = true;
        registryStatus.Text = "正在读取登记服务…";
        Paint();
        try
        {
            var registry = await DaemonClient.ReadMonitorRegistry(lifetime.Token);
            if (closed) return;
            ShowSources(registry.Entries.Select(entry => entry.Alias).ToArray());
            registryStatus.Text = registry.Entries.Length == 0 ? "暂无远端登记，可使用本机环境。" : "";
        }
        catch (Exception)
        {
            if (!closed) registryStatus.Text = "无法读取登记服务。请检查本机配置与包内 CLI 后刷新来源。";
        }
        finally
        {
            loadingSources = false;
            if (!closed) Paint();
        }
    }

    private async Task ChangeSource()
    {
        if (closed || paintingSources || sources.SelectedItem is not EnvironmentSource next || next.Alias == serviceAlias)
            return;
        if (busy || prompt != null || loadingSources) { ShowSources(); return; }
        if (HasDraft || HasUnconfirmedWrite)
        {
            // Keep the committed source visible until the draft is explicitly discarded.
            ShowSources();
            if (!await Confirm("切换环境来源？", $"将放弃{SourceLabel}的当前草稿或待核对结果。",
                    "放弃并切换", "继续编辑")) return;
        }
        if (closed) return;

        serviceAlias = next.Alias;
        ShowSources();
        Title = IsRemote ? "登记服务执行环境 · Agent2SSH" : "本机执行环境 · Agent2SSH";
        profile = null;
        snapshot = null;
        remoteSnapshot = null;
        remoteBinding = null;
        remoteSource = null;
        unconfirmed = null;
        unconfirmedPreview = null;
        original = null;
        editing = dirty = conflict = false;
        rows.Children.Clear();
        // Remove values from the inactive form as soon as the source changes.
        id.Text = description.Text = cwd.Text = distro.Text = prelude.Text = "";
        variableRows.Clear();
        variables.Children.Clear();
        path.Text = SourceLabel;
        await Read();
    }

    private DaemonClient CurrentSource() => owner.LocalEnvironmentSource ??
        throw new LocalEnvironmentEditException("remote_local_required", "请先连接本机 daemon。");

    private void VerifySource(DaemonClient source, string alias)
    {
        if (closed || serviceAlias != alias || !ReferenceEquals(source, owner.LocalEnvironmentSource))
            throw new DaemonInstanceChangedException();
    }

    private async Task<RemoteEnvironmentBinding> VerifyRemoteBinding(DaemonClient source, string alias,
        CancellationToken ct, RemoteEnvironmentBinding? expected = null)
    {
        VerifySource(source, alias);
        if (expected != null && !ReferenceEquals(source, remoteSource)) throw new DaemonInstanceChangedException();
        var current = await source.BindEnvironmentService(alias, ct);
        VerifySource(source, alias);
        if (expected != null && !expected.SameTarget(current)) throw new DaemonInstanceChangedException();
        return current;
    }

    private CancellationTokenSource RemoteDeadline()
    {
        var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        deadline.CancelAfter(TimeSpan.FromSeconds(90));
        return deadline;
    }

    private async Task ReadRemote(bool discard)
    {
        if (closed || busy || prompt != null || serviceAlias is not { } alias) return;
        busy = true;
        status.Text = $"正在读取{SourceLabel}的环境…";
        Paint();
        try
        {
            using var deadline = RemoteDeadline();
            var source = CurrentSource();
            bool preserve = !discard && (HasDraft || HasUnconfirmedWrite);
            var binding = await VerifyRemoteBinding(source, alias, deadline.Token, preserve ? remoteBinding : null);
            var current = await source.ReadRemoteEnvironments(binding, deadline.Token);
            VerifySource(source, alias);
            if (preserve && unconfirmed is { } pending && unconfirmedPreview is { } preview)
            {
                // A redacted read-back cannot prove the write ran or distinguish
                // changes to an existing hidden value from a concurrent change.
                status.Text = current.MatchesPreview(pending.ExpectedRevision!, preview)
                    ? "写入结果待确认。已只读核对，当前可见字段与预览一致。请在服务端核对并重新读取。"
                    : "写入结果待确认。已只读核对，当前配置无法确认该变更。请在服务端核对并重新读取。";
            }
            else if (preserve)
            {
                conflict = current.Revision != snapshot?.Revision;
                status.Text = conflict ? "服务配置已在外部修改。草稿仍保留，请核对后放弃草稿并重新读取。"
                    : "已核对服务配置版本，草稿仍保留。";
            }
            else
            {
                AdoptRemote(source, binding, current, original?.Id);
                status.Text = $"已读取{SourceLabel}环境 · {current.Definitions.Length} 项" +
                    (binding.Trusted ? "" : " · 只读。请登记 HTTPS 或回环地址，或在服务设备上编辑。");
            }
        }
        catch (Exception error)
        {
            if (closed) return;
            conflict = true;
            status.Text = HasUnconfirmedWrite ? $"写入结果待确认 · {RemoteFailure(error)}"
                : $"读取{SourceLabel}失败 · {RemoteFailure(error)}";
        }
        finally { busy = false; if (!closed) Paint(); }
    }

    private void AdoptRemote(DaemonClient source, RemoteEnvironmentBinding binding,
        RemoteEnvironmentSnapshot current, string? selectedId)
    {
        remoteSource = source;
        remoteBinding = binding;
        remoteSnapshot = current;
        unconfirmedPreview = null;
        AdoptSnapshot(current.VisibleSnapshot, $"{SourceLabel} · {binding.File}", selectedId);
    }

    private async Task ApplyRemote(bool deleting)
    {
        if (closed || busy || prompt != null || conflict || HasUnconfirmedWrite ||
            serviceAlias is not { } alias || remoteBinding is not { Trusted: true } binding || snapshot == null) return;
        var (definition, error) = ReadForm();
        if (deleting ? original == null : definition == null || error != null || !HasDraft) return;
        var request = deleting ? new LocalEnvironmentEdit("delete", snapshot.Revision, Id: original!.Id)
            : new LocalEnvironmentEdit("save", snapshot.Revision, original?.Id, definition);
        var edit = BuildRemoteEdit(request);
        string target = deleting ? original!.Id : definition!.Id;
        string action = deleting ? "删除" : original == null ? "新增" : "更新";
        bool sent = false;
        RemoteEnvironmentSnapshot? preview = null;
        busy = true;
        status.Text = $"正在{SourceLabel}校验预览…";
        Paint();
        try
        {
            var source = CurrentSource();
            using (var deadline = RemoteDeadline())
            {
                await VerifyRemoteBinding(source, alias, deadline.Token, binding);
                preview = await source.PreviewRemoteEnvironment(binding, edit, deadline.Token);
                VerifySource(source, alias);
            }

            string summary = RemoteSummary(binding, edit, preview, RemoteFields(original), action, target);
            if (!await Confirm($"{action}登记服务的执行环境？", summary, deleting ? "确认删除" : "确认保存"))
            {
                if (!closed) status.Text = "已取消，服务配置未更改。";
                return;
            }

            status.Text = $"正在核对{SourceLabel}并提交…";
            using var writeDeadline = RemoteDeadline();
            await VerifyRemoteBinding(source, alias, writeDeadline.Token, binding);
            var latest = await source.ReadRemoteEnvironments(binding, writeDeadline.Token);
            VerifySource(source, alias);
            if (latest.Revision != request.ExpectedRevision)
                throw new LocalEnvironmentEditException("conflict", "服务配置已在外部修改。变更未保存，草稿仍保留。");

            writing = true;
            var result = await source.WriteRemoteEnvironment(binding, edit, writeDeadline.Token, () => sent = true);
            if (closed) return;
            VerifySource(source, alias);
            AdoptRemote(source, binding, result, request.Definition?.Id);
            status.Text = deleting ? $"已删除环境「{target}」 · {SourceLabel}" : $"已保存环境「{target}」 · {SourceLabel}";
        }
        catch (Exception failure)
        {
            if (closed) return;
            if (sent && failure is not DaemonApiException)
            {
                unconfirmed = request;
                unconfirmedPreview = preview;
                status.Text = "写入结果待确认。请刷新，只读核对登记服务的当前配置。";
            }
            else
            {
                conflict = IsBindingOrRevisionFailure(failure);
                status.Text = $"变更未保存 · {RemoteFailure(failure)}";
            }
        }
        finally { writing = false; busy = false; if (!closed) Paint(); }
    }

    private static string RemoteSummary(RemoteEnvironmentBinding binding, RemoteEnvironmentEdit edit,
        RemoteEnvironmentSnapshot preview, RemoteEnvironmentDefinition? original, string action, string target)
    {
        string summary = $"{action}环境「{target}」\n登记服务 · {binding.Alias}\n{binding.File}";
        if (edit.Request.Definition is not { } definition) return summary;
        var visible = preview.Definitions.First(row => row.Id == definition.Id);
        if (edit.Request.OriginalId is { } originalId && originalId != target) summary += $"\n原环境 ID：{originalId}";
        if (visible.Description is { Length: > 0 } description) summary += $"\n描述：{description}";
        summary += $"\n基底 Shell：{visible.Base ?? "default"}" +
            (visible.Distro == null ? "" : $" · {visible.Distro}") +
            $"\n工作目录：{visible.Cwd ?? "默认"}" +
            $"\n前置命令：{(edit.RetainPrelude ? "保留隐藏命令" : visible.HasPrelude ? "设置新命令" : "未设置")}";
        foreach (var (label, names) in new (string, IEnumerable<string>)[]
        {
            ("保留隐藏变量", edit.RetainEnv), ("设置变量值", definition.Env.Keys),
            ("移除变量", (original?.EnvNames ?? []).Except(visible.EnvNames, StringComparer.Ordinal))
        })
        {
            string list = string.Join("、", names);
            if (list.Length > 0) summary += $"\n{label}：{list}";
        }
        return summary;
    }

    private static bool IsBindingOrRevisionFailure(Exception error) =>
        error is DaemonInstanceChangedException or MonitorReadException { Issue: MonitorIssue.Changed } ||
        error is LocalEnvironmentEditException { Code: "conflict" or "remote_registry_changed" } ||
        error is DaemonApiException { StatusCode: HttpStatusCode.Conflict };

    private static string RemoteFailure(Exception error) => error switch
    {
        LocalEnvironmentEditException known => known.Message,
        DaemonApiException { Code: "conflict" } =>
            "服务配置已在外部修改。草稿仍保留，请核对后重新读取。",
        DaemonApiException { Code: "remote_service_transport_required" } =>
            "请登记 HTTPS 或回环地址，或在服务设备上编辑。",
        _ when IsBindingOrRevisionFailure(error) =>
            "登记或 daemon 实例已变化。草稿仍保留，请核对来源后重新读取。",
        DaemonApiException { StatusCode: HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden } or
            MonitorReadException { Issue: MonitorIssue.Refused } =>
            "请为登记服务配置无限制的管理员令牌。",
        DaemonApiException { StatusCode: HttpStatusCode.NotFound or HttpStatusCode.MethodNotAllowed or HttpStatusCode.PreconditionFailed } or
            MonitorReadException { Issue: MonitorIssue.Unsupported } =>
            "请升级本机及服务端的 daemon 后重新读取。",
        DaemonApiException { StatusCode: HttpStatusCode.BadRequest } =>
            "服务拒绝了这份配置。请检查环境字段、服务设备上的工作目录及前置命令。",
        InvalidDataException =>
            "服务返回的环境数据无法读取，请检查服务版本。",
        _ => "无法读取服务回执。请检查 daemon 状态与连接，然后刷新。"
    };
}
