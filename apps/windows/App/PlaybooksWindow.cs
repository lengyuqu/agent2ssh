using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

/// <summary>
/// PW14 / F37, F38. One singleton window for managing playbooks: a list on the left, the editor
/// on the right, and a run bar at the bottom.
///
/// Writing is gated on `playbooks.write`; listing and running are older routes, so a daemon
/// without the write capability still gets a usable read-only window instead of a dead one.
/// </summary>
public sealed partial class PlaybooksWindow : Window
{
    private static PlaybooksWindow? open;

    private readonly DaemonClient client;
    private readonly string[] hosts;
    private Playbook[] playbooks = [];
    private Playbook? editing;
    private bool busy, closed, painting;

    internal static void Show(DaemonClient client, string[] hosts)
    {
        // One window: reopening brings the existing one forward rather than stacking duplicates.
        if (open is { } existing)
        {
            existing.Activate();
            return;
        }
        open = new PlaybooksWindow(client, hosts);
        open.Activate();
    }

    internal static PlaybooksWindow? Open => open;

    /// <summary>Closes the window if it is open; used when the main window goes away.</summary>
    internal static void CloseIfOpen() => open?.Close();

    private PlaybooksWindow(DaemonClient client, string[] hosts)
    {
        InitializeComponent();
        this.client = client;
        this.hosts = hosts;
        Title = "Playbooks";
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleRegion);
        AppWindow.TitleBar.ButtonForegroundColor = Colors.White;
        AppWindow.TitleBar.ButtonBackgroundColor = Colors.Transparent;
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 820;
            presenter.PreferredMinimumHeight = 520;
        }
        AppWindow.ResizeClient(new SizeInt32(980, 660));

        PlaybookHost.ItemsSource = hosts;
        if (hosts.Length > 0) PlaybookHost.SelectedIndex = 0;
        bool writable = client.Supports("playbooks.write");
        PlaybookNew.IsEnabled = writable;
        PlaybookSave.IsEnabled = false;
        SetListStatus(writable
            ? "正在读取 Playbook…"
            : "当前 daemon 不支持写入 Playbook，只能查看与运行");
        Closed += (_, _) => { closed = true; open = null; };
        _ = Load();
    }

    private async Task Load()
    {
        try
        {
            playbooks = await client.Playbooks(CancellationToken.None);
            if (closed) return;
            Paint();
        }
        catch (Exception error)
        {
            if (!closed) SetListStatus($"读取失败 · {error.Message}");
        }
    }

    private void Paint()
    {
        // Assigning ItemsSource raises SelectionChanged, which calls back into Paint. Without
        // this guard the two recurse until the stack overflows and the process dies.
        if (painting) return;
        painting = true;
        try
        {
            PaintCore();
        }
        finally
        {
            painting = false;
        }
    }

    private void PaintCore()
    {
        string term = PlaybookSearch.Text.Trim();
        var shown = playbooks
            .Where(item => term.Length == 0 ||
                item.Name.Contains(term, StringComparison.OrdinalIgnoreCase) ||
                item.Tags.Any(tag => tag.Contains(term, StringComparison.OrdinalIgnoreCase)))
            .OrderBy(item => item.Name, StringComparer.Ordinal)
            .ToArray();

        if (PlaybookList.ItemsSource is not Playbook[] current || !current.SequenceEqual(shown))
            PlaybookList.ItemsSource = shown;

        string? selectedName = editing?.Name;
        if (selectedName != null)
        {
            var target = shown.FirstOrDefault(item => item.Name == selectedName);
            if (target != null && !ReferenceEquals(PlaybookList.SelectedItem, target))
                PlaybookList.SelectedItem = target;
        }

        bool writable = client.Supports("playbooks.write");
        PlaybookDelete.IsEnabled = writable && editing != null && !busy;
        PlaybookSave.IsEnabled = writable && !busy;
        PlaybookDryRun.IsEnabled = editing != null && !busy;
        PlaybookRun.IsEnabled = editing != null && !busy && PlaybookHost.SelectedItem is string;
        if (playbooks.Length == 0) SetListStatus(writable ? "还没有 Playbook" : "没有可用的 Playbook");
        else SetListStatus($"{shown.Length} / {playbooks.Length} 个");
    }

    // Both status lines are read-only TextBoxes rather than TextBlocks: a TextBlock exposes
    // neither its text as the automation name nor a TextPattern, so a screen reader would read an
    // empty element. A read-only TextBox answers ValuePattern, which both a reader and a test use.
    private void SetListStatus(string text) => PlaybookListStatus.Text = text;

    private void SetResult(string text) => PlaybookResult.Text = text;

    private void PlaybookSearchChanged(object sender, TextChangedEventArgs e) => Paint();

    private void PlaybookSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (painting) return;
        if (PlaybookList.SelectedItem is not Playbook chosen) return;
        editing = chosen;
        PlaybookName.Text = chosen.Name;
        PlaybookDescription.Text = chosen.Description;
        PlaybookTags.Text = string.Join(", ", chosen.Tags);
        PlaybookSteps.Text = chosen.AdvancedSteps is { Length: > 0 } advanced
            ? string.Join(Environment.NewLine, advanced.Select(step => step.Command))
            : string.Join(Environment.NewLine, chosen.Steps);
        Paint();
    }

    private void NewPlaybook(object sender, RoutedEventArgs e)
    {
        editing = null;
        PlaybookList.SelectedItem = null;
        PlaybookName.Text = "";
        PlaybookDescription.Text = "";
        PlaybookTags.Text = "";
        PlaybookSteps.Text = "";
        SetResult("");
        Paint();
        PlaybookName.Focus(FocusState.Programmatic);
    }

    private async void SavePlaybook(object sender, RoutedEventArgs e)
    {
        if (busy || !client.Supports("playbooks.write")) return;
        string name = PlaybookName.Text.Trim();
        if (name.Length == 0) { SetResult("请填写名称"); return; }
        var steps = PlaybookSteps.Text
            .Replace("\r\n", "\n")
            .Split('\n', StringSplitOptions.RemoveEmptyEntries)
            .Where(line => line.Trim().Length > 0)
            .ToArray();
        if (steps.Length == 0) { SetResult("至少需要一条步骤"); return; }
        busy = true;
        Paint();
        try
        {
            var saved = await client.SavePlaybook(new Playbook(name, PlaybookDescription.Text.Trim(), steps,
                PlaybookTags.Text.Split(',', StringSplitOptions.RemoveEmptyEntries)
                    .Select(tag => tag.Trim()).Where(tag => tag.Length > 0).ToArray(),
                null, null), CancellationToken.None);
            if (closed) return;
            editing = saved;
            SetResult($"已保存「{saved.Name}」· {saved.StepCount} 步");
            await Load();
        }
        catch (Exception error)
        {
            if (!closed) SetResult($"保存失败 · {error.Message}");
        }
        finally
        {
            busy = false;
            if (!closed) Paint();
        }
    }

    private async void DeletePlaybook(object sender, RoutedEventArgs e)
    {
        if (busy || editing is not { } target || !client.Supports("playbooks.write")) return;
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = $"删除「{target.Name}」？",
            Content = "Playbook 文件会被删除，无法恢复。",
            PrimaryButtonText = "删除",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        busy = true;
        Paint();
        try
        {
            bool deleted = await client.DeletePlaybook(target.Name, CancellationToken.None);
            if (closed) return;
            SetResult(deleted ? $"已删除「{target.Name}」" : "daemon 未找到该 Playbook");
            editing = null;
            PlaybookName.Text = "";
            PlaybookDescription.Text = "";
            PlaybookTags.Text = "";
            PlaybookSteps.Text = "";
            await Load();
        }
        catch (Exception error)
        {
            if (!closed) SetResult($"删除失败 · {error.Message}");
        }
        finally
        {
            busy = false;
            if (!closed) Paint();
        }
    }

    private async void DryRunPlaybook(object sender, RoutedEventArgs e)
    {
        if (busy || editing is not { } target) return;
        busy = true;
        Paint();
        try
        {
            var plan = await client.DryRunPlaybook(target.Name, CancellationToken.None);
            if (closed) return;
            SetResult($"预览「{plan.Playbook}」（未执行任何命令）" + Environment.NewLine +
                string.Join(Environment.NewLine, plan.Steps.Select(step =>
                    $"· {step.CommandResolved}" +
                    (step.ParamsUsed.Length == 0 ? "" : $" · 参数 {string.Join(", ", step.ParamsUsed)}"))));
        }
        catch (Exception error)
        {
            if (!closed) SetResult($"预览失败 · {error.Message}");
        }
        finally
        {
            busy = false;
            if (!closed) Paint();
        }
    }

    private async void RunPlaybook(object sender, RoutedEventArgs e)
    {
        if (busy || editing is not { } target || PlaybookHost.SelectedItem is not string host) return;
        busy = true;
        Paint();
        try
        {
            var result = await client.RunPlaybook(target.Name, host, PlaybookForce.IsChecked == true,
                CancellationToken.None);
            if (closed) return;
            SetResult($"「{result.Playbook}」在 {result.Host} · " +
                $"{(result.Success ? "全部成功" : "存在失败")} · 成功 {result.Succeeded} / 失败 {result.Failed} · " +
                $"{result.TotalDurationMs} ms" + Environment.NewLine +
                string.Join(Environment.NewLine, result.StepsCompleted.Select(step => $"· {step.Command} · {step.Detail}")));
        }
        catch (Exception error)
        {
            if (!closed) SetResult($"运行失败 · {error.Message}");
        }
        finally
        {
            busy = false;
            if (!closed) Paint();
        }
    }
}
