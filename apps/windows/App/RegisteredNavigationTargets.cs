using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

// Populate only from a read bound to the caller's original service. Until the
// last check succeeds the destination keeps its previous selection and data.
internal sealed partial class RegisteredConnectionsWindow
{
    internal string? ShowDirectory(DaemonClient source, RegisteredConnectionSnapshot fresh, string tool, string name,
        Func<bool>? returnToOrigin = null)
    {
        if (closed || loading || Busy || HasUnknown || owner.RegisteredSettingsSource != source)
            return "登记服务连接正在处理其他请求，请稍后重试。";
        var target = CanLocate(name) ? fresh.Find(name) : null;
        if (target == null && name.Length > 0) return "此服务没有可见的同名主机，请刷新列表。";
        if (target == null)
        {
            SetAlias(fresh.Binding.Alias);
            directory?.ClearSelection();
            DismissReveal();
        }
        ApplySnapshot(source, fresh, target, returnToOrigin);
        Paint();
        Activate();
        if (target != null && hosts.SelectedItem is { } row) hosts.ScrollIntoView(row);
        var button = tool switch { "ssh_connect" => connect, "ssh_disconnect" => disconnect, _ => null };
        if (button != null)
        {
            if (button.IsEnabled && target != null) button.Focus(FocusState.Programmatic);
            var action = tool == "ssh_connect" ? "保持连接" : "断开保持连接";
            SetText(result, target == null ? $"请选择主机，核对后再点击「{action}」。"
                : $"已定位「{name}」。" + (button.IsEnabled ? $"请核对后点击「{action}」。" : $"当前无法{action}。"));
        }
        else SetText(result, target == null ? "" : $"已定位主机「{name}」。");
        return null;
    }
}

internal sealed partial class RegisteredKeysWindow
{
    internal async Task<string?> ShowInventory(DaemonClient source, RegisteredConnectionBinding target, string name,
        Func<bool> current, CancellationToken ct)
    {
        if (closed || listing || viewRead != null || locateRead != null) return "登记服务密钥正在读取或定位。";
        listing = true;
        PaintActions();
        try
        {
            var expected = new RegisteredKeyBinding(target.Alias, target.Registry.Revision, target.Local, target.Peer);
            var received = await source.ReadRegisteredKeyInventory(target.Alias, expected, ct);
            if (closed || !current()) return "登记或选择已变化，请重新定位。";
            var item = received.Keys.FirstOrDefault(key => key.Name == name);
            if (name.Length != 0 && item == null) return "当前服务没有此密钥。";
            ClearView("");
            SetServices(target.Registry.Entries.Select(entry => entry.Alias).Order(StringComparer.Ordinal).ToArray(), target.Alias);
            inventorySource = source;
            inventory = received;
            SetText(sourceLabel, $"登记服务「{target.Alias}」 · 只读");
            SetText(status, received.Keys.Length == 0 ? "没有受管密钥。" : $"受管密钥 · {received.Keys.Length} 把");
            SetText(result, "");
            keys.ItemsSource = received.Keys;
            keys.SelectedItem = item;
            PaintKey();
            Activate();
            if (item != null) keys.ScrollIntoView(item);
            return null;
        }
        finally
        {
            listing = false;
            if (!closed) PaintActions();
        }
    }
}

internal sealed partial class RegisteredSettingsWindow
{
    internal async Task<string?> ShowSection(DaemonClient source, RegisteredConnectionBinding target,
        bool recordings, string id, Func<bool> current, CancellationToken ct)
    {
        if (snapshotLabel.Text.Length != 0)
            return "配置快照有未提交的标签，请先处理原草稿。";
        if (closed || Busy || HasUnknown || listing || replaying || loading)
            return "登记服务设置正在处理请求或仍有待核对的结果。";
        listing = true;
        Paint();
        var generation = view;
        try
        {
            var bound = await source.BindRegisteredSettings(target.Alias, ct);
            if (!target.Matches(bound.Alias, bound.Registry, bound.Local.InstanceId, bound.Remote.InstanceId) ||
                generation != view || !current() || closed)
                return "登记或选择已变化，请重新定位。";
            bound.RequireScope(recordings);
            var contents = await source.ReadRegisteredSettings(bound, recordings, ct);
            if (generation != view || closed || Busy || HasUnknown || !current()) return "选择已变化，请重新定位。";
            var snapshot = contents.Snapshots.FirstOrDefault(item => item.Id == id);
            var recording = contents.Recordings.FirstOrDefault(item => item.Id.ToString("D") == id);
            if (id.Length != 0 && (recordings ? recording == null : snapshot == null))
                return "所选记录在登记服务中已不可用。";
            ResetView();
            changingServices = true;
            try
            {
                services.ItemsSource = target.Registry.Entries.Select(entry => entry.Alias).Order(StringComparer.Ordinal).ToArray();
                services.SelectedItem = alias = target.Alias;
            }
            finally { changingServices = false; }
            recordingSection = recordings;
            result.Text = registryStatus.Text = snapshotLabel.Text = "";
            binding = bound;
            bindingClient = source;
            data = contents;
            snapshotList.ItemsSource = contents.Snapshots;
            recordingList.ItemsSource = contents.Recordings;
            snapshotList.SelectedItem = snapshot;
            recordingList.SelectedItem = recording;
            SetStatus(recordings ? $"已连接 · {contents.Recordings.Length} 条录制" : $"已连接 · {contents.Snapshots.Length} 个配置快照");
            Activate();
            if (recording != null) recordingList.ScrollIntoView(recording);
            if (snapshot != null) snapshotList.ScrollIntoView(snapshot);
            return null;
        }
        finally
        {
            listing = false;
            if (!closed) Paint();
        }
    }
}

internal sealed partial class RegisteredActivityWindow
{
    private bool openingLinked;

    internal async Task<string?> ShowService(DaemonClient source, RegisteredConnectionBinding target,
        Func<bool> current, CancellationToken ct)
    {
        if (closed || loadingRegistry || locating) return "活动窗口正在读取或定位。";
        var revision = navigationRevision;
        RegisteredActivitySnapshot initial;
        openingLinked = true;
        try { initial = await source.OpenRegisteredActivity(target.Alias, target.Registry, ct); }
        finally { openingLinked = false; }
        if (closed || locating || loadingRegistry || revision != navigationRevision ||
            !current() || !target.SameTarget(initial.Binding.Target))
            return "登记服务或活动选择已变化。";
        StopSelection();
        registry = target.Registry;
        registrySource = source;
        SetServices(registry.Entries.Select(entry => entry.Alias).ToArray(), target.Alias);
        PaintSnapshot(null);
        PaintEventList();
        result.Text = eventStatus.Text = "";
        var next = new Selection(source);
        selection = next;
        _ = WatchSelection(next, target.Alias, registry, initial);
        Activate();
        return null;
    }
}
