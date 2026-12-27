using System;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

internal sealed partial class RegisteredManagementWindow
{
    private readonly TextBox execCommand = Id(new TextBox { Header = "要在登记服务执行的命令",
        AcceptsReturn = true, MinHeight = 84, TextWrapping = TextWrapping.Wrap }, "ExecCommand");
    private ComboBox? execEnvironment;
    private Button? execSubmit;

    private async Task ShowResidents(RegisteredManagementBinding target, string? id)
    {
        var source = broker ?? throw new DaemonInstanceChangedException();
        var sessions = await source.RegisteredResidentSessions(target, lifetime.Token);
        if (!NavigationCurrent(target.Connection)) throw new DaemonInstanceChangedException();
        pane.Children.Add(new TextBlock { Text = "登记服务常驻 Shell" });
        var list = Id(new ListView { ItemsSource = sessions, MinHeight = 110, MaxHeight = 195,
            SelectionMode = ListViewSelectionMode.Single }, "ResidentList");
        var detail = Id(new TextBox { IsReadOnly = true, AcceptsReturn = true, MinHeight = 72, MaxHeight = 180,
            TextWrapping = TextWrapping.Wrap }, "ResidentOutput");
        var read = Button("读取选中会话", "ResidentRead");
        var prefill = Button("在同一环境执行一次性命令", "ResidentPrefill");
        pane.Children.Add(list);
        pane.Children.Add(Bar(read, prefill));
        pane.Children.Add(detail);
        read.IsEnabled = prefill.IsEnabled = false;
        list.SelectionChanged += (_, _) =>
        {
            detail.Text = list.SelectedItem is ResidentSummary session ? session.Detail : "";
            read.IsEnabled = list.SelectedItem != null;
            prefill.IsEnabled = list.SelectedItem != null && target.CanLocalExec;
        };
        read.Click += async (_, _) =>
        {
            if (list.SelectedItem is not ResidentSummary session) return;
            await Run(async () =>
            {
                var fresh = await Bind(source, target.Connection.Alias, target.Connection);
                var result = await source.RegisteredResidentDetail(fresh, session, lifetime.Token);
                if (!NavigationCurrent(target.Connection)) throw new DaemonInstanceChangedException();
                detail.Text = $"{result.Host} · {result.State}\n{result.Output}" +
                    (result.Truncated ? $"\n输出截断，已省略 {result.DroppedBytes} 字节。" : "");
            });
        };
        prefill.Click += async (_, _) =>
        {
            if (list.SelectedItem is ResidentSummary session)
                await OpenSelected("local_exec", JsonSerializer.Serialize(new { host = session.Host }));
        };
        if (id != null)
        {
            list.SelectedItem = sessions.FirstOrDefault(session => session.Id == id) ??
                throw new InvalidOperationException("该会话已从登记服务移除。");
            list.ScrollIntoView(list.SelectedItem);
        }
        else if (sessions.Length == 0) detail.Text = "该登记服务当前没有常驻 Shell。";
    }

    private async Task ShowExec(RegisteredManagementBinding target, string? host, string? command)
    {
        var source = broker ?? throw new DaemonInstanceChangedException();
        var environments = await source.RegisteredExecEnvironments(target, lifetime.Token);
        if (!NavigationCurrent(target.Connection)) throw new DaemonInstanceChangedException();
        var box = Id(new ComboBox { Header = "登记服务上的执行环境", ItemsSource = environments,
            PlaceholderText = "选择对端环境", MinWidth = 280 }, "ExecEnvironment");
        execEnvironment = box;
        if (host != null)
        {
            if (!environments.Contains(host, StringComparer.Ordinal))
                throw new InvalidOperationException("登记服务未报告该执行环境。");
            box.SelectedItem = host;
        }
        execCommand.Text = command ?? "";
        var submit = Button("确认并执行…", "ExecSubmit");
        execSubmit = submit;
        var output = Id(new TextBox { IsReadOnly = true, AcceptsReturn = true, MinHeight = 78, MaxHeight = 220,
            TextWrapping = TextWrapping.Wrap }, "ExecOutput");
        var layout = new StackPanel { Spacing = 9 };
        layout.Children.Add(new TextBlock { Text = "一次性执行 · 选中登记服务的本地环境" });
        layout.Children.Add(box);
        layout.Children.Add(execCommand);
        layout.Children.Add(submit);
        layout.Children.Add(output);
        pane.Children.Add(layout);
        box.SelectionChanged += (_, _) => Paint();
        execCommand.TextChanged -= ExecDraftChanged;
        execCommand.TextChanged += ExecDraftChanged;
        submit.Click += async (_, _) =>
        {
            if (box.SelectedItem is not string environment || string.IsNullOrWhiteSpace(execCommand.Text)) return;
            var request = new ExecRequest(environment, execCommand.Text, Force: false, TimeoutSecs: 60,
                MaxOutputBytes: 512 * 1024, ChangeId: "win-registered-" + Guid.NewGuid().ToString("N"));
            await Run(() => Write("提交一次性执行", $"对端环境 {environment}\n回查编号 {request.ChangeId}\n\n{request.Command}",
                "ExecConfirm", async (fresh, ct, send) =>
                {
                    var options = await source.RegisteredExecEnvironments(fresh, ct);
                    if (!options.Contains(environment, StringComparer.Ordinal) || !NavigationCurrent(target.Connection))
                        throw new DaemonInstanceChangedException();
                    var receipt = await source.ExecuteRegisteredOnce(fresh, request, ct, send);
                    if (closed) return "";
                    execCommand.Text = "";
                    output.Text = $"标准输出\n{receipt.Stdout}\n标准错误\n{receipt.Stderr}" +
                        (receipt.Truncated ? $"\n已截断 {receipt.DroppedBytes} 字节。" : "");
                    return $"{environment} · {receipt.Outcome} · {receipt.DurationMs} ms";
                }, async (fresh, ct) =>
                {
                    var entry = await source.ReadRegisteredExecAudit(fresh, request, ct);
                    return entry == null ? "原服务尚无匹配的审计记录。" :
                        $"原服务匹配审计 {entry.Ts.LocalDateTime:g} · {entry.Outcome ?? entry.Decision} · 退出码 {entry.ExitCode?.ToString() ?? "—"}。";
                }));
        };
        PaintWorkflow();
    }

    private void ExecDraftChanged(object sender, TextChangedEventArgs args) => Paint();

    private void PaintWorkflow()
    {
        if (execSubmit != null)
            execSubmit.IsEnabled = !Busy && !HasUnknown && current?.CanLocalExec == true &&
                execEnvironment?.SelectedItem != null && !string.IsNullOrWhiteSpace(execCommand.Text);
    }
}
