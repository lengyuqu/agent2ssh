using System;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    internal async void UnlockVault(object sender, RoutedEventArgs e)
    {
        await RunManagement(async (source, ct) =>
        {
            var current = await source.Credentials(ct);
            credentials = current;
            if (current.Ready || current.KeyMissing) return;
            bool initialize = !current.Initialized;
            string title = initialize ? "设置主密码" : "解锁凭据库";
            var password = SecretField("MasterPassword", "主密码");
            var confirm = SecretField("ConfirmMasterPassword", "再次输入主密码");
            try
            {
                await EditDialog(title, initialize ? "设置" : "解锁",
                    initialize ? Form(password, confirm) : Form(password), async () =>
                    {
                        string value = ReadPassword(password, initialize ? confirm : null);
                        var result = await source.Unlock(initialize, value, ct);
                        if (!result.Unlocked) throw new InvalidOperationException("daemon 未确认凭据库已解锁");
                        credentials = result;
                        ManagementStatus.Text = result.MigrationWarning ?? result.Label;
                    }, ct);
            }
            finally
            {
                password.Password = confirm.Password = "";
            }
        });
    }

    internal async void RotatePassword(object sender, RoutedEventArgs e)
    {
        await RunManagement(async (source, ct) =>
        {
            await RequireUnlocked(source, ct);
            var password = SecretField("NewMasterPassword", "新主密码");
            var confirm = SecretField("ConfirmNewMasterPassword", "再次输入新主密码");
            try
            {
                await EditDialog("更改凭据库主密码", "更改",
                    Form(new TextBlock
                    {
                        Text = "更改后，仍缓存旧凭据的客户端需要重新加载，必要时以新密码解锁。",
                        TextWrapping = TextWrapping.Wrap
                    }, password, confirm), async () =>
                    {
                        credentials = await source.ChangePassword(ReadPassword(password, confirm), ct);
                        ManagementStatus.Text = "主密码已更改";
                    }, ct);
            }
            finally
            {
                password.Password = confirm.Password = "";
            }
        });
    }

    internal async void AnswerAuthentication(object sender, RoutedEventArgs e)
    {
        if (PromptList.SelectedItem is not AuthPrompt selected) return;
        await RunManagement(async (source, ct) =>
        {
            var input = SecretField("PromptResponse", "应答");
            try
            {
                await EditDialog("应答 SSH 认证", "发送",
                    Form(new TextBlock { Text = selected.ToString(), TextWrapping = TextWrapping.Wrap }, input), async () =>
                    {
                        var result = await source.AnswerPrompt(selected.Nonce, ReadPassword(input), ct);
                        if (result.Nonce != selected.Nonce || result.Status != "responded")
                            throw new InvalidOperationException("daemon 未确认应答已提交");
                        promptNotice = "应答已提交，认证结果请查看终端";
                        authPrompts = Array.FindAll(authPrompts, prompt => prompt.Nonce != selected.Nonce);
                        SetItems(PromptList, authPrompts, null, prompt => prompt.Nonce);
                    }, ct);
            }
            finally { input.Password = ""; }
        });
    }

    private async Task ShowPrivilegePrompt(ReviewConnection connection, DesktopAuthentication prompt)
    {
        if (editDialogOpen || !CanUsePrivilege(connection) ||
            connection.PrivilegeSnapshot?.Contains(prompt, DateTimeOffset.UtcNow) != true) return;
        var session = connection.PrivilegeSession!;
        if (!session.Attempts.CanAnswer(prompt.Prompt.Binding)) return;

        var input = SecretField("PrivilegeAnswer", prompt.Prompt.Challenge == DesktopChallengeV1.OneTimeCode ? "验证码" : "密码");
        input.PasswordRevealMode = PasswordRevealMode.Hidden;
        var status = Label(PrivilegeDeadline(prompt));
        var fields = Form(PrivilegeSummary(prompt.Prompt.Plan), status, input);
        var save = new CheckBox { IsChecked = false };
        if (prompt.SaveLabel is { } label)
        {
            save.Content = Label(label);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(save, "PrivilegeSaveAnswer");
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(save, label);
            fields.Children.Add(save);
        }

        using var live = CancellationTokenSource.CreateLinkedTokenSource(connection.Token);
        void ClearInput() { input.Password = ""; save.IsChecked = false; }
        void Refresh()
        {
            status.Text = PrivilegeDeadline(prompt);
            if (!live.IsCancellationRequested && session.Attempts.CanAnswer(prompt.Prompt.Binding) &&
                (!CanUsePrivilege(connection) || connection.PrivilegeSnapshot?.Contains(prompt, DateTimeOffset.UtcNow) != true))
            {
                ClearInput();
                live.Cancel();
                if (IsCurrentReview(connection)) ShowPrivilegeStatus("原验证已过期、已处理或绑定已变化。请核对原任务。");
            }
        }
        refreshPrivilegeDialog = Refresh;
        try
        {
            await EditDialog(PrivilegeChallengeTitle(prompt), "验证并继续", fields, async () =>
            {
                if (!CanUsePrivilege(connection)) throw new InvalidOperationException("无法核对原验证请求。");
                string answer = ReadPassword(input);
                var target = save.IsChecked == true ? prompt.AllowedSave : null;
                ClearInput();
                try
                {
                    var receipt = await session.Answer(prompt, answer, target, DaemonClient.DialogCancellation.Value);
                    TrackPrivilegeFeedback(connection, prompt.Task.TaskId, receipt switch
                        {
                            DesktopPromptReceiptV1.Received => "应答已收到。验证和保存结果请查看原任务。",
                            DesktopPromptReceiptV1.AlreadyHandled => "该应答已处理。请查看原任务。",
                            DesktopPromptReceiptV1.Expired => "验证已过期。请查看原任务。",
                            _ => "原验证绑定已变化。请查看原任务。"
                        });
                }
                catch (Exception)
                {
                    TrackPrivilegeFeedback(connection, prompt.Task.TaskId, "应答回执待确认。正在查询原待办与任务。");
                }
                finally
                {
                    if (IsCurrentReview(connection)) _ = ReadDesktopPrivilege(connection);
                }
            }, live.Token, target: prompt.Task.TaskId, initialFocus: input, onInvalidated: ClearInput);
        }
        finally
        {
            refreshPrivilegeDialog = null;
            ClearInput();
        }
    }

    private async Task CancelPrivilegeTask(ReviewConnection connection, DesktopAuthentication prompt)
    {
        if (!CanUsePrivilege(connection)) return;
        await ConfirmManagement("取消此托管任务？", "取消任务",
            $"任务 {prompt.Task.TaskId} · {prompt.Prompt.Plan.IdentityLabel}", async () =>
            {
                if (!CanUsePrivilege(connection)) throw new InvalidOperationException("无法核对原验证请求。");
                try
                {
                    bool submitted = await connection.PrivilegeSession!.Cancel(prompt, DaemonClient.DialogCancellation.Value);
                    TrackPrivilegeFeedback(connection, prompt.Task.TaskId,
                        submitted ? "已提交取消。正在查询原任务。" : "原验证已变化或已处理。请查看原任务。");
                }
                catch (Exception)
                {
                    TrackPrivilegeFeedback(connection, prompt.Task.TaskId, "取消回执待确认。正在查询原任务。");
                }
                finally
                {
                    if (IsCurrentReview(connection)) _ = ReadDesktopPrivilege(connection);
                }
            }, connection.Token, target: prompt.Task.TaskId);
    }

    internal async void RememberPassphrase(object sender, RoutedEventArgs e)
    {
        if (PassphraseHost.SelectedItem is not string host) return;
        await RunManagement(async (source, ct) =>
        {
            var password = SecretField("TemporaryPassphrase", "私钥口令");
            try
            {
                await EditDialog($"记忆 {host} 的临时口令", "记忆",
                    Form(new TextBlock { Text = "口令由共享 daemon 暂存，供新的 SSH 连接使用。", TextWrapping = TextWrapping.Wrap },
                        password), async () =>
                    {
                        await source.RememberPassphrase(host, ReadPassword(password), ct);
                        ManagementStatus.Text = $"已记忆 {host} 的临时口令";
                    }, ct);
            }
            finally { password.Password = ""; }
        });
    }

    internal async void ForgetPassphrase(object sender, RoutedEventArgs e)
    {
        if (PassphraseHost.SelectedItem is string host) await ForgetPassphrase(host);
    }

    internal async void ClearPassphrases(object sender, RoutedEventArgs e) => await ForgetPassphrase(null);

    private Task ForgetPassphrase(string? host) => RunManagement(async (source, ct) =>
    {
        string target = host == null ? "所有主机" : host;
        await ConfirmManagement($"清除 {target} 的临时口令？", "清除",
            "之后新建 SSH 连接时将重新读取可用凭据。",
            async () =>
            {
                await source.ForgetPassphrase(host, ct);
                ManagementStatus.Text = $"已清除 {target} 的临时口令";
            }, ct);
    });

    private static string ReadPassword(PasswordBox input, PasswordBox? confirmation = null)
    {
        string value = input.Password;
        if (value.Length == 0) throw new ArgumentException($"请输入{input.Header}");
        if (confirmation != null && value != confirmation.Password)
            throw new ArgumentException("两次输入的主密码不同");
        return value;
    }
}
