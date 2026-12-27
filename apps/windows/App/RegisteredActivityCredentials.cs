using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

internal sealed partial class RegisteredActivityWindow
{
    private readonly TextBlock credentialSummary = Text("CredentialSummary");
    private readonly Button credentials = Button("查看凭据状态", "Credentials");
    private CancellationTokenSource? credentialRead;
    private bool openingCredentials;

    private FrameworkElement CredentialRow()
    {
        credentials.IsEnabled = false;
        credentials.Click += async (_, _) =>
        {
            if (openingCredentials || selection is not { } origin || snapshot is not { } selected) return;
            var b = selected.Binding.Target;
            bool Current() => Owns(origin) && snapshot != null && b.SameTarget(snapshot.Binding.Target);
            openingCredentials = true;
            credentials.IsEnabled = false;
            try
            {
                var error = await owner.ShowActivityCredentials(b, Current);
                if (Current()) result.Text = error ?? $"已定位「{b.Alias}」的凭据状态。";
            }
            catch (Exception error)
            {
                if (Current()) result.Text = DaemonClient.MonitorFailure(error).Message();
            }
            finally
            {
                openingCredentials = false;
                if (!closed) UpdateCredentialState(snapshot);
            }
        };
        return Bar(credentials, credentialSummary);
    }

    private void UpdateCredentialState(RegisteredActivitySnapshot? value)
    {
        credentialRead?.Cancel();
        credentialRead = null;
        credentials.IsEnabled = false;
        credentialSummary.Text = "";
        overviewCredential = null;
        if (closed || value == null || selection is not { } selected || !Owns(selected)) return;
        if (value.Binding.Target.Local.Capabilities?.Contains("remote.workflow.extended_settings") != true ||
            value.Binding.Target.Peer.Capabilities?.Contains("remote.workflow.extended_settings") != true)
        {
            credentialSummary.Text = "凭据摘要不可用 · 请升级两端服务。";
            overviewCredential = new(null, MonitorIssue.Unsupported);
            return;
        }
        credentialSummary.Text = "正在读取凭据状态…";
        var request = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token, selected.Stop.Token);
        request.CancelAfter(TimeSpan.FromSeconds(15));
        credentialRead = request;
        _ = ReadSummary(selected, value.Binding.Target, request);
    }

    private async Task ReadSummary(Selection selected, RegisteredConnectionBinding binding, CancellationTokenSource request)
    {
        bool Current() => Owns(selected) && credentialRead == request && owner.RegisteredSettingsSource == selected.Source;
        try
        {
            var status = await selected.Source.ReadRegisteredCredentialSummary(binding, request.Token);
            if (!Current()) return;
            credentialSummary.Text = "凭据 · " + status.Label;
            overviewCredential = new(status, null);
            credentials.IsEnabled = !openingCredentials;
            PaintOverview();
        }
        catch (Exception error)
        {
            if (Current())
            {
                var issue = error is DaemonApiException { StatusCode: System.Net.HttpStatusCode.Forbidden or
                    System.Net.HttpStatusCode.Unauthorized } ? MonitorIssue.Refused : DaemonClient.MonitorFailure(error);
                credentialSummary.Text = "凭据摘要不可用 · " + issue.Message();
                overviewCredential = new(null, issue);
                PaintOverview();
            }
        }
        finally
        {
            if (credentialRead == request) credentialRead = null;
            request.Dispose();
        }
    }
}
