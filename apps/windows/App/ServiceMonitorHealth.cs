using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    internal bool HealthCollectionInFlight { get; set; }
    internal HashSet<string> UnknownHealthCollections { get; } = new(StringComparer.Ordinal);
}

internal sealed partial class ServiceMonitorWindow
{
    private readonly StackPanel healthPanel = new() { Spacing = 8 };
    private readonly ComboBox healthService = Id(new ComboBox { Header = "采集服务" }, "HealthCollectionService");
    private readonly Button snapshotRefresh = Button("刷新已保存快照", "HealthSnapshotRefresh");
    private readonly Button healthRebind = Button("重新读取所选服务", "HealthCollectionReloadBinding");
    private readonly TextBlock snapshotResults = Text("HealthSnapshotResults");
    private readonly TextBlock healthStatus = Text("HealthCollectionStatus");
    private readonly TextBlock healthSelection = Text("HealthCollectionSelection");
    private readonly TextBlock collectionResults = Text("HealthCollectionResults");
    private readonly TextBlock healthConfirmation = Text("HealthCollectionConfirmation");
    private readonly TextBox healthSearch = Id(new TextBox { PlaceholderText = "搜索主机或地址", Width = 208 }, "HealthCollectionSearch");
    private readonly TextBox healthTimeout = Id(new TextBox { Text = "10", Width = 80, MaxLength = 3 }, "HealthCollectionTimeout");
    private readonly Button healthSelectAll = Button("全选搜索结果", "HealthCollectionSelectAll");
    private readonly Button healthClear = Button("清空选择", "HealthCollectionClear");
    private readonly Button healthPreview = Button("预览采集", "HealthCollectionPreview");
    private readonly Button healthConfirm = Button("确认 SSH 采集", "HealthCollectionConfirm");
    private readonly Button healthCancel = Button("取消", "HealthCollectionCancel");
    private readonly StackPanel healthHosts = Id(new StackPanel(), "HealthCollectionHosts");
    private readonly StackPanel doctorPanel = new() { Spacing = 8 };
    private readonly Button doctorRun = Button("运行本机 doctor", "HealthDoctorRun");
    private readonly Button doctorCopy = Button("复制脱敏摘要", "HealthDoctorCopy");
    private readonly TextBlock doctorStatus = Text("HealthDoctorStatus");
    private readonly TextBlock doctorResults = Text("HealthDoctorResults");
    private readonly HashSet<string> selectedHealthHosts = new(StringComparer.Ordinal);
    private readonly MonitorRefreshScope healthScope = new();
    private HealthServiceBinding? healthBinding;
    private HealthCollectionOptions? healthOptions;
    private HealthCollectionPlan? healthPlan;
    private HealthSnapshot? lastHealthSnapshot, collectedHealthSnapshot;
    private MonitorIssue? snapshotIssue, optionsIssue;
    private CancellationTokenSource? readingHealth;
    private DateTimeOffset healthRefreshAfter;
    private DaemonClient? lastHealthSource;
    private string? healthAlias;
    private string collectionNotice = "";
    private HealthDoctorCheck[]? doctorChecks;
    private bool doctorBusy, paintingHealthServices;

    private bool ShowingSnapshot => section.SelectedIndex == 2;
    private bool ShowingDiagnostics => section.SelectedIndex == 3;
    private string HealthServiceTitle => healthAlias ?? "本机 daemon";
    private string HealthServiceKey => healthAlias ?? "";
    private bool CollectionUnknown => owner.UnknownHealthCollections.Contains(HealthServiceKey);

    private static ComboBox MonitorSections()
    {
        var combo = Id(new ComboBox(), "ServiceMonitorSection");
        AutomationProperties.SetName(combo, "监控分区");
        foreach (var (label, id) in new[] { ("运行指标", "ServiceMonitorCurrent"), ("指标趋势", "ServiceMonitorTrend"),
            ("健康快照", "ServiceMonitorSnapshot"), ("诊断", "ServiceMonitorDiagnostics") })
            combo.Items.Add(Id(new ComboBoxItem { Content = label }, id));
        combo.SelectedIndex = 0;
        return combo;
    }

    private void SetupHealthPanels()
    {
        AutomationProperties.SetName(healthService, "采集服务");
        AutomationProperties.SetName(healthSearch, "搜索主机或地址");
        AutomationProperties.SetName(healthTimeout, "超时（秒）");
        healthPanel.Children.Add(Horizontal(healthService, snapshotRefresh));
        healthPanel.Children.Add(healthRebind);
        healthPanel.Children.Add(new ScrollViewer { Content = snapshotResults, MaxHeight = 132 });
        healthPanel.Children.Add(new TextBlock { Text = "采集将连接所选 SSH 主机并读取运行时间、负载、磁盘与内存。",
            TextWrapping = TextWrapping.Wrap });
        healthPanel.Children.Add(Horizontal(healthSearch, healthSelectAll, healthClear));
        healthPanel.Children.Add(healthSelection);
        healthPanel.Children.Add(new ScrollViewer { Content = healthHosts, MaxHeight = 178 });
        healthPanel.Children.Add(Horizontal(new TextBlock { Text = "超时（秒，1–120）", VerticalAlignment = VerticalAlignment.Center },
            healthTimeout, healthPreview));
        healthPanel.Children.Add(new ScrollViewer { Content = healthConfirmation, MaxHeight = 116 });
        healthPanel.Children.Add(Horizontal(healthConfirm, healthCancel));
        healthPanel.Children.Add(healthStatus);
        healthPanel.Children.Add(collectionResults);

        doctorPanel.Children.Add(Horizontal(doctorRun, doctorCopy));
        doctorPanel.Children.Add(doctorStatus);
        doctorPanel.Children.Add(doctorResults);
        SetText(doctorStatus, "使用随包 CLI 检查本机配置、daemon 和运行环境。");
        doctorCopy.IsEnabled = false;
        doctorRun.Click += (_, _) => _ = RunHealthDoctor();
        doctorCopy.Click += (_, _) => _ = CopyHealthDoctor();

        healthService.SelectionChanged += (_, _) =>
        {
            if (paintingHealthServices || healthService.SelectedItem is not ComboBoxItem item) return;
            healthAlias = item.Tag as string;
            ResetHealthView(true);
            _ = ReadHealthPanel();
        };
        snapshotRefresh.Click += (_, _) => _ = ReadHealthPanel();
        healthRebind.Click += (_, _) =>
        {
            ResetHealthView(true);
            _ = ReadHealthPanel();
        };
        healthSearch.TextChanged += (_, _) => PaintHealthTargets();
        healthTimeout.TextChanged += (_, _) => HealthInputsChanged();
        healthSelectAll.Click += (_, _) =>
        {
            selectedHealthHosts.UnionWith(VisibleHealthTargets().Select(target => target.Host));
            HealthInputsChanged();
            PaintHealthTargets();
        };
        healthClear.Click += (_, _) =>
        {
            selectedHealthHosts.Clear();
            HealthInputsChanged();
            PaintHealthTargets();
        };
        healthPreview.Click += (_, _) =>
        {
            healthPlan = healthOptions?.Plan(selectedHealthHosts, healthTimeout.Text);
            collectionNotice = "";
            PaintHealthStatus();
        };
        healthCancel.Click += (_, _) =>
        {
            healthPlan = null;
            collectionNotice = "已取消确认";
            PaintHealthStatus();
        };
        healthConfirm.Click += (_, _) => _ = ConfirmHealthCollection();
        PaintHealthServices(false);
    }

    private void PaintHealthServices(bool changed)
    {
        var aliases = registry?.Entries.Select(entry => entry.Alias).ToArray() ?? [];
        var removed = healthAlias != null && !aliases.Contains(healthAlias, StringComparer.Ordinal);
        if (removed || changed && healthAlias != null) ResetHealthView(true);
        paintingHealthServices = true;
        healthService.Items.Clear();
        healthService.Items.Add(Id(new ComboBoxItem { Content = "本机 daemon" }, "HealthCollectionServiceLocal"));
        foreach (var alias in aliases)
            healthService.Items.Add(new ComboBoxItem { Content = alias, Tag = alias });
        if (removed) healthService.Items.Add(new ComboBoxItem { Content = $"{healthAlias}（已移除）", Tag = healthAlias });
        healthService.SelectedIndex = removed ? healthService.Items.Count - 1 : healthAlias == null ? 0 : Array.IndexOf(aliases, healthAlias) + 1;
        paintingHealthServices = false;
    }

    private void StopHealthRead()
    {
        var active = readingHealth;
        readingHealth = null;
        active?.Cancel();
    }

    private void ResetHealthView(bool clearService)
    {
        healthScope.Advance();
        StopHealthRead();
        healthPlan = null;
        collectionNotice = "";
        if (clearService)
        {
            healthBinding = null;
            healthOptions = null;
            lastHealthSnapshot = collectedHealthSnapshot = null;
            snapshotIssue = optionsIssue = null;
            selectedHealthHosts.Clear();
            healthSearch.Text = "";
            PaintHealthTargets();
        }
    }

    private void TickHealthPanel()
    {
        PaintHealthStatus();
        if (lastHealthSource != owner.ServiceMonitorSource || automatic.IsChecked == true && DateTimeOffset.UtcNow >= healthRefreshAfter)
            _ = ReadHealthPanel();
    }

    private async Task ReadHealthPanel()
    {
        if (!ShowingSnapshot || !IsVisible || readingHealth != null || loadingRegistry != null) return;
        var source = owner.ServiceMonitorSource;
        if (source != lastHealthSource) ResetHealthView(true);
        lastHealthSource = source;
        if (source == null)
        {
            snapshotIssue = optionsIssue = MonitorIssue.Offline;
            healthRefreshAfter = DateTimeOffset.UtcNow + Interval;
            PaintHealthStatus();
            return;
        }
        var generation = healthScope.Current;
        var alias = healthAlias;
        var revision = alias == null ? null : registry?.Revision;
        using var attempt = new CancellationTokenSource();
        readingHealth = attempt;
        PaintHealthStatus();
        bool Current() => !attempt.IsCancellationRequested && ShowingSnapshot && IsVisible &&
            source == owner.ServiceMonitorSource && healthScope.IsCurrent(generation);
        try
        {
            var binding = await source.BindHealthService(alias, revision, healthBinding, attempt.Token);
            if (!Current()) return;
            healthBinding = binding;
            var saved = DaemonClient.CaptureMonitor(() => source.ReadHealthSnapshot(binding, attempt.Token), attempt.Token);
            var targets = DaemonClient.CaptureMonitor(() => source.ReadHealthCollectionOptions(binding, attempt.Token), attempt.Token);
            await Task.WhenAll(saved, targets);
            if (!Current()) return;
            var snapshot = await saved;
            snapshotIssue = snapshot.Issue;
            if (snapshot.Value != null) lastHealthSnapshot = snapshot.Value;
            var next = await targets;
            ApplyHealthOptions(next.Value, next.Issue);
        }
        catch (Exception error) when (!attempt.IsCancellationRequested)
        {
            if (Current())
            {
                snapshotIssue = DaemonClient.MonitorFailure(error);
                ApplyHealthOptions(null, snapshotIssue);
            }
        }
        catch (Exception) when (attempt.IsCancellationRequested) { }
        finally
        {
            if (readingHealth == attempt)
            {
                readingHealth = null;
                healthRefreshAfter = DateTimeOffset.UtcNow + Interval;
                if (Current()) PaintHealthStatus();
            }
        }
    }

    private void ApplyHealthOptions(HealthCollectionOptions? next, MonitorIssue? issue)
    {
        var prior = healthOptions;
        healthOptions = next;
        optionsIssue = issue;
        if (healthPlan != null && (next == null || !healthPlan.Matches(next)))
        {
            healthPlan = null;
            collectionNotice = "服务或 SSH 路由已变化，请重新选择并预览";
        }
        if (prior == null && next == null || prior != null && next != null &&
            prior.Targets.Length == next.Targets.Length && prior.Targets.Zip(next.Targets).All(pair => pair.First.Matches(pair.Second))) return;
        if (next != null)
            selectedHealthHosts.IntersectWith(next.Targets.Where(target => prior == null || prior.Targets.Any(target.Matches))
                .Select(target => target.Host));
        else selectedHealthHosts.Clear();
        PaintHealthTargets();
    }

    private IEnumerable<HealthTarget> VisibleHealthTargets() => (healthOptions?.Targets ?? []).Where(target =>
        healthSearch.Text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).All(term =>
            target.Display.Contains(term, StringComparison.OrdinalIgnoreCase)));

    private void PaintHealthTargets()
    {
        healthHosts.Children.Clear();
        var visibleTargets = VisibleHealthTargets().ToArray();
        foreach (var target in visibleTargets)
        {
            var id = Array.IndexOf(healthOptions!.Targets, target);
            var checkbox = Id(new CheckBox { Content = target.Display, IsChecked = selectedHealthHosts.Contains(target.Host) },
                $"HealthCollectionHost{id}");
            checkbox.Checked += (_, _) => { selectedHealthHosts.Add(target.Host); HealthInputsChanged(); };
            checkbox.Unchecked += (_, _) => { selectedHealthHosts.Remove(target.Host); HealthInputsChanged(); };
            healthHosts.Children.Add(checkbox);
        }
        PaintHealthStatus();
    }

    private void HealthInputsChanged()
    {
        healthPlan = null;
        collectionNotice = "";
        PaintHealthStatus();
    }

    private void PaintHealthStatus()
    {
        var now = DateTimeOffset.UtcNow;
        var saved = lastHealthSnapshot;
        var current = collectedHealthSnapshot;
        SetText(snapshotResults, snapshotIssue is { } issue
            ? $"已保存快照不可用 · {issue.Message()}" + (saved?.IsValid == true ? $"\n{FormatHealthSnapshot(saved, now, "上次读取的快照", true)}" : "")
            : saved?.IsValid == true ? FormatHealthSnapshot(saved, now, "已保存快照")
            : readingHealth != null ? "正在读取已保存快照…" : "暂无已保存的健康快照");
        SetText(collectionResults, current == null ? "" : FormatHealthSnapshot(current, now, "本次采集"));
        var count = selectedHealthHosts.Count;
        var hidden = count - VisibleHealthTargets().Count(target => selectedHealthHosts.Contains(target.Host));
        SetText(healthSelection, count == 0 ? "未选择主机" : $"已选择 {count} 台" + (hidden == 0 ? "" : $" · 搜索隐藏 {hidden} 台"));
        SetText(healthStatus, CollectionUnknown ? "无法确认采集结果，请只读刷新已保存快照" :
            collectionNotice.Length > 0 ? collectionNotice : optionsIssue switch
            {
                MonitorIssue.Unsupported => "当前服务版本不支持绑定 SSH 目标的健康采集",
                MonitorIssue.Refused => "健康采集需要完整的登记和服务权限",
                { } issueValue => issueValue.Message(),
                _ => healthOptions?.Targets.Length == 0 ? "所选服务暂无可采集的 SSH 主机" : ""
            });
        var plan = healthPlan;
        bool reviewing = plan != null;
        healthConfirm.Visibility = healthCancel.Visibility = healthConfirmation.Visibility = reviewing ? Visibility.Visible : Visibility.Collapsed;
        if (plan != null)
            SetText(healthConfirmation, $"确认通过 {HealthServiceTitle} 采集 {plan.Targets.Length} 台 SSH 主机 · 每台超时 {plan.TimeoutSecs} 秒\n" +
                string.Join('\n', plan.Targets.Select(target => target.Display)));
        bool ready = !owner.HealthCollectionInFlight && !CollectionUnknown && readingHealth == null;
        healthPreview.IsEnabled = ready && !reviewing && healthOptions?.Plan(selectedHealthHosts, healthTimeout.Text) != null;
        healthConfirm.IsEnabled = ready && reviewing;
        healthSelectAll.IsEnabled = VisibleHealthTargets().Any();
        healthClear.IsEnabled = count > 0;
        healthRebind.Visibility = snapshotIssue == MonitorIssue.Changed || optionsIssue == MonitorIssue.Changed
            ? Visibility.Visible : Visibility.Collapsed;
        snapshotRefresh.IsEnabled = readingHealth == null && loadingRegistry == null;
    }

    private async Task ConfirmHealthCollection()
    {
        var source = owner.ServiceMonitorSource;
        if (!ShowingSnapshot || !IsVisible || source == null || source != lastHealthSource ||
            healthPlan is not { } plan || owner.HealthCollectionInFlight || CollectionUnknown) return;

        var key = HealthServiceKey;
        var generation = healthScope.Advance();
        StopHealthRead();
        owner.HealthCollectionInFlight = true;
        collectionNotice = "正在核对服务权限和 SSH 路由…";
        PaintHealthStatus();
        bool Current() => ShowingSnapshot && IsVisible && owner.ServiceMonitorSource == source && healthScope.IsCurrent(generation);
        try
        {
            using var preflight = new CancellationTokenSource(TimeSpan.FromSeconds(25));
            await source.ValidateHealthCollectionPlan(plan, preflight.Token);
            if (!Current() || healthPlan != plan) return;
            healthPlan = null;
            collectedHealthSnapshot = null;
            collectionNotice = $"正在采集 {plan.Targets.Length} 台 SSH 主机…";
            PaintHealthStatus();
            var snapshot = await source.CollectHealth(plan);
            if (!Current()) return;
            collectedHealthSnapshot = snapshot;
            var failures = snapshot.Hosts!.Count(host => !host.Reachable);
            collectionNotice = failures == 0 ? "采集完成" : failures == snapshot.Hosts!.Length ? "采集完成，全部主机失败" : "采集完成，部分主机失败";
        }
        catch (HealthCollectionUnknownException)
        {
            owner.UnknownHealthCollections.Add(key);
        }
        catch (Exception error)
        {
            if (!Current()) return;
            var issue = DaemonClient.MonitorFailure(error);
            ApplyHealthOptions(null, issue);
            collectionNotice = $"采集未派发 · {(issue == MonitorIssue.Changed ? "服务、登记或 SSH 路由已变化" : issue.Message())}";
        }
        finally
        {
            owner.HealthCollectionInFlight = false;
            if (Current())
            {
                healthPlan = null;
                if (collectionNotice == "正在核对服务权限和 SSH 路由…") collectionNotice = "已取消确认";
                healthRefreshAfter = DateTimeOffset.UtcNow + Interval;
                PaintHealthStatus();
            }
        }
    }

    private static string FormatHealthSnapshot(HealthSnapshot snapshot, DateTimeOffset now, string label, bool stale = false)
    {
        var hosts = snapshot.Hosts!;
        var reachable = hosts.Count(host => host.Reachable);
        var timedOut = hosts.Count(host => host.TimedOut);
        var status = $"{label} · 采集于 {Timestamp(snapshot.CollectedAt!.Value)} · 耗时 {snapshot.TotalMs} ms" +
            (stale || snapshot.IsStale(now) ? " · 过期快照" : "");
        return $"{status}\n可达 {reachable} · 不可达 {hosts.Length - reachable - timedOut} · 超时 {timedOut}" +
            string.Concat(hosts.Select(host => $"\n{host.Host} · {host.Status} · {Timestamp(host.CollectedAt)}" +
                (host.Reachable ? $"\nSSH {host.LatencyMs} ms · 运行 {host.Uptime ?? "—"} · 负载 {host.LoadAvg ?? "—"}\n" +
                    $"磁盘 {host.DiskUsage ?? "—"} · 内存 {host.MemoryUsage ?? "—"}" : $"\n{host.Error ?? "未报告原因"}")));
    }

    private async Task RunHealthDoctor()
    {
        if (!ShowingDiagnostics || !IsVisible || doctorBusy) return;
        doctorBusy = true;
        doctorRun.IsEnabled = doctorCopy.IsEnabled = false;
        doctorChecks = null;
        SetText(doctorResults, "");
        SetText(doctorStatus, "正在运行本机 doctor…");
        try
        {
            doctorChecks = await DaemonClient.RunLocalDoctor(CancellationToken.None);
            if (closed) return;
            var failed = doctorChecks.Count(row => row.Status == "fail");
            var warnings = doctorChecks.Count(row => row.Status == "warn");
            SetText(doctorStatus, $"完成 {doctorChecks.Length} 项检查 · 失败 {failed} · 警告 {warnings}");
            SetText(doctorResults, string.Join('\n', doctorChecks.Select(row => $"{row.DisplayStatus} · {row.Name}\n{row.Detail}")));
        }
        catch (Exception error)
        {
            if (!closed) SetText(doctorStatus, error switch
            {
                OperationCanceledException => "本机 doctor 超过 20 秒",
                JsonException => "无法识别随包 CLI 的 doctor 结果",
                IOException when !string.IsNullOrWhiteSpace(error.Message) => $"本机 doctor 失败 · {error.Message}",
                _ => "无法运行本机 doctor"
            });
        }
        finally
        {
            doctorBusy = false;
            if (!closed)
            {
                doctorRun.IsEnabled = true;
                doctorCopy.IsEnabled = doctorChecks != null;
            }
        }
    }

    private async Task CopyHealthDoctor()
    {
        if (!ShowingDiagnostics || !IsVisible || doctorChecks is not { } rows) return;
        var copied = await MainWindow.CopyMonitorSummary(HealthDoctorSummary.Redacted(rows),
            () => ShowingDiagnostics && IsVisible && doctorChecks == rows);
        if (ShowingDiagnostics && IsVisible && doctorChecks == rows)
            SetText(doctorStatus, copied != null ? "已复制脱敏诊断摘要" : "剪贴板暂不可用");
    }
}
