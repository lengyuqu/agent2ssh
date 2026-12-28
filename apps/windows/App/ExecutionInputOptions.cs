using System;
using System.IO;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Windows.Storage.Pickers;

namespace Agent2SSHNative;

public sealed partial class ExecutionWindow
{
    private bool fileInput, choosingStdin, loadingStdin, showStdinPreview, changingOutputUnit;
    private int stdinGeneration;
    private (bool Local, string Host)? stdinScope;
    private ExecutionStdinFile? stdinFile;
    private ExecutionOutputUnit outputUnit;
    private string stdinNotice = "", outputUnitNotice = "", stdinPathText = "";

    internal void OpenInputOptions()
    {
        if (!closed) InputOptions.IsExpanded = true;
    }

    private (bool Local, string Host)? CurrentStdinScope()
    {
        if (ModeTabs.SelectedIndex != 0) return null;
        bool local = LocalMode.IsChecked == true;
        string? host = local ? captureSelection == null ? LocalId() : null : SingleTarget.SelectedItem as string;
        return host == null ? null : (local, host);
    }

    private void SetStdinPath(string path)
    {
        stdinPathText = path;
        StdinPath.Text = path;
    }

    private void ForgetStdinFile(string message)
    {
        stdinGeneration++;
        stdinFile = null;
        loadingStdin = showStdinPreview = false;
        stdinNotice = message;
    }

    private void PaintExecutionInput(bool container)
    {
        var scope = CurrentStdinScope();
        if (ModeTabs.SelectedIndex != 2 && fileInput && stdinScope != scope)
        {
            ForgetStdinFile("执行目标已变化，请为当前目标重新选择文件，或清除标准输入。");
            SetStdinPath("");
            stdinScope = scope;
        }

        bool editable = !DraftTransitionBusy;
        StdinBox.Visibility = fileInput ? Visibility.Collapsed : Visibility.Visible;
        StdinBox.IsEnabled = editable && !container;
        StdinUseFile.Visibility = fileInput ? Visibility.Collapsed : Visibility.Visible;
        StdinUseFile.IsEnabled = editable && !container;
        StdinFilePanel.Visibility = fileInput ? Visibility.Visible : Visibility.Collapsed;
        StdinPath.IsEnabled = StdinLoad.IsEnabled = StdinBrowse.IsEnabled = editable && scope != null;
        StdinUseManual.IsEnabled = StdinClear.IsEnabled = editable;
        StdinPreviewToggle.IsEnabled = editable && stdinFile != null;
        StdinPreviewToggle.Content = showStdinPreview ? "隐藏预览" : "预览文件";
        StdinPreview.Visibility = showStdinPreview && stdinFile != null ? Visibility.Visible : Visibility.Collapsed;
        string preview = showStdinPreview ? stdinFile?.Preview ?? "" : "";
        if (StdinPreview.Text != preview) StdinPreview.Text = preview;

        string note = container
            ? "容器命令捕获不支持标准输入。"
            : choosingStdin ? "正在选择标准输入文件…"
            : loadingStdin ? "正在读取标准输入文件…"
            : stdinFile is { } file ? $"{file.ByteCount:N0} 字节" +
                (file.PreviewIsPartial ? " · 预览仅显示开头最多 4096 字节" : "")
            : stdinNotice;
        if (container && (fileInput || StdinBox.Text.Length != 0))
            note += " 请清除标准输入后运行。";
        SetInputLabel(StdinInputNotice, note);

        TimeoutBox.IsEnabled = OutputLimitBox.IsEnabled = OutputLimitUnitBox.IsEnabled = editable;
        SetInputLabel(OutputLimitNotice, GetOutputLimit(out _) ? outputUnitNotice : OutputLimitProblem());
    }

    private static void SetInputLabel(TextBlock field, string text)
    {
        field.Text = text;
        field.Visibility = text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        AutomationProperties.SetName(field, text);
    }

    private bool GetOutputLimit(out long? bytes) =>
        ExecutionInput.TryParseOutputLimit(OutputLimitBox.Text, outputUnit, out bytes);

    private string OutputLimitProblem() => outputUnit == ExecutionOutputUnit.Bytes
        ? "输出上限必须是 1–4,294,967,296 之间的整数字节。"
        : "输出上限必须是 1–4096 之间的整数 MiB。";

    private void OutputUnitChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!ready || changingOutputUnit || OutputLimitUnitBox.SelectedIndex < 0) return;
        var next = (ExecutionOutputUnit)OutputLimitUnitBox.SelectedIndex;
        if (GetOutputLimit(out long? bytes))
        {
            if (!ExecutionInput.TryFormatOutputLimit(bytes, next, out string text))
            {
                changingOutputUnit = true;
                OutputLimitUnitBox.SelectedIndex = (int)outputUnit;
                changingOutputUnit = false;
                outputUnitNotice = "当前字节数无法精确换算为整数 MiB，已保留字节单位。";
                InvalidatePreview();
                return;
            }
            OutputLimitBox.Text = text;
        }
        outputUnit = next;
        outputUnitNotice = "";
        InvalidatePreview();
    }

    private void UseFileStdin(object sender, RoutedEventArgs args)
    {
        fileInput = true;
        stdinScope = CurrentStdinScope();
        InvalidatePreview();
        if (stdinScope != null) StdinPath.Focus(FocusState.Programmatic);
    }

    private void UseManualStdin(object sender, RoutedEventArgs args)
    {
        fileInput = false;
        ForgetStdinFile("");
        SetStdinPath("");
        InvalidatePreview();
        if (StdinBox.IsEnabled) StdinBox.Focus(FocusState.Programmatic);
    }

    private void ClearStdin(object sender, RoutedEventArgs args)
    {
        StdinBox.Text = "";
        UseManualStdin(sender, args);
    }

    private void StdinPathChanged(object sender, TextChangedEventArgs e)
    {
        if (!ready || !fileInput || stdinPathText == StdinPath.Text) return;
        stdinPathText = StdinPath.Text;
        ForgetStdinFile("");
        InvalidatePreview();
    }

    private void ToggleStdinPreview(object sender, RoutedEventArgs args)
    {
        showStdinPreview = !showStdinPreview;
        PaintExecutionInput(false);
    }

    private async void LoadStdinPath(object sender, RoutedEventArgs args)
    {
        if (CurrentStdinScope() is { } scope && !choosingStdin)
            await LoadStdinFile(StdinPath.Text.Trim(), scope);
    }

    private async void BrowseStdinFile(object sender, RoutedEventArgs args)
    {
        if (CurrentStdinScope() is not { } scope || choosingStdin || running != null) return;
        ForgetStdinFile("");
        SetStdinPath("");
        int readGeneration = stdinGeneration;
        choosingStdin = true;
        InvalidatePreview();
        string? path = null;
        try
        {
            var picker = new FileOpenPicker(AppWindow.Id);
            picker.FileTypeFilter.Add("*");
            path = (await picker.PickSingleFileAsync())?.Path;
        }
        catch (Exception)
        {
            if (!closed && readGeneration == stdinGeneration)
                stdinNotice = "无法打开标准输入文件选择器，请重试或输入文件路径。";
        }
        finally { choosingStdin = false; }
        if (closed) return;
        if (readGeneration != stdinGeneration || CurrentStdinScope() != scope)
        {
            UpdateMode();
            return;
        }
        if (path == null)
        {
            if (stdinNotice.Length == 0) stdinNotice = "已取消选择。请选择文件，或清除标准输入。";
            InvalidatePreview();
            return;
        }
        await LoadStdinFile(path, scope);
    }

    private async Task LoadStdinFile(string path, (bool Local, string Host) scope)
    {
        if (closed || running != null || !fileInput) return;
        ForgetStdinFile("");
        SetStdinPath(path);
        if (path.Length == 0)
        {
            stdinNotice = "请输入文件路径或浏览选择文件。";
            InvalidatePreview();
            return;
        }
        int readGeneration = stdinGeneration;
        loadingStdin = true;
        InvalidatePreview();
        try
        {
            var file = await Task.Run(() => ExecutionStdinFile.Load(path));
            if (closed || readGeneration != stdinGeneration || CurrentStdinScope() != scope) return;
            if (!ExecutionInput.RequestFits(new { stdin = file.Text }, DaemonClient.ReviewJson))
                throw new InvalidDataException("标准输入文件编码为 JSON 后超过 2 MiB，请选择更小的文件。");
            stdinFile = file;
            SetStdinPath(file.Path);
        }
        catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException or
            ArgumentException or NotSupportedException)
        {
            if (closed || readGeneration != stdinGeneration) return;
            stdinNotice = error is InvalidDataException ? error.Message : "无法读取标准输入文件，请检查路径与访问权限。";
        }
        finally
        {
            if (!closed && readGeneration == stdinGeneration)
            {
                loadingStdin = false;
                InvalidatePreview();
            }
        }
    }

    private string? SingleInputProblem(bool container)
    {
        if (container && (fileInput || StdinBox.Text.Length != 0))
            return "容器命令捕获不支持标准输入，请先清除标准输入。";
        if (fileInput && stdinFile == null)
            return stdinNotice.Length == 0 ? "请选择并加载标准输入文件。" : stdinNotice;
        return GetOutputLimit(out _) ? null : OutputLimitProblem();
    }

    private bool TrySingleRequest(string host, string command, bool container, out ExecRequest request)
    {
        request = null!;
        if (SingleInputProblem(container) is { } message)
        {
            ResultStatus.Text = message;
            return false;
        }
        GetOutputLimit(out long? maxBytes);
        string? stdin = fileInput ? stdinFile?.Text : StdinBox.Text.Length == 0 ? null : StdinBox.Text;
        request = new ExecRequest(host, command, ForceToggle.IsChecked == true, TimeoutSeconds(), stdin, maxBytes);
        return true;
    }

    private bool CheckSingleRequestBody(ExecRequest request)
    {
        if (ExecutionInput.RequestFits(request, DaemonClient.ReviewJson)) return true;
        ResultStatus.Text = "标准输入、命令和目标信息编码为 JSON 后超过 2 MiB，请缩小请求。未执行命令。";
        return false;
    }

    private async Task<bool> VerifyStdinFile(int generation, bool local, string host, CancellationToken token)
    {
        if (stdinFile is not { } file) return true;
        bool current = await Task.Run(file.IsCurrent, token);
        token.ThrowIfCancellationRequested();
        if (!IsCurrentSingle(generation, local, host))
        {
            ReportStalePreflight();
            return false;
        }
        if (current) return true;
        const string message = "标准输入文件已变化或不可读取，请重新选择文件或清除。";
        ForgetStdinFile(message);
        InvalidatePreview();
        ResultStatus.Text = $"{message} 未执行命令。";
        return false;
    }

    private static string BackgroundInputSummary(ExecRequest request)
    {
        string input = request.Stdin == null ? "未提供" : $"{Encoding.UTF8.GetByteCount(request.Stdin)} 字节";
        long requested = request.MaxOutputBytes ?? ExecutionInput.BackgroundOutputLimit;
        long actual = Math.Min(requested, ExecutionInput.BackgroundOutputLimit);
        string limit = actual == requested ? $"{actual} 字节" : $"{actual} 字节（后台任务上限，填写值 {requested} 字节）";
        return $"标准输入：{input} · 输出上限：{limit}";
    }
}
