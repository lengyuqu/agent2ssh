using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class ExecutionWindow
{
    private ContainerDiscoveryTarget? captureTarget;
    private bool choosingCapture;
    private string captureNotice = "";

    private void OpenLocalEnvironmentEditorClick(object sender, RoutedEventArgs e) =>
        MainWindow.Active?.OpenLocalEnvironmentEditor();

    internal void RefreshEnvironments(DaemonClient source)
    {
        if (!closed && source == client) _ = LoadLocalEnvironments();
    }

    internal static string? PrefillContainer(DaemonClient source, HostEntry[] hosts, ContainerDiscoveryTarget target)
    {
        if (Open is { } existing)
        {
            if (existing.running != null || existing.choosingCapture || existing.previewing)
                return "执行窗口有进行中的操作，请完成后再选择容器。";
            if (existing.client != source) existing.Close();
        }
        if (ContainerModel.CaptureProblem(target) is { } error) return error;
        var window = Show(source, hosts, null);
        window.SetCapture(target);
        return null;
    }

    private void SetCapture(ContainerDiscoveryTarget target)
    {
        if (closed || running != null) return;
        ModeTabs.SelectedIndex = 0;
        LocalMode.IsChecked = true;
        LocalTarget.SelectedItem = null;
        captureTarget = target;
        captureNotice = "";
        ResultStatus.Text = "已选择容器。填写命令后可预览风险或确认运行。";
        InvalidatePreview();
    }

    private void ClearCaptureTargetClick(object sender, RoutedEventArgs e)
    {
        captureTarget = null;
        captureNotice = "";
        InvalidatePreview();
    }

    private void PaintCaptureControls(bool local)
    {
        bool idle = running == null && !choosingCapture;
        bool supported = client.Supports(ContainerModel.CaptureCapability);
        ChooseCaptureTarget.IsEnabled = idle && supported && client.Supports("containers.discover");
        ManageLocalEnvironments.IsEnabled = idle && client.Supports("local-environments.list");
        ClearCaptureTarget.Visibility = local && captureTarget != null ? Visibility.Visible : Visibility.Collapsed;
        ClearCaptureTarget.IsEnabled = idle;
        string text = !supported ? "当前 daemon 无法核对容器身份，容器命令捕获不可用。"
            : local && captureTarget is { } selected ? $"{selected.ContainerName} · {selected.Platform} · {selected.Context} · {selected.ContainerId}"
            : captureNotice;
        SetCaptureLabel(ContainerCaptureNote, text);
    }

    private static void SetCaptureLabel(TextBlock field, string text)
    {
        field.Text = text;
        AutomationProperties.SetName(field, text);
    }

    private async void ChooseCaptureTargetClick(object sender, RoutedEventArgs e)
    {
        if (closed || running != null || choosingCapture || !client.Supports(ContainerModel.CaptureCapability)) return;
        choosingCapture = true;
        UpdateMode();
        try
        {
            var runtime = new ComboBox { Header = "运行时", MinWidth = 270 };
            var targets = new ComboBox { Header = "容器", MinWidth = 270, MaxWidth = 450,
                DisplayMemberPath = nameof(ContainerDiscoveryTarget.Display) };
            var reload = new Button { Content = "刷新容器" };
            var status = new TextBlock { TextWrapping = TextWrapping.Wrap };
            AutomationProperties.SetAutomationId(runtime, "ExecContainerRuntime");
            AutomationProperties.SetAutomationId(targets, "ExecContainerList");
            AutomationProperties.SetAutomationId(reload, "ExecContainerRefresh");
            AutomationProperties.SetAutomationId(status, "ExecContainerPickerStatus");
            var content = new StackPanel { Spacing = 8 };
            foreach (var item in new UIElement[] { runtime, targets, status, reload }) content.Children.Add(item);
            var dialog = new ContentDialog { XamlRoot = Root.XamlRoot, Title = "容器执行目标", Content = content,
                PrimaryButtonText = "选择容器", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close,
                IsPrimaryButtonEnabled = false };
            ContainerDiscoveryTarget[] discovered = [];
            bool loading = false, done = false;
            using var dialogLifetime = new CancellationTokenSource();
            void PaintChoice()
            {
                var item = targets.SelectedItem as ContainerDiscoveryTarget;
                string? issue = item == null ? null : ContainerModel.CaptureProblem(item);
                dialog.IsPrimaryButtonEnabled = !loading && item != null && issue == null;
                SetCaptureLabel(status, item == null ? "请选择运行时和容器。" :
                    $"{item.Context} · {item.ContainerId}" + (issue == null ? "" : $"\n{issue}"));
            }
            async Task ReadChoices()
            {
                if (loading || done) return;
                loading = true;
                runtime.IsEnabled = targets.IsEnabled = reload.IsEnabled = dialog.IsPrimaryButtonEnabled = false;
                SetCaptureLabel(status, "正在读取容器列表…");
                try
                {
                    discovered = (await client.Containers(true, null, dialogLifetime.Token)).Containers;
                    if (done || closed) return;
                    runtime.ItemsSource = new[] { "全部" }.Concat(discovered.Select(item => item.Platform)
                        .Distinct(StringComparer.Ordinal).OrderBy(item => item, StringComparer.Ordinal)).ToArray();
                    runtime.SelectedIndex = 0;
                    targets.ItemsSource = discovered;
                    targets.SelectedIndex = -1;
                    SetCaptureLabel(status, discovered.Length == 0 ? "未发现容器。" : "请选择运行时和容器。");
                }
                catch (Exception ex)
                {
                    if (done || closed) return;
                    discovered = [];
                    runtime.ItemsSource = targets.ItemsSource = null;
                    SetCaptureLabel(status, $"读取容器失败 · {SharedCoreModel.ErrorText(ex)}");
                }
                finally
                {
                    loading = false;
                    if (!done && !closed) { runtime.IsEnabled = targets.IsEnabled = discovered.Length != 0; reload.IsEnabled = true; }
                }
            }
            runtime.SelectionChanged += (_, _) =>
            {
                if (!loading)
                    targets.ItemsSource = discovered.Where(item => runtime.SelectedIndex < 1 || item.Platform == runtime.SelectedItem as string).ToArray();
            };
            targets.SelectionChanged += (_, _) => { if (!loading) PaintChoice(); };
            dialog.Opened += async (_, _) => await ReadChoices();
            reload.Click += async (_, _) => await ReadChoices();
            var result = await dialog.ShowAsync();
            done = true;
            dialogLifetime.Cancel();
            if (result == ContentDialogResult.Primary && targets.SelectedItem is ContainerDiscoveryTarget selected &&
                ContainerModel.CaptureProblem(selected) == null) SetCapture(selected);
        }
        catch (Exception ex) { if (!closed) captureNotice = $"打开容器列表失败 · {SharedCoreModel.ErrorText(ex)}"; }
        finally { choosingCapture = false; if (!closed) UpdateMode(); }
    }

    private async Task<bool> ConfirmCapture(ContainerDiscoveryTarget target, string command)
    {
        var summary = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true,
            Text = $"{target.ContainerName}\n{target.Platform} · {target.Context}\n{target.ContainerId}\n\n{command}" };
        AutomationProperties.SetAutomationId(summary, "ExecContainerConfirmSummary");
        var dialog = new ContentDialog { XamlRoot = Root.XamlRoot, Title = "在此容器中运行？",
            Content = new ScrollViewer { MaxHeight = 360, Content = summary }, PrimaryButtonText = "确认运行",
            CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close };
        return await dialog.ShowAsync() == ContentDialogResult.Primary;
    }

    private async Task<string?> CheckCapture(ContainerDiscoveryTarget target, CancellationToken ct)
    {
        await client.Verify(ct);
        if (!client.Supports(ContainerModel.CaptureCapability)) return "当前 daemon 不支持容器身份核对。";
        var current = await client.Containers(true, target.Platform, ct);
        if (!string.IsNullOrWhiteSpace(current.Reason)) return current.Reason;
        return ContainerModel.CaptureChange(target, current.Containers);
    }

    private void RefuseCapture(string reason)
    {
        captureTarget = null;
        captureNotice = $"{reason} 请刷新并重新选择容器。";
        ResultStatus.Text = $"{captureNotice} 未执行命令。";
        InvalidatePreview();
    }
}
