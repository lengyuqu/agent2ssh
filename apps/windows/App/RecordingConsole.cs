using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW20 / F66. The recording section lives in the management page: an opt-in switch, the list of
/// recordings the daemon holds, and one replay window per selection.
///
/// Recording is off until it is turned on, and the switch says why — terminal output can carry
/// secrets, so the daemon keeps it opt-in and so does this page.
/// </summary>
public sealed partial class MainWindow
{
    private RecordingInfo[] recordings = [];
    private RecordingConfig? recordingConfig;
    private bool recordingBusy, recordingsUnavailable;
    private string? recordingNotice;

    private void ResetRecordings()
    {
        recordings = [];
        recordingConfig = null;
        recordingBusy = false;
        recordingsUnavailable = false;
        recordingNotice = null;
        if (closed) return;
        RecordingList.ItemsSource = null;
        PaintRecordings();
    }

    private void RecordingPaneLoaded(object sender, RoutedEventArgs e) => PaintRecordings();

    private void RecordingSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintRecordings();

    private async Task LoadRecordings(DaemonClient source)
    {
        try
        {
            var config = await source.RecordingConfig(CancellationToken.None);
            var list = await source.Recordings(CancellationToken.None);
            if (closed || client != source) return;
            recordingsUnavailable = false;
            recordingConfig = config;
            recordings = list;
            recordingNotice = null;
        }
        catch (System.Net.Http.HttpRequestException ex)
            when (ex.StatusCode == System.Net.HttpStatusCode.NotFound)
        {
            if (closed || client != source) return;
            recordingsUnavailable = true;
            recordings = [];
            recordingConfig = null;
            recordingNotice = "当前 daemon 没有录制接口";
        }
        catch (Exception ex)
        {
            if (closed || client != source) return;
            recordingNotice = $"读取录制失败 · {ex.Message}";
        }
        finally
        {
            if (!closed && client == source) PaintRecordings();
        }
    }

    private void PaintRecordings()
    {
        if (RecordingList == null) return;
        if (RecordingList.ItemsSource is not RecordingInfo[] current || !current.SequenceEqual(recordings))
        {
            var selected = (RecordingList.SelectedItem as RecordingInfo)?.Id;
            RecordingList.ItemsSource = recordings.OrderByDescending(item => item.CreatedAt).ToArray();
            if (selected is { } id) RecordingList.SelectedItem = recordings.FirstOrDefault(item => item.Id == id);
        }
        bool ready = client != null && !recordingBusy && !recordingsUnavailable;
        RecordingToggle.IsEnabled = ready;
        RecordingToggle.IsOn = recordingConfig?.Enabled == true;
        RecordingReplay.IsEnabled = ready && RecordingList.SelectedItem is RecordingInfo;
        RecordingDelete.IsEnabled = ready && RecordingList.SelectedItem is RecordingInfo;
        RecordingRefresh.IsEnabled = client != null && !recordingBusy;
        RecordingStatus.Text = recordingNotice ?? (recordingsUnavailable ? "当前 daemon 没有录制接口" :
            recordingConfig == null ? "读取录制设置…" :
            recordingConfig.Enabled
                ? $"{recordings.Length} 条录制 · 新终端会话会录制"
                : $"{recordings.Length} 条录制 · 录制已关闭，新会话不会录制");
        AutomationProperties.SetHelpText(RecordingStatus, RecordingStatus.Text);
        RecordingHint.Text = recordingConfig?.Enabled == true
            ? "录制开启后，新打开的终端会话会写入 asciicast v2 文件。已有会话不受影响。"
            : "录制默认关闭：终端输出可能包含口令等敏感内容，只有你明确开启后才会记录。";
        if (RecordingList.SelectedItem is RecordingInfo chosen)
        {
            RecordingDetail.Text = $"{chosen.Detail}\n创建于 {chosen.CreatedAt.ToLocalTime():yyyy-MM-dd HH:mm:ss}\n" +
                $"时长 {RecordingInfo.FormatDuration(chosen.DurationSeconds)} · {chosen.Width}×{chosen.Height}";
        }
        else RecordingDetail.Text = "";
        AutomationProperties.SetHelpText(RecordingDetail, RecordingDetail.Text);
    }

    private async void ToggleRecording(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || recordingBusy) return;
        recordingBusy = true;
        PaintRecordings();
        try
        {
            recordingConfig = await source.SetRecording(RecordingToggle.IsOn, CancellationToken.None);
            recordingNotice = recordingConfig.Enabled ? "已开启录制：新会话开始记录" : "已关闭录制：新会话不再记录";
        }
        catch (Exception ex) { recordingNotice = $"切换录制失败 · {ex.Message}"; }
        finally
        {
            recordingBusy = false;
            if (!closed) PaintRecordings();
        }
    }

    private void RefreshRecordings(object sender, RoutedEventArgs e)
    {
        if (client is { } source) _ = LoadRecordings(source);
    }

    /// <summary>Opens the replay window. The recording is fetched once and played from memory.</summary>
    private async void ReplayRecording(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || recordingBusy || RecordingList.SelectedItem is not RecordingInfo chosen) return;
        recordingBusy = true;
        PaintRecordings();
        try
        {
            var content = await source.Recording(chosen.Id, CancellationToken.None);
            if (closed) return;
            // A replay window per recording: closing it must not disturb the console.
            new RecordingWindow(content.Info, content.Content).Activate();
            recordingNotice = $"已打开回放 · {chosen.Host}";
        }
        catch (Exception ex) { recordingNotice = $"打开回放失败 · {ex.Message}"; }
        finally
        {
            recordingBusy = false;
            if (!closed) PaintRecordings();
        }
    }

    private void ShowRecordings(object sender, RoutedEventArgs e)
    {
        Page(ManagementPage);
        ManagementTabs.SelectedIndex = RecordingPaneIndex;
        if (client is { } source) _ = LoadManagement(source);
        else if (finding == null) _ = DiscoverHosts();
    }

    /// <summary>
    /// Deletes a recording after an explicit confirmation. The daemon's route takes a literal
    /// `confirm=delete`, so an unconfirmed call cannot remove a file by accident.
    /// </summary>
    private async void DeleteRecording(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || recordingBusy || RecordingList.SelectedItem is not RecordingInfo chosen) return;
        recordingBusy = true;
        PaintRecordings();
        try
        {
            await ConfirmManagement($"删除录制 {chosen.Host}？", "删除",
                chosen.Detail + Environment.NewLine + "录制文件会被删除，无法恢复。",
                async () =>
                {
                    await source.DeleteRecording(chosen.Id, CancellationToken.None);
                    recordingNotice = $"已删除 {chosen.Host} 的录制";
                    recordings = await source.Recordings(CancellationToken.None);
                }, CancellationToken.None);
        }
        finally
        {
            recordingBusy = false;
            if (!closed) PaintRecordings();
        }
    }
}
