using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private readonly List<RegisteredTerminalTarget> openingRegisteredTerminals = [];

    private TerminalPane? FindRegisteredTerminal(DaemonClient source, RegisteredTerminalTarget target) => Panes
        .Where(pane => pane.Source == source && pane.CanReturn && pane.RegisteredTarget?.Matches(target) == true)
        .MaxBy(pane => pane.LastActive);

    internal bool HasRegisteredTerminal(RegisteredConnectionBinding binding, HostEntry host, ExpectedExecRoute route) =>
        client is { } source && FindRegisteredTerminal(source, new(binding, host, route)) != null;

    internal async Task<string?> OpenRegisteredTerminal(RegisteredConnectionBinding binding, HostEntry host,
        ExpectedExecRoute route, bool focusOnly, Func<bool> current)
    {
        if (client is not { } source || closed || exiting || closeDialog || !current())
            return RegisteredTerminalTarget.Changed;
        var target = new RegisteredTerminalTarget(binding, host, route);
        if (!target.IsBound) return RegisteredTerminalTarget.Changed;
        if (RegisteredTerminalTarget.Refusal(binding) is { } refusal) return refusal;
        var selected = FindRegisteredTerminal(source, target);
        const string closedPane = "原登记终端已关闭，请重新选择打开。";
        if (focusOnly && selected == null) return closedPane;
        if (selected == null && openingRegisteredTerminals.Any(target.Matches))
            return "正在核对并打开所选登记终端。";
        if (selected == null) openingRegisteredTerminals.Add(target);

        try
        {
            using var budget = new CancellationTokenSource(TimeSpan.FromSeconds(25));
            await source.VerifyRegisteredTerminal(target, budget.Token);
            if (source != client || closed || exiting || closeDialog || !current())
                return RegisteredTerminalTarget.Changed;
            if (selected != null)
            {
                // A focus request stays with the pane the user selected, including across
                // asynchronous route verification. It never creates a replacement.
                if (!selected.CanReturn || !Panes.Contains(selected)) return closedPane;
                SelectTerminalTab(selected);
            }
            else
            {
                MountTerminalPane(source, host, registered: target);
            }
            Activate();
            FocusTerminal();
            return null;
        }
        catch (Exception error) { return RegisteredTerminalError(error); }
        finally
        {
            if (selected == null) openingRegisteredTerminals.Remove(target);
        }
    }

    private async Task OpenAnotherRegisteredPane(TerminalPane pane, bool split, bool right = false)
    {
        if (pane.RegisteredTarget is not { } target || !pane.CanReturn || openingRegisteredTerminals.Any(target.Matches)) return;
        openingRegisteredTerminals.Add(target);
        try
        {
            using var budget = new CancellationTokenSource(TimeSpan.FromSeconds(25));
            await pane.Source.VerifyRegisteredTerminal(target, budget.Token);
            if (!IsCurrentRegisteredPane(pane) || closeDialog || remotePage) return;
            MountTerminalPane(pane.Source, target.Host, split ? pane : null, right, registered: target);
        }
        catch (Exception error)
        {
            if (IsCurrentRegisteredPane(pane)) WarnTab(pane, RegisteredTerminalError(error));
        }
        finally { openingRegisteredTerminals.Remove(target); }
    }

    private bool IsCurrentRegisteredPane(TerminalPane pane) =>
        !closed && !exiting && currentPane == pane && pane.Source == client && pane.CanReturn;

    private static string RegisteredTerminalError(Exception error) => error switch
    {
        DaemonInstanceChangedException or MonitorReadException { Issue: MonitorIssue.Changed } => RegisteredTerminalTarget.Changed,
        MonitorReadException { Issue: MonitorIssue.Unsupported } or
            HttpRequestException { StatusCode: HttpStatusCode.PreconditionFailed or HttpStatusCode.NotFound } =>
            RegisteredTerminalTarget.Unavailable,
        _ => error.Message
    };
}
