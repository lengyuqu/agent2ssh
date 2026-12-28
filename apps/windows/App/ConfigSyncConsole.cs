using System;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW18 / F70. Team configuration export, import preview, confirmed import, read-back and
/// the read-only SSH config comparison/export.
///
/// The import path never retries on its own: the daemon saves hosts before it writes rules
/// and playbooks, so a failed or unanswered request can still have changed part of the
/// configuration. After every attempt the client reads the real state back and says what it
/// found, including which hosts/rules did not land.
///
/// A preview is bound to the file path and content hash it came from. Editing or clearing the
/// path, replacing the file, a daemon change or finishing an import invalidates the preview, so
/// a confirm can never submit a different file or replay the same import twice.
/// </summary>
public sealed partial class MainWindow
{
    private bool configBusy;
    private JsonElement? configBundle;
    private ConfigDiffPreview? configPreview;
    private string? configPreviewPath;
    private string? configPreviewHash;
    private string? configNotice;
    private string? configReadback;
    private string sshSyncNotice = "", sshSyncDetails = "";
    private bool configSettingPath;

    private void ResetConfigState()
    {
        configBusy = false;
        configBundle = null;
        configPreview = null;
        configPreviewPath = null;
        configPreviewHash = null;
        configNotice = null;
        configReadback = null;
        sshSyncNotice = "";
        sshSyncDetails = "";
    }

    private void PaintConfig()
    {
        if (ConfigStatus == null) return;
        ShowText(ConfigStatus, configNotice ?? (client == null ? "尚未连接本地 daemon" : "可导出团队配置，或选择 JSON 文件预览导入。"));
        ShowText(ConfigPreviewSummary, configPreview == null ? "尚未选择导入文件。" : configPreview.Summary);
        ShowText(ConfigPreviewHosts, configPreview == null ? "" : ConfigSyncModel.DescribePreview(configPreview));
        ShowText(ConfigReadback, configReadback ?? "尚未执行导入。");
        ShowText(SshSyncStatus, sshSyncNotice.Length == 0 ? "尚未读取 SSH 配置差异。" : sshSyncNotice);
        ShowText(SshSyncDetails, sshSyncDetails);
        bool ready = client != null && !configBusy;
        ConfigExport.IsEnabled = ready;
        ConfigImportPick.IsEnabled = ready;
        ConfigImportApply.IsEnabled = ready && configBundle != null && configPreview != null &&
            (configPreviewPath ?? "") == ConfigImportPath.Text.Trim();
        SshSyncRefresh.IsEnabled = ready;
        SshSyncExport.IsEnabled = ready;
        PaintSnapshots();
    }

    /// <summary>Any path edit invalidates the preview: the confirm button can never submit a
    /// file the user did not preview.</summary>
    internal void ConfigImportPathChanged(object sender, TextChangedEventArgs e)
    {
        if (configSettingPath) return;
        string path = ConfigImportPath.Text.Trim();
        if (configBundle != null || configPreview != null || configPreviewPath != null)
        {
            configBundle = null;
            configPreview = null;
            configPreviewPath = null;
            configPreviewHash = null;
            configNotice = path.Length == 0
                ? "导入路径已清空，旧预览已失效；如需导入请重新选择并预览。"
                : "导入路径已改变，旧预览已失效；请对当前文件重新预览后再确认。";
            configReadback = null;
            PaintConfig();
        }
    }

    private void SetConfigImportPath(string path)
    {
        configSettingPath = true;
        try { ConfigImportPath.Text = path; }
        finally { configSettingPath = false; }
    }

    private static string HashText(string text) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(text)));

    internal async void ExportConfigClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || configBusy) return;
        configBusy = true;
        configNotice = "正在读取团队配置…";
        PaintConfig();
        try
        {
            var export = await source.ExportTeamConfig(CancellationToken.None);
            if (closed || client != source) return;
            string? path = string.IsNullOrWhiteSpace(ConfigExportPath.Text) ? null : ConfigExportPath.Text.Trim();
            if (path == null)
            {
                var picker = new Microsoft.Windows.Storage.Pickers.FileSavePicker(PickerWindowId(preferSettings: true));
                picker.SuggestedFileName = $"agent2ssh-team-{DateTime.Now:yyyyMMdd-HHmmss}.json";
                picker.FileTypeChoices.Add("团队配置 JSON", new[] { ".json" });
                var file = await picker.PickSaveFileAsync();
                if (file == null)
                {
                    configNotice = "已取消导出，未写入文件。";
                    return;
                }
                path = file.Path;
            }
            var options = new JsonSerializerOptions { WriteIndented = true, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };
            await File.WriteAllTextAsync(path, JsonSerializer.Serialize(export, options), new UTF8Encoding(false));
            int hosts = ConfigSyncModel.HostCount(export);
            bool rules = HasText(export, "risk_rules");
            bool playbooks = HasText(export, "playbooks");
            configNotice = $"已导出 {hosts} 台主机到 {path}（不含私钥路径、密码与口令）；" +
                $"风险规则 {(rules ? "包含原文" : "未包含")} · Playbooks {(playbooks ? "包含原文" : "未包含")}。";
        }
        catch (Exception error)
        {
            configNotice = $"导出失败 · {error.Message}";
        }
        finally
        {
            configBusy = false;
            if (!closed) PaintConfig();
        }
    }

    private static bool HasText(JsonElement export, string property) =>
        export.ValueKind == JsonValueKind.Object && export.TryGetProperty(property, out var value) &&
        value.ValueKind == JsonValueKind.String && !string.IsNullOrEmpty(value.GetString());

    internal async void BrowseConfigImport(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || configBusy) return;
        try
        {
            var picker = new Microsoft.Windows.Storage.Pickers.FileOpenPicker(PickerWindowId(preferSettings: true));
            picker.FileTypeFilter.Add(".json");
            var file = await picker.PickSingleFileAsync();
            if (file == null) return;
            SetConfigImportPath(file.Path);
        }
        catch (Exception error)
        {
            configNotice = $"无法打开文件选择器 · {error.Message}";
            PaintConfig();
            return;
        }
        await PreviewConfigFile(source, ConfigImportPath.Text.Trim());
    }

    internal async void PickConfigImport(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || configBusy) return;
        await PreviewConfigFile(source, ConfigImportPath.Text.Trim());
    }

    private async Task PreviewConfigFile(DaemonClient source, string path)
    {
        // A new preview always starts from nothing, so a failed or stale request cannot leave
        // the previous file's preview behind.
        configBundle = null;
        configPreview = null;
        configPreviewPath = null;
        configPreviewHash = null;
        if (path.Length == 0)
        {
            configNotice = "请先填写或选择团队配置 JSON 文件路径。";
            PaintConfig();
            return;
        }
        configBusy = true;
        configNotice = "正在读取并预览导入…";
        PaintConfig();
        try
        {
            string text = await File.ReadAllTextAsync(path);
            string hash = HashText(text);
            JsonElement parsed;
            try
            {
                using var document = JsonDocument.Parse(text);
                parsed = document.RootElement.Clone();
            }
            catch (JsonException error)
            {
                throw new InvalidDataException($"文件不是有效 JSON：{error.Message}");
            }
            if (!ConfigSyncModel.ValidBundle(parsed, out string? invalid)) throw new InvalidDataException(invalid!);
            var preview = await source.PreviewTeamConfig(parsed, CancellationToken.None);
            if (closed || client != source) return;
            if (ConfigImportPath.Text.Trim() != path)
            {
                configNotice = "预览返回时导入路径已改变，已丢弃该预览；请对当前文件重新预览。";
                return;
            }
            configBundle = parsed;
            configPreview = preview;
            configPreviewPath = path;
            configPreviewHash = hash;
            configReadback = null;
            configNotice = $"已读取 {Path.GetFileName(path)}。核对下方预览后点「确认导入…」；取消不会写入任何内容。修改路径、文件内容或完成一次导入后需重新预览。";
        }
        catch (Exception error)
        {
            configBundle = null;
            configPreview = null;
            configPreviewPath = null;
            configPreviewHash = null;
            configReadback = null;
            configNotice = $"预览失败 · {error.Message}";
        }
        finally
        {
            configBusy = false;
            if (!closed) PaintConfig();
        }
    }

    internal async void ApplyConfigImport(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || configBusy || configBundle is not { } bundle || configPreview is not { } before) return;
        string? previewedPath = configPreviewPath;
        string? previewedHash = configPreviewHash;
        string currentPath = ConfigImportPath.Text.Trim();
        if (string.IsNullOrEmpty(previewedPath) || previewedPath != currentPath || string.IsNullOrEmpty(previewedHash))
        {
            configBundle = null;
            configPreview = null;
            configPreviewPath = null;
            configPreviewHash = null;
            configNotice = "导入路径与预览时不一致，预览已失效；未发送导入请求，请重新预览。";
            configReadback = "未发送任何写入请求。";
            PaintConfig();
            return;
        }
        try
        {
            string currentText = await File.ReadAllTextAsync(currentPath);
            if (HashText(currentText) != previewedHash)
            {
                configBundle = null;
                configPreview = null;
                configPreviewPath = null;
                configPreviewHash = null;
                configNotice = "导入文件内容在预览后发生变化，旧预览已失效；未发送导入请求，请重新预览。";
                configReadback = "未发送任何写入请求。";
                PaintConfig();
                return;
            }
        }
        catch (Exception error)
        {
            configBundle = null;
            configPreview = null;
            configPreviewPath = null;
            configPreviewHash = null;
            configNotice = $"确认前重新读取导入文件失败，未发送请求 · {error.Message}";
            configReadback = "未发送任何写入请求。";
            PaintConfig();
            return;
        }
        string detail = ConfigSyncModel.DescribePreview(before) + Environment.NewLine + Environment.NewLine +
            ConfigSyncModel.PartialWriteNote + Environment.NewLine + Environment.NewLine +
            $"确认后才会写入 {Path.GetFileName(currentPath)}；取消不会修改配置。";
        bool attempted = false;
        string importNotice = "";
        configBusy = true;
        configNotice = "请确认导入…";
        PaintConfig();
        string? readback = null;
        bool clientChanged = false, instanceChanged = false;
        CancellationToken lifecycle = review?.Token ?? CancellationToken.None;
        string importTarget = $"文件 {Path.GetFileName(currentPath)} · {before.Summary}";
        try
        {
            await ConfirmManagement("确认导入团队配置？", "确认导入", detail, async () =>
            {
                attempted = true;
                importNotice = "导入请求已发送，等待 daemon 确认…";
                try
                {
                    var result = await source.ImportTeamConfig(bundle, CancellationToken.None);
                    importNotice = ConfigSyncModel.DescribeResult(result);
                }
                catch (DaemonInstanceChangedException)
                {
                    instanceChanged = true;
                    importNotice = "daemon 实例在导入确认期间已更换：导入请求可能已发送并生效，结果未知；未向新实例提交，也不会自动重试。请重新发现后核对实际状态。";
                    throw;
                }
                catch (OperationCanceledException) when (lifecycle.IsCancellationRequested)
                {
                    importNotice = "daemon 实例在导入确认期间已更换或连接已取消：导入请求可能已发送并生效，结果未知；未向新实例提交，也不会自动重试。";
                }
                catch (OperationCanceledException)
                {
                    importNotice = "导入结果待确认：已停止等待。请求可能已发送并生效，未自动重试；正在回读实际状态供核对。";
                }
                catch (Exception error)
                {
                    // Include every failure, not just timeouts: a 400 names a write failure after
                    // hosts were already saved. Read-back below reports what actually changed.
                    importNotice = $"导入未完整成功 · {error.Message}";
                }
            }, lifecycle, target: importTarget);
        }
        finally
        {
            try
            {
                if (!closed && client == source && !lifecycle.IsCancellationRequested && !instanceChanged)
                {
                    if (attempted)
                    {
                        readback = await ReadBackConfig(source, bundle, before);
                        configReadback = readback;
                        configNotice = importNotice;
                    }
                    else configNotice = "已取消导入，未写入任何内容。";
                }
                else if (!closed)
                {
                    clientChanged = true;
                    configNotice = attempted
                        ? "daemon 实例在确认过程中已更换：导入请求可能已发送并生效，结果未知；未向新实例提交，也不会自动重试。请重新发现后核对实际状态。"
                        : "daemon 实例已更换，导入已取消；未写入任何内容。";
                    configReadback = "未回读：daemon 实例已更换。请重新发现后核对主机与规则。";
                }
            }
            finally
            {
                // One import attempt consumes the preview. A second confirm requires a fresh
                // preview, so the same bundle can never be posted twice by a double click.
                configBundle = null;
                configPreview = null;
                configPreviewPath = null;
                configPreviewHash = null;
                configBusy = false;
                if (!closed)
                {
                    PaintConfig();
                    if (attempted && !clientChanged && client == source)
                        _ = RefreshRuntimeAfterConfigChangeAsync(source, "配置导入已处理");
                }
            }
        }
    }

    /// <summary>Reads the actual state after an import attempt — success, failure or lost reply.</summary>
    private static async Task<string> ReadBackConfig(DaemonClient source, JsonElement bundle, ConfigDiffPreview before)
    {
        try
        {
            var export = await source.ExportTeamConfig(CancellationToken.None);
            var residual = await source.PreviewTeamConfig(bundle, CancellationToken.None);
            bool? rules = ConfigSyncModel.OptionalTextMatches(bundle, export, "risk_rules");
            bool? playbooks = ConfigSyncModel.OptionalTextMatches(bundle, export, "playbooks");
            return ConfigSyncModel.DescribeReadback(before, residual, rules, playbooks, ConfigSyncModel.HostCount(export));
        }
        catch (Exception error)
        {
            return $"无法回读实际状态 · {error.Message}。请稍后刷新，并在主机列表与 daemon 配置中核对实际结果。";
        }
    }

    internal async void RefreshSshSync(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || configBusy) return;
        configBusy = true;
        sshSyncNotice = "正在读取 ~/.ssh/config 差异…";
        sshSyncDetails = "";
        PaintConfig();
        try
        {
            var diff = await source.ReadSshSyncDiff(CancellationToken.None);
            if (closed || client != source) return;
            sshSyncNotice = $"只读对比完成（未修改任何文件）：{diff.Summary}";
            sshSyncDetails = ConfigSyncModel.DescribeSshDiff(diff);
        }
        catch (Exception error)
        {
            sshSyncNotice = $"读取 SSH 配置差异失败 · {error.Message}";
            sshSyncDetails = "";
        }
        finally
        {
            configBusy = false;
            if (!closed) PaintConfig();
        }
    }

    internal async void ExportSshSync(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || configBusy) return;
        bool attempt = false;
        configBusy = true;
        PaintConfig();
        try
        {
            await ConfirmManagement("导出 SSH 配置？", "导出",
                "daemon 会把 Agent2SSH 主机写入其用户目录下的 ~/.ssh/config.d/agent2ssh.conf。\n" +
                "该目录不在 Agent2SSH 的隔离配置内；导出不会修改 ~/.ssh/config 本身，但会覆盖该 include 文件。\n" +
                "确认后才会写入。", () => { attempt = true; return Task.CompletedTask; }, CancellationToken.None);
            if (!attempt) return;
            try
            {
                var result = await source.ExportSshSync(CancellationToken.None);
                sshSyncNotice = $"已导出 {result.HostsExported} 台主机到 {result.Path}";
            }
            catch (Exception error)
            {
                sshSyncNotice = $"导出 SSH 配置失败 · {error.Message}";
            }
        }
        finally
        {
            configBusy = false;
            if (!closed) PaintConfig();
        }
    }
}
