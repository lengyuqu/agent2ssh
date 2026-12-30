using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    // Same Win32 boot clock as the local daemon. Stopwatch timestamps need not
    // share this epoch, and a wall-clock adjustment cannot extend a gesture.
    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern ulong GetTickCount64();

    private readonly Guid terminalCredentialWindow = Guid.NewGuid();
    private readonly HashSet<VirtualKey> credentialKeys = [];
    private ulong terminalCredentialPresentation;

    private void BindTerminalCredentialShortcuts()
    {
        Root.PreviewKeyUp += (_, e) =>
        {
            if (credentialKeys.Remove(e.Key)) e.Handled = true;
        };
        Activated += (_, e) =>
        {
            if (e.WindowActivationState == WindowActivationState.Deactivated)
                InvalidateTerminalCredentialPresentation();
        };
    }

    private void InvalidateTerminalCredentialPresentation()
    {
        terminalCredentialPresentation++;
        credentialKeys.Clear();
    }

    private TerminalCredentialAvailability TerminalCredentialState(TerminalPane? pane)
    {
        if (pane == null || !pane.IsLocal || pane.Session.Kind != TerminalKind.Ssh || pane.Host == null)
            return TerminalCredentialAvailability.Blocked("仅本人独占的本机原生 SSH 终端可使用密码。");
        if (closed || exiting || !pane.Session.Writable || pane.Session.Id is not { } id)
            return TerminalCredentialAvailability.Blocked("终端已断开，密码未发送。");
        if (!active || closeDialog || editDialogOpen || gateDialog != null || remotePage || paletteOpen ||
            commandPanelMode != null || pane.Group != mountedGroup || !Panes.Contains(pane))
            return TerminalCredentialAvailability.Blocked("当前窗格状态不允许发送密码。");
        if (broadcastBusy || broadcastSending || broadcastUnconfirmed)
            return TerminalCredentialAvailability.Blocked("广播期间无法发送密码。");
        if (pane.Session.RecordingId != null)
            return TerminalCredentialAvailability.Blocked("录制期间无法发送密码。");
        if ((pane == currentPane && (composing || Input.Text.Length != 0)) || pane.Session.HasQueuedInput)
            return TerminalCredentialAvailability.Blocked("终端输入或验证仍在处理，密码未发送。");
        if (!ReferenceEquals(client, pane.Source) || !pane.Source.Endpoint.IsLoopback ||
            !pane.Source.Supports("terminal.credential_use.v1") || pane.CredentialAdapter is not { } adapter)
            return TerminalCredentialAvailability.Blocked("此服务无法保护终端密码输入。");

        var live = adapter.Current();
        if (live.Binding is { } binding &&
            (binding.DaemonInstance != pane.Source.DiscoveryInstanceId ||
             binding.Window != terminalCredentialWindow || binding.Pane != pane.CredentialPaneId ||
             binding.Terminal != id ||
             binding.Host != pane.Host.Name || binding.Login != pane.Session.Login ||
             string.IsNullOrEmpty(binding.Login) || string.IsNullOrEmpty(binding.CredentialRevision)))
            return TerminalCredentialAvailability.Blocked("原终端或凭据已变化，密码未发送。");
        return live;
    }

    private async Task SubmitTerminalCredential(TerminalPane pane, TerminalCredentialActions.Choice choice,
        TerminalCredentialKind kind, ulong presentation)
    {
        var adapter = pane.CredentialAdapter;
        if (adapter == null) return;

        TerminalCredentialAvailability Current() =>
            presentation == terminalCredentialPresentation && ReferenceEquals(adapter, pane.CredentialAdapter) ?
                TerminalCredentialState(pane) : TerminalCredentialAvailability.Blocked("原终端或凭据已变化，密码未发送。");
        void Show(string message)
        {
            if (!Panes.Contains(pane)) return;
            pane.View.CredentialNotice.Message = message;
            pane.View.CredentialNotice.IsOpen = true;
        }

        var actions = pane.CredentialActions;
        await actions.Submit(choice, kind, Current, adapter.Send, Show);
        if (!actions.OffersFallback(choice)) return;

        if (Current().Binding != choice.Binding)
        {
            actions.CloseMissing(choice, Current, adapter.CancelManual, Show);
            return;
        }

        var password = new PasswordBox { Header = "仅本次输入，不保存", Visibility =
            adapter.SendManual == null ? Visibility.Collapsed : Visibility.Visible };
        AutomationProperties.SetAutomationId(password, "TerminalCredentialSecureEntry");
        var body = new StackPanel { Spacing = 8 };
        body.Children.Add(new TextBlock { Text = $"{choice.Binding.Host} · {choice.Binding.Login}", TextWrapping = TextWrapping.Wrap });
        body.Children.Add(password);
        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot,
            Title = "未保存所选密码。",
            Content = body,
            PrimaryButtonText = adapter.SendManual == null ? "" : "发送密码",
            IsPrimaryButtonEnabled = false,
            SecondaryButtonText = review?.Client == pane.Source ? "前往主机编辑" : "",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.None
        };
        password.PasswordChanged += (_, _) => dialog.IsPrimaryButtonEnabled = password.Password.Length > 0;
        ContentDialogResult result = ContentDialogResult.None;
        string value = "";
        try
        {
            result = await dialog.ShowAsync();
            if (result == ContentDialogResult.Primary) value = password.Password;
        }
        catch (Exception error) when (error is InvalidOperationException or COMException)
        {
            actions.CloseMissing(choice, Current, adapter.CancelManual, Show);
            return;
        }
        finally
        {
            password.Password = "";
        }

        if (result == ContentDialogResult.Primary && adapter.SendManual is { } sendOnce)
        {
            await actions.SubmitMissing(choice, value, Current, sendOnce, adapter.CancelManual, Show);
        }
        else if (result == ContentDialogResult.Secondary)
        {
            Task? editing = null;
            actions.CloseMissing(choice, Current, adapter.CancelManual, Show, binding =>
            {
                if (pane.Host is not { } original || review?.Client != pane.Source ||
                    inventory?.Hosts.SingleOrDefault(host => host.Name == binding.Host) is not { } live ||
                    live.ChangesConnection(original)) return false;
                editing = RunManagement(async (source, token) =>
                {
                    if (ReferenceEquals(source, pane.Source)) await HostForm(source, live, token);
                });
                return true;
            });
            if (editing != null) await editing;
        }
        else
        {
            actions.CloseMissing(choice, Current, adapter.CancelManual, Show);
        }
    }

    private async Task<bool> HandleTerminalCredentialKey(KeyRoutedEventArgs e, bool ctrl, bool shift, bool alt)
    {
        if (!active || !focused || !ReferenceEquals(FocusManager.GetFocusedElement(Root.XamlRoot), Input) ||
            !AcceptInput || composing || currentPane is not { } pane)
            return false;
        var kind = TerminalCredentialActions.Shortcut(ctrl, shift, alt, Held(VirtualKey.RightMenu), (char)e.Key);
        if (kind is not { } selected) return false;
        if (e.KeyStatus.WasKeyDown) return credentialKeys.Contains(e.Key);
        if (pane.CredentialActions.Prepare(() => TerminalCredentialState(pane)) is not { } choice) return false;
        credentialKeys.Add(e.Key);
        e.Handled = true;
        await SubmitTerminalCredential(pane, choice, selected, terminalCredentialPresentation);
        return true;
    }

    private void AddTerminalCredentialMenu(MenuFlyout menu, TerminalPane? pane)
    {
        var group = new MenuFlyoutSubItem { Text = "使用已保存的密码" };
        AutomationProperties.SetAutomationId(group, "TerminalUseSavedPassword");
        var target = new MenuFlyoutItem { IsEnabled = false };
        var tip = new MenuFlyoutItem { Text = "仅在确认当前终端正等待该账户密码时使用。", IsEnabled = false };
        var login = new MenuFlyoutItem { Text = "登录账户密码" };
        var su = new MenuFlyoutItem { Text = "su 密码（root）" };
        AutomationProperties.SetAutomationId(login, "TerminalUseLoginPassword");
        AutomationProperties.SetAutomationId(su, "TerminalUseSuPassword");
        group.Items.Add(target);
        group.Items.Add(tip);
        group.Items.Add(login);
        group.Items.Add(su);
        menu.Items.Add(group);

        TerminalCredentialActions.Choice? choice = null;
        ulong presentation = 0;
        menu.Opening += (_, _) =>
        {
            presentation = terminalCredentialPresentation;
            var availability = pane?.CredentialActions.Availability(() => TerminalCredentialState(pane)) ??
                               TerminalCredentialState(pane);
            choice = pane?.CredentialActions.Prepare(() => availability);
            target.Text = choice is { Binding: var binding } ? $"{binding.Host} · {binding.Login}" :
                availability.Reason ?? "当前窗格状态不允许发送密码。";
            tip.Visibility = choice == null ? Visibility.Collapsed : Visibility.Visible;
            login.IsEnabled = su.IsEnabled = choice != null;
        };
        async Task Pick(TerminalCredentialKind kind)
        {
            if (pane == null || choice is not { } original) return;
            choice = null;
            await SubmitTerminalCredential(pane, original, kind, presentation);
        }
        login.Click += async (_, _) => await Pick(TerminalCredentialKind.LoginPassword);
        su.Click += async (_, _) => await Pick(TerminalCredentialKind.SuPassword);
    }
}
