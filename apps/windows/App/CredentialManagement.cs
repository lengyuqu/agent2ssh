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
