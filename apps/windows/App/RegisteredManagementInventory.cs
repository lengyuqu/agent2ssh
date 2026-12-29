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
    private async Task ShowProxies(RegisteredManagementBinding target, string? id, string? host)
    {
        var source = broker ?? throw new DaemonInstanceChangedException();
        var rows = await source.ReadRegisteredProxies(target, lifetime.Token);
        if (!NavigationCurrent(target.Connection)) throw new DaemonInstanceChangedException();
        PaintProxyRows(source, target, rows, id, host);
    }

    private Func<bool>? proxySelection;

    internal Func<bool> CaptureDirectoryOrigin()
    {
        var origin = current;
        var selected = hosts.SelectedItem;
        var sectionAtStart = section;
        var check = section == "proxies" ? proxySelection : null;
        return () => !closed && ReferenceEquals(origin, current) && sectionAtStart == section &&
            Equals(selected, hosts.SelectedItem) && (check?.Invoke() ?? true);
    }

    private void PaintProxyRows(DaemonClient source, RegisteredManagementBinding target, HostProxy[] rows,
        string? id, string? host)
    {
        var list = Id(new ListView { ItemsSource = rows, MinHeight = 110, MaxHeight = 180,
            SelectionMode = ListViewSelectionMode.Single }, "ProxyList");
        var references = Id(new ComboBox { Header = "直接使用该代理的主机", MinWidth = 210 }, "ProxyHosts");
        var connection = Button("定位主机连接", "ProxyConnection");
        var edit = Button("编辑代理…", "ProxyEdit");
        var add = Button("新建代理…", "ProxyAdd");
        var remove = Button("删除代理…", "ProxyRemove");
        UiTheme.ToolLists(list);
        UiTheme.ToolActions(primary: [add], danger: [remove]);
        pane.Children.Add(new TextBlock { Text = rows.Length == 0 ? "登记服务未配置代理" : "登记服务代理" });
        pane.Children.Add(list);
        proxySelection = null;
        pane.Children.Add(Bar(add, edit, remove));
        pane.Children.Add(Bar(references, connection));
        add.IsEnabled = target.CanWriteProxies;
        edit.IsEnabled = remove.IsEnabled = connection.IsEnabled = false;
        list.SelectionChanged += (_, _) =>
        {
            var proxy = list.SelectedItem as HostProxy;
            var matches = proxy == null ? [] : target.Hosts.Where(item => item.ProxyId == proxy.Id)
                .Select(item => item.Name).Order(StringComparer.Ordinal).ToArray();
            edit.IsEnabled = proxy != null && target.CanWriteProxies;
            remove.IsEnabled = edit.IsEnabled && matches.Length == 0;
            references.ItemsSource = matches;
            references.SelectedItem = host != null && matches.Contains(host, StringComparer.Ordinal) ? host : null;
        };
        references.SelectionChanged += (_, _) => connection.IsEnabled = references.SelectedItem != null;
        connection.Click += async (_, _) =>
        {
            if (list.SelectedItem is not HostProxy proxy || references.SelectedItem is not string selected) return;
            await Run(async () =>
            {
                var fresh = await Bind(source, target.Connection.Alias, target.Connection);
                var currentProxies = await source.ReadRegisteredProxies(fresh, lifetime.Token);
                if (!NavigationCurrent(target.Connection) ||
                    RegisteredManagementModel.FindProxy(currentProxies, fresh.Hosts, proxy.Id, selected) != proxy)
                    throw new DaemonInstanceChangedException();
                proxySelection = () => list.SelectedItem is HostProxy p && p == proxy &&
                    Equals(references.SelectedItem, selected);
                await Route(fresh, "connections", JsonSerializer.Serialize(new { host = selected }));
            });
        };
        add.Click += async (_, _) => await Run(() => EditProxy(target, null));
        edit.Click += async (_, _) =>
        {
            if (list.SelectedItem is HostProxy proxy) await Run(() => EditProxy(target, proxy));
        };
        remove.Click += async (_, _) =>
        {
            if (list.SelectedItem is HostProxy proxy) await Run(() => ChangeProxy(target, proxy, proxy, remove: true));
        };
        if (RegisteredManagementModel.FindProxy(rows, target.Hosts, id, host) is { } selectedProxy)
        {
            list.SelectedItem = selectedProxy;
            list.ScrollIntoView(selectedProxy);
        }
    }

    private async Task EditProxy(RegisteredManagementBinding target, HostProxy? before)
    {
        if (!target.CanWriteProxies || root.XamlRoot == null) return;
        var name = Id(new TextBox { Header = "名称", Text = before?.Name ?? "" }, "ProxyName");
        var endpoint = Id(new TextBox { Header = "地址", Text = before?.Host ?? "" }, "ProxyAddress");
        var port = Id(new TextBox { Header = "端口", Text = before?.Port.ToString() ?? "" }, "ProxyPort");
        var protocol = Id(new ComboBox { Header = "协议", ItemsSource = new[] { "socks5", "http" },
            SelectedItem = before?.Protocol ?? "socks5" }, "ProxyProtocol");
        var username = Id(new TextBox { Header = "账号", Text = before?.Username ?? "" }, "ProxyUser");
        var fields = new StackPanel { Spacing = 8 };
        foreach (var item in new FrameworkElement[] { name, endpoint, port, protocol, username })
            fields.Children.Add(item);
        var prompt = Id(new ContentDialog { XamlRoot = root.XamlRoot, Title = target.Label, Content = fields,
            PrimaryButtonText = "核对修改…", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close },
            "ProxyEditor");
        bool Valid() => name.Text.Trim().Length != 0 && endpoint.Text.Trim().Length != 0 &&
            ushort.TryParse(port.Text.Trim(), out var number) && number != 0 && protocol.SelectedItem != null;
        foreach (var field in new[] { name, endpoint, port })
            field.TextChanged += (_, _) => prompt.IsPrimaryButtonEnabled = Valid();
        prompt.IsPrimaryButtonEnabled = Valid();
        dialog = prompt;
        bool confirmed;
        try { confirmed = await prompt.ShowThemedAsync() == ContentDialogResult.Primary; }
        finally { dialog = null; }
        if (!confirmed || closed || !Valid()) return;
        var proposal = new HostProxy(before?.Id ?? Guid.NewGuid().ToString("D"), name.Text.Trim(),
            (string)protocol.SelectedItem, endpoint.Text.Trim(), ushort.Parse(port.Text.Trim()),
            string.IsNullOrWhiteSpace(username.Text) ? null : username.Text.Trim());
        await ChangeProxy(target, before, proposal, remove: false);
    }

    private async Task ChangeProxy(RegisteredManagementBinding target, HostProxy? before, HostProxy proposal, bool remove)
    {
        var source = broker ?? throw new DaemonInstanceChangedException();
        var caption = remove ? "删除对端代理" : "保存对端代理";
        await Write(caption, $"{proposal}\n代理 ID {proposal.Id}", "ProxyConfirm", async (fresh, ct, send) =>
        {
            var rows = await source.ReadRegisteredProxies(fresh, ct);
            if (!NavigationCurrent(target.Connection) || rows.FirstOrDefault(item => item.Id == proposal.Id) != before ||
                remove && fresh.Hosts.Any(item => item.ProxyId == proposal.Id))
                throw new DaemonInstanceChangedException();
            if (remove)
            {
                var receipt = await source.RemoveRegisteredProxy(fresh, proposal, ct, send);
                if (!receipt.TryGetProperty("removed", out var value) || value.ValueKind != JsonValueKind.True)
                    throw new InvalidDataException("代理删除回执缺少结果。");
            }
            else if (await source.SaveRegisteredProxy(fresh, proposal, ct, send) != proposal)
                throw new InvalidDataException("代理回执与确认数据不一致。");
            return $"已{(remove ? "删除" : "保存")}登记服务代理 {proposal.Name}。";
        }, async (fresh, ct) =>
        {
            var rows = await source.ReadRegisteredProxies(fresh, ct);
            return rows.FirstOrDefault(item => item.Id == proposal.Id) is { } observed
                ? $"原服务当前记录 {observed}。" : "原服务当前没有此代理记录。";
        });
        if (!HasUnknown && !closed)
        {
            var notice = result.Text;
            pane.Children.Clear();
            var fresh = await Bind(source, target.Connection.Alias, target.Connection);
            await ShowProxies(fresh, remove || notice.Length == 0 ? null : proposal.Id, null);
            result.Text = notice;
        }
    }

    private async Task ShowPolicies(RegisteredManagementBinding target)
    {
        var source = broker ?? throw new DaemonInstanceChangedException();
        var document = await source.ReadRegisteredPolicies(target, lifetime.Token);
        if (!NavigationCurrent(target.Connection)) throw new DaemonInstanceChangedException();
        var list = Id(new ListView { MaxHeight = 240, SelectionMode = ListViewSelectionMode.Single,
            ItemsSource = document.Rules.Select((row, index) => new PolicyItem(row, index)).ToArray() }, "PolicyList");
        var details = Message("PolicyDetail");
        var toggle = Button("切换规则启用状态…", "PolicyToggle");
        pane.Children.Add(new TextBlock { Text = $"登记服务审批策略 · {document.Source}" });
        pane.Children.Add(list);
        pane.Children.Add(toggle);
        pane.Children.Add(details);
        toggle.IsEnabled = false;
        list.SelectionChanged += (_, _) =>
        {
            var item = list.SelectedItem as PolicyItem;
            toggle.IsEnabled = item != null && target.CanWritePolicies;
            details.Text = item == null ? "" : ApprovalPolicyDraft.Describe(item.Rule.Policy);
        };
        toggle.Click += async (_, _) =>
        {
            if (list.SelectedItem is not PolicyItem selected) return;
            var next = selected.Rule with { Enabled = !selected.Rule.Enabled };
            var edit = new ApprovalPolicyEdit(document.Revision,
                document.Rules.Select((row, index) => selected.Index == index ? next : row).ToArray());
            await Run(async () =>
            {
                await Write(next.Enabled ? "启用审批规则" : "停用审批规则",
                    $"规则 {next.Policy.Name}\n文件 {document.Source}", "PolicyConfirm", async (fresh, ct, send) =>
                    {
                        var receipt = await source.SaveRegisteredPolicies(fresh, edit, ct, send);
                        if (receipt.Rules.Length != edit.Rules.Length || receipt.Rules[selected.Index].Enabled != next.Enabled ||
                            !receipt.Rules[selected.Index].Policy.SameFields(next.Policy))
                            throw new InvalidDataException("审批规则回执与提交不一致。");
                        return "已保存登记服务审批规则。";
                    }, async (fresh, ct) =>
                    {
                        var observed = await source.ReadRegisteredPolicies(fresh, ct);
                        return $"原服务当前策略版本 {observed.Revision} · {observed.Rules.Length} 条规则。";
                    });
                if (HasUnknown || closed) return;
                pane.Children.Clear();
                await ShowPolicies(target);
            });
        };
    }

    private sealed record PolicyItem(ApprovalPolicyRule Rule, int Index)
    {
        public override string ToString() => $"{Rule.Policy.Name} · {(Rule.Enabled ? "启用" : "停用")}";
    }
}
