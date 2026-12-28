using System;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    internal async void GenerateKey(object sender, RoutedEventArgs e)
    {
        await RunManagement(async (source, ct) =>
        {
            var algorithm = await source.DefaultKey(ct);
            var choice = SelectField("KeyAlgorithm", "类型",
                [new("ed25519", "Ed25519"), new("rsa", "RSA")], algorithm.Algorithm);
            var name = Field("KeyName", "密钥名称");
            var comment = Field("KeyComment", "注释");
            await EditDialog("生成 SSH 密钥", "生成", Form(name, choice, comment), async () =>
            {
                if (Selected(choice) is not { } selected) throw new ArgumentException("请选择密钥类型");
                var key = await source.GenerateKey(Required(name), selected, Optional(comment), ct);
                ManagementStatus.Text = $"已生成 {key.Name}";
            }, ct);
        });
    }

    internal async void ImportKey(object sender, RoutedEventArgs e)
    {
        await RunManagement(async (source, ct) =>
        {
            var (path, input) = PathField("KeyImportPath", "私钥源文件");
            var name = Field("KeyImportName", "受管名称（默认用文件名）");
            await EditDialog("导入受管密钥副本", "导入", Form(path, name), async () =>
            {
                var key = await source.ImportKey(Required(input), Optional(name), ct);
                ManagementStatus.Text = $"已导入 {key.Name}";
            }, ct);
        });
    }

    internal async void DeleteKey(object sender, RoutedEventArgs e)
    {
        if (KeyList.SelectedItem is not ManagedKey key) return;
        await RunManagement(async (source, ct) =>
        {
            var current = (await source.Keys(ct)).Where(item => item.Name == key.Name).Take(2).ToArray();
            if (current is not [var confirmed] || !key.SameInventoryEntry(confirmed))
                throw new InvalidOperationException("受管密钥已变化，请刷新后重新选择。");
            var hosts = HostsReferencingKey(confirmed);
            if (hosts.Length > 0) throw new InvalidOperationException($"请先解除密钥引用 · {string.Join("、", hosts)}");
            await ConfirmManagement($"删除受管密钥 {key.Name}？", "删除",
                $"将删除受管私钥和同名公钥。\n{key.PrivatePath}\n{key.PublicPath}",
                async () =>
                {
                    await source.DeleteKey(key.Name, ct);
                    ManagementStatus.Text = $"已删除 {key.Name}";
                }, ct);
        });
    }

    internal async void CreateGroup(object sender, RoutedEventArgs e) =>
        await RunManagement((source, ct) => GroupForm(source, null, ct));

    internal async void EditGroup(object sender, RoutedEventArgs e)
    {
        if (GroupList.SelectedItem is HostGroup group)
            await RunManagement((source, ct) => GroupForm(source, group, ct));
    }

    private async Task GroupForm(DaemonClient source, HostGroup? group, CancellationToken ct)
    {
        var name = Field("GroupName", "名称", group?.Name);
        var color = Field("GroupColor", "颜色（#RRGGBB）", group?.Color ?? "#4A6CF7");
        var order = Field("GroupSortOrder", "排序", (group?.SortOrder ?? 0).ToString(CultureInfo.InvariantCulture));
        string id = group?.Id ?? Guid.NewGuid().ToString("N");
        await EditDialog(group == null ? "新增主机分组" : "编辑主机分组", "保存", Form(name, color, order), async () =>
        {
            string value = Required(color);
            if (value.Length != 7 || value[0] != '#' || !value.Skip(1).All(Uri.IsHexDigit))
                throw new ArgumentException("请输入 #RRGGBB 格式颜色");
            if (!int.TryParse(order.Text, NumberStyles.Integer, CultureInfo.InvariantCulture, out int position))
                throw new ArgumentException("排序须为整数");
            var result = await source.SaveGroup(new(id, Required(name), value, position), ct);
            ManagementStatus.Text = $"已保存分组 {result.Name}";
        }, ct);
    }

    internal async void DeleteGroup(object sender, RoutedEventArgs e)
    {
        if (GroupList.SelectedItem is not HostGroup group || group.Id == "default") return;
        await RunManagement(async (source, ct) =>
        {
            var affected = inventory?.Hosts.Where(host => host.Group == group.Id).Select(host => host.Name).ToArray() ?? [];
            await ConfirmManagement($"删除分组 {group.Name}？", "删除",
                $"分组成员会移入默认分组。\n{References(affected)}", async () =>
                {
                    await source.DeleteGroup(group.Id, ct);
                    ManagementStatus.Text = $"已删除分组 {group.Name}";
                }, ct);
        });
    }

    internal async void CreateProxy(object sender, RoutedEventArgs e) =>
        await RunManagement((source, ct) => ProxyForm(source, null, ct));

    internal async void EditProxy(object sender, RoutedEventArgs e)
    {
        if (ProxyList.SelectedItem is HostProxy proxy)
            await RunManagement((source, ct) => ProxyForm(source, proxy, ct));
    }

    private async Task ProxyForm(DaemonClient source, HostProxy? proxy, CancellationToken ct)
    {
        var name = Field("ProxyName", "名称", proxy?.Name);
        var protocol = SelectField("ProxyProtocol", "协议",
            [new("http", "HTTP CONNECT"), new("socks5", "SOCKS5")], proxy?.Protocol ?? "http");
        var host = Field("ProxyHost", "代理地址", proxy?.Host);
        var port = Field("ProxyPort", "端口", proxy?.Port.ToString());
        var user = Field("ProxyUsername", "用户名", proxy?.Username);
        var password = new SecretChange("ProxyPassword", "代理密码");
        var id = proxy?.Id ?? Guid.NewGuid().ToString("N");
        try
        {
            await EditDialog(proxy == null ? "新增代理" : "编辑代理", "保存", Form(name, protocol, host, port, user, password.View),
                async () =>
                {
                    string? replacement = password.Read();
                    if (password.Changed) await RequireUnlocked(source, ct);
                    var saved = await source.SaveProxy(new(id, Required(name), Selected(protocol) ?? "http",
                        Required(host), Port(port), Optional(user)), replacement, ct);
                    password.Clear();
                    ManagementStatus.Text = $"已保存代理 {saved.Name}";
                }, ct);
        }
        finally { password.Clear(); }
    }

    internal async void DeleteProxy(object sender, RoutedEventArgs e)
    {
        if (ProxyList.SelectedItem is not HostProxy proxy) return;
        await RunManagement(async (source, ct) =>
        {
            var affected = inventory?.Hosts.Where(host => host.ProxyId == proxy.Id).Select(host => host.Name).ToArray() ?? [];
            await ConfirmManagement($"删除代理 {proxy.Name}？", "删除", $"受影响的主机将保留失效代理引用，须重新选择代理才能连接。\n{References(affected)}",
                async () =>
                {
                    await source.DeleteProxy(proxy.Id, ct);
                    ManagementStatus.Text = $"已删除代理 {proxy.Name}";
                }, ct);
        });
    }

    internal async void ImportOpenSshTrust(object sender, RoutedEventArgs e)
    {
        await RunManagement(async (source, ct) =>
        {
            var (path, input) = PathField("TrustImportPath", "OpenSSH known_hosts 文件");
            string? selected = null;
            TrustImport? preview = null;
            await EditDialog("预览 OpenSSH 信任导入", "预览",
                Form(new TextBlock { Text = "留空使用用户目录下的 .ssh/known_hosts。", TextWrapping = TextWrapping.Wrap }, path),
                async () =>
                {
                    selected = Optional(input);
                    preview = await source.ImportTrust(selected, true, ct);
                }, ct);
            if (preview == null) return;
            await ConfirmManagement("确认导入 SSH 信任", "导入", ImportSummary(preview), async () =>
            {
                var imported = await source.ImportTrust(selected, false, ct);
                ManagementStatus.Text = ImportSummary(imported);
            }, ct);
        }, refresh: false);
    }

    private static string ImportSummary(TrustImport value) =>
        $"新增 {value.Imported} 条 · 跳过 {value.Skipped} 条 · 冲突 {value.Conflicts} 条";

    internal async void ForgetOpenSshTrust(object sender, RoutedEventArgs e) =>
        await ReviewSystemTrust(null, client);

    private async Task ReviewSystemTrust(HostEntry? selected, DaemonClient? original)
    {
        if (original == null || !original.Endpoint.IsLoopback || original != client ||
            !Supports("known-hosts.system-forget") || !MayOpenServiceTools) return;
        await RunManagement(async (source, ct) =>
        {
            async Task CheckProfile()
            {
                if (source != original || source != client) throw new DaemonInstanceChangedException();
                if (selected == null) return;
                var entry = (await source.Hosts(ct)).SingleOrDefault(item => item.Name == selected.Name);
                if (entry == null || entry.ChangesConnection(selected) || source != client)
                    throw new InvalidOperationException("主机地址或连接信息已变化，请重新选择。");
            }
            await CheckProfile();
            var host = Field("TrustForgetHost", "主机地址", selected?.Host);
            var port = Field("TrustForgetPort", "端口", (selected?.Port ?? 22).ToString(CultureInfo.InvariantCulture));
            string path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".ssh", "known_hosts");
            SystemTrust? preview = null;
            await EditDialog("预览移除 OpenSSH 记录", "预览",
                Form(new TextBlock { Text = path, TextWrapping = TextWrapping.Wrap }, host, port),
                async () =>
                {
                    await CheckProfile();
                    preview = await source.ForgetSystemTrust(Required(host), Port(port), path, null, ct);
                }, ct);
            if (preview == null) return;
            string summary = $"{preview.HostName}:{preview.Port}\n匹配 {preview.Matching} 条\n" +
                $"文件 · {preview.Path}\n备份 · {preview.BackupPath}";
            if (preview.Matching == 0)
            {
                ManagementStatus.Text = "没有匹配的 OpenSSH 记录";
                return;
            }
            await ConfirmManagement("移除这些 OpenSSH 记录？", "移除", summary, async () =>
            {
                await CheckProfile();
                var result = await source.ForgetSystemTrust(preview.HostName, preview.Port, preview.Path, preview.Revision, ct);
                ManagementStatus.Text = $"已移除 {result.Removed} 条 · 备份 {result.BackupPath}";
            }, ct);
        }, refresh: false);
    }
}
