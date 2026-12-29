using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using static Agent2SSHNative.RegisteredPaletteWindow;

namespace Agent2SSHNative;

internal sealed partial class RegisteredPaletteOperation
{
    private readonly RegisteredPaletteWindow window;
    private readonly DaemonClient source;
    private readonly RegisteredPaletteScope scope;
    private readonly RegisteredPaletteTool tool;
    private readonly RegisteredPaletteTarget target;
    private readonly CancellationToken lifetime;
    private Action? requireLoadingOrigin;
    private readonly ForwardRule? expectedForward;
    private readonly StackPanel fields = new() { Spacing = 8 };
    private readonly StackPanel buttons = new() { Orientation = Orientation.Horizontal, Spacing = 8 };
    private readonly TextBlock targetText = Message("Target");
    private readonly TextBlock status = Message("OperationStatus");
    private readonly TextBox output = Id(new TextBox
    {
        Header = "服务响应", IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
        FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"), MinHeight = 95
    }, "Output");
    private readonly Button clearUnknown;

    private readonly List<(Button Button, bool Mutates)> actions = [];
    private readonly Dictionary<string, Control> inputs = new(StringComparer.Ordinal);
    private readonly List<Func<CancellationToken, Task>> loading = [];
    private readonly Dictionary<string, (string Path, string Field, string? Envelope, JsonElement Row)> selected = new(StringComparer.Ordinal);
    private readonly HashSet<string> referenceHosts = new(StringComparer.Ordinal);
    private ContentDialog? dialog;
    private bool loaded, dirty, busy, sent, unknown, retired;

    internal FrameworkElement View { get; }
    internal bool Busy => busy || dialog != null;
    internal bool HasUnknown => unknown;
    internal bool HasDraft => dirty;

    internal RegisteredPaletteOperation(RegisteredPaletteWindow window, DaemonClient source,
        RegisteredPaletteScope scope, RegisteredPaletteTool tool, RegisteredPaletteTarget target, CancellationToken lifetime,
        Action? requireLoadingOrigin = null, ForwardRule? expectedForward = null)
    {
        this.window = window;
        this.source = source;
        this.scope = scope;
        this.tool = tool;
        this.target = target;
        this.lifetime = lifetime;
        this.requireLoadingOrigin = requireLoadingOrigin;
        this.expectedForward = expectedForward;
        if (target.Host != null) referenceHosts.Add(target.Host);

        targetText.Text = $"{scope.Binding.Label}\n{tool.Label} · {tool.Name}";
        status.Text = "核对目标和字段后，在此表单内继续。";
        clearUnknown = Button("已核对结果", "AcknowledgeUnknown");
        clearUnknown.Visibility = Visibility.Collapsed;
        clearUnknown.Click += async (_, _) => await Run(async ct =>
        {
            if (!await Confirm("结束结果待确认状态？", "请核对原服务上的实际结果。结束后须重新打开表单。")) return;
            unknown = false;
            retired = true;
            status.Text = "已结束待确认状态。";
        });

        var layout = new StackPanel { Spacing = 12 };
        layout.Children.Add(targetText);
        layout.Children.Add(fields);
        layout.Children.Add(buttons);
        layout.Children.Add(status);
        layout.Children.Add(clearUnknown);
        layout.Children.Add(output);
        View = new ScrollViewer { Content = layout, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        Configure();
    }

    internal async Task LoadInitial(CancellationToken ct)
    {
        foreach (var load in loading) await load(ct);
        requireLoadingOrigin = null;
        loaded = true;
        dirty = target != new RegisteredPaletteTarget();
    }

    internal void HideDialog() => dialog?.Hide();

    private TextBox Text(string key, string title, string initial = "", bool multiline = false, bool readOnly = false)
    {
        var box = Id(new TextBox
        {
            Header = title, Text = initial, AcceptsReturn = multiline, IsReadOnly = readOnly,
            TextWrapping = multiline ? TextWrapping.Wrap : TextWrapping.NoWrap, MinHeight = multiline ? 87 : 0
        }, key);
        box.TextChanged += (_, _) => { if (loaded && !busy) dirty = true; };
        inputs.Add(key, box);
        fields.Children.Add(box);
        return box;
    }

    private ComboBox Choice(string key, string title, string[] options, string? initial = null, bool fixedValue = false)
    {
        var box = Id(new ComboBox { Header = title, ItemsSource = options, MinWidth = 240,
            HorizontalAlignment = HorizontalAlignment.Stretch, IsEnabled = !fixedValue }, key);
        if (initial != null) box.SelectedItem = initial;
        box.SelectionChanged += (_, _) => { if (loaded && !busy) dirty = true; };
        inputs.Add(key, box);
        fields.Children.Add(box);
        return box;
    }

    private void Host(string key = "Host", string title = "SSH 主机")
    {
        Choice(key, title, scope.Hosts.Select(x => x.Name).ToArray(), key == "Host" ? target.Host : null,
            key == "Host" && target.Host != null);
    }

    private void Hosts()
    {
        var box = Id(new ListView
        {
            SelectionMode = ListViewSelectionMode.Multiple, ItemsSource = scope.Hosts.Select(x => x.Name).ToArray(),
            MaxHeight = 180, Header = "明确选择 SSH 主机"
        }, "Hosts");
        if (target.Host != null) box.SelectedItems.Add(target.Host);
        box.SelectionChanged += (_, _) => { if (loaded && !busy) dirty = true; };
        inputs.Add("Hosts", box);
        fields.Children.Add(box);
    }

    private string[] HostSelection()
    {
        var names = ((ListView)inputs["Hosts"]).SelectedItems.Cast<string>().ToArray();
        if (target.Host != null && !names.Contains(target.Host, StringComparer.Ordinal))
            throw new InvalidDataException($"请保留预填的目标「{target.Host}」或重新打开操作。");
        if (names.Length == 0) throw new InvalidDataException("请明确选择要操作的主机。");
        return names;
    }

    private string Value(string key) => inputs[key] switch
    {
        TextBox box => box.Text,
        ComboBox box => box.SelectedItem as string ?? "",
        _ => throw new InvalidOperationException("表单字段类型无效。")
    };

    private string Required(string key)
    {
        string value = Value(key);
        if (!string.IsNullOrWhiteSpace(value) && !value.Contains('\0')) return value;
        throw new InvalidDataException($"请填写「{Header(key)}」。");
    }

    private string Header(string key) => inputs[key] switch
    {
        TextBox box => box.Header as string ?? key,
        ComboBox box => box.Header as string ?? key,
        _ => key
    };

    private string? Optional(string key) => Value(key) is "" ? null : Value(key);
    private int Number(string key, int min, int max) => int.TryParse(Value(key), out int number) && number >= min && number <= max
        ? number : throw new InvalidDataException($"「{Header(key)}」应为 {min} 到 {max} 的整数。");

    private string FilePath(string key = "Path", bool allowRoot = true)
    {
        string path = Required(key);
        if (!RegisteredPaletteModel.AbsolutePath(path) || (!allowRoot && path.TrimEnd('/').Length == 0))
            throw new InvalidDataException($"「{Header(key)}」需要远端绝对路径。");
        return path;
    }

    private void ObjectList(string key, string title, string route, string field = "id", string? envelope = null,
        bool matchArgument = true, bool showSelected = true, string? initial = null)
    {
        string? wanted = matchArgument ? target.Object : initial;
        var choice = Choice(key, title, [], fixedValue: wanted != null);
        loading.Add(async ct =>
        {
            var records = Rows(await Read(route, ct), envelope);
            if (key == "Approval" && target.Host is { } hostFilter)
                records = records.Where(row => Field(row, "host") == hostFilter).ToArray();
            var byId = records.Where(row => Field(row, field) != "")
                .ToLookup(row => Field(row, field), StringComparer.Ordinal);
            if (byId.Any(group => group.Count() != 1))
                throw new InvalidDataException("服务返回了重复的对象标识。");
            choice.ItemsSource = byId.Select(group => group.Key).ToArray();
            if (wanted != null)
            {
                if (!byId.Contains(wanted)) throw new InvalidDataException($"当前登记服务中没有所指定的对象「{wanted}」。");
                var row = byId[wanted].Single();
                if (key == "Forward" && expectedForward != null && row.Deserialize<ForwardRule>(DaemonClient.ReviewJson) != expectedForward)
                    throw new DaemonInstanceChangedException();
                choice.SelectedItem = wanted;
                if (showSelected) Show(row);
            }
            choice.SelectionChanged += (_, _) =>
            {
                if (selected.Remove(key, out var old) && Field(old.Row, "host") is { Length: > 0 } prior)
                    referenceHosts.Remove(prior);
                if (choice.SelectedItem is string id && byId.Contains(id))
                {
                    var row = byId[id].Single();
                    Record(row);
                    if (showSelected) Show(row);
                }
            };
            if (wanted != null) Record(byId[wanted].Single());

            void Record(JsonElement row)
            {
                selected[key] = (route, field, envelope, row);
                if (Field(row, "host") is { Length: > 0 } host && scope.Hosts.Any(profile => profile.Name == host))
                    referenceHosts.Add(host);
            }
        });
    }

    private JsonElement Selected(string key) =>
        selected.TryGetValue(key, out var reference) && Field(reference.Row, reference.Field) == Required(key)
            ? reference.Row : throw new InvalidDataException($"请先选择「{Header(key)}」。");

    private async Task Recheck(CancellationToken ct, string[]? hosts = null, string? expectedObject = null)
    {
        var current = await source.BindRegisteredPalette(scope.Binding.Alias, ct, scope.Binding);
        window.Recheck(current, scope, tool, null, source);
        foreach (string host in referenceHosts.Concat(hosts ?? []).Distinct(StringComparer.Ordinal))
            window.Recheck(current, scope, tool, host, source);
        if (expectedObject != null && selected.TryGetValue(expectedObject, out var expected))
        {
            string id = Field(expected.Row, expected.Field);
            var candidates = Rows(await Read(expected.Path, ct), expected.Envelope)
                .Where(row => Field(row, expected.Field) == id).ToArray();
            if (candidates.Length != 1 || !SameObject(expectedObject, expected.Row, candidates[0]))
                throw new InvalidDataException($"登记服务中的对象「{id}」已变化，请重新打开操作。");
        }
    }

    private static bool SameObject(string key, JsonElement old, JsonElement current)
    {
        string[] identity = key switch
        {
            "Task" => ["task_id", "host", "command", "created_at"],
            "Resident" => ["id", "host", "label"],
            "Forward" => ["id", "host", "direction", "bind_host", "bind_port", "target_host", "target_port", "name", "group_id", "via"],
            "Transfer" => ["transfer_id", "host", "operation"],
            "Run" => ["run_id", "host", "playbook"],
            _ => []
        };
        return identity.Length == 0 ? old.GetRawText() == current.GetRawText()
            : identity.All(field => Member(old, field).ToString() == Member(current, field).ToString());
    }

    private void ActionButton(string title, string id, Func<CancellationToken, Task> run, bool mutation = false)
    {
        var button = Button(title, id);
        actions.Add((button, mutation));
        buttons.Children.Add(button);
        button.Click += async (_, _) => await Run(run, mutation);
    }

    private async Task Run(Func<CancellationToken, Task> action, bool mutation = false)
    {
        if (retired || Busy || (unknown && mutation)) return;
        busy = true;
        sent = false;
        UpdateActions();
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(lifetime);
            timeout.CancelAfter(TimeSpan.FromMinutes(12));
            await action(timeout.Token);
        }
        catch (Exception error)
        {
            unknown |= error is ManagementResultUnknownException || sent && error is OperationCanceledException or DaemonInstanceChangedException;
            status.Text = unknown ? "结果待确认。请从原登记服务只读核对。"
                : Failure(error);
        }
        finally
        {
            busy = false;
            UpdateActions();
        }
    }

    private void UpdateActions()
    {
        foreach (var (button, mutation) in actions) button.IsEnabled = !retired && !busy && (!mutation || !unknown);
        fields.IsHitTestVisible = !retired && !busy;
        clearUnknown.Visibility = unknown ? Visibility.Visible : Visibility.Collapsed;
        clearUnknown.IsEnabled = !busy;
        window.OperationStateChanged();
    }

    private async Task<bool> Confirm(string title, string summary)
    {
        var prompt = Id(new ContentDialog
        {
            Title = title, Content = new ScrollViewer
            {
                MaxHeight = 390,
                Content = new TextBlock { Text = scope.Binding.Label + "\n\n" + summary, TextWrapping = TextWrapping.Wrap }
            },
            XamlRoot = View.XamlRoot, PrimaryButtonText = "确认", CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close
        }, "Confirm");
        dialog = prompt;
        try { return await prompt.ShowThemedAsync() == ContentDialogResult.Primary; }
        finally { dialog = null; }
    }

    private async Task<JsonElement> Request(RegisteredPaletteCall call, CancellationToken ct)
    {
        bool opening = requireLoadingOrigin != null;
        if (requireLoadingOrigin != null) requireLoadingOrigin();
        else window.RequireBroker(source);
        return await source.RunRegisteredPalette(scope, call, ct, () =>
        {
            if (opening) window.RequireOwnerBroker(source);
            else window.RequireBroker(source);
            if (call.Mutation) sent = true;
        });
    }

    private Task<JsonElement> Read(string path, CancellationToken ct) => Request(RegisteredPaletteCall.Get(path), ct);

    private async Task Inspect(RegisteredPaletteCall call, CancellationToken ct, string[]? hosts = null, string? reference = null)
    {
        await Recheck(ct, hosts, reference);
        var result = await Request(call, ct);
        window.RequireBroker(source);
        Show(result);
        status.Text = "已读取所选登记服务。";
    }

    private void ReadAction(string path, string title = "读取", string id = "Read") =>
        ActionButton(title, id, ct => Inspect(RegisteredPaletteCall.Get(path), ct));

    private async Task Change(RegisteredPaletteCall call, string summary, CancellationToken ct,
        string[]? hosts = null, string? reference = null, Func<JsonElement, bool>? receipt = null, Func<CancellationToken, Task>? validateTarget = null)
    {
        await Recheck(ct, hosts, reference);
        if (!await Confirm(tool.Label + "？", summary)) return;
        await Recheck(ct, hosts, reference);
        if (validateTarget != null) await validateTarget(ct);
        var result = await Request(call, ct);
        Show(result);
        if (receipt != null && !receipt(result))
            throw new ManagementResultUnknownException(new InvalidDataException("服务回执与预期结果不符。"));
        if (Member(result, "outcome_unknown").ValueKind == JsonValueKind.True ||
            RowsSafe(Member(result, "results")).Any(row => Member(Member(row, "error_details"), "outcome_unknown").ValueKind == JsonValueKind.True ||
                Field(Member(row, "error"), "code") == "sftp_write_unverified"))
            throw new ManagementResultUnknownException(new InvalidDataException("服务报告了不确定的执行结果。"));
        window.RequireBroker(source);
        status.Text = "已收到所选服务的回执。";
        dirty = false;
    }

    private void Show(JsonElement result) => output.Text = result.ValueKind == JsonValueKind.Undefined
        ? "" : JsonSerializer.Serialize(result, Pretty);
    private static readonly JsonSerializerOptions Pretty = new() { WriteIndented = true,
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    private static JsonElement Member(JsonElement row, string key) => row.ValueKind == JsonValueKind.Object &&
        row.TryGetProperty(key, out var member) ? member : default;
    private static string Field(JsonElement row, string key) =>
        Member(row, key).ValueKind is JsonValueKind.Null or JsonValueKind.Undefined ? "" : Member(row, key).ToString();
    private static JsonElement[] Rows(JsonElement input, string? envelope = null)
    {
        var rows = envelope == null ? input : Member(input, envelope);
        if (rows.ValueKind != JsonValueKind.Array) throw new InvalidDataException("服务未返回所请求的对象列表。");
        return rows.EnumerateArray().ToArray();
    }
    private static JsonElement[] RowsSafe(JsonElement input) =>
        input.ValueKind == JsonValueKind.Array ? input.EnumerateArray().ToArray() : [];

    private static string Part(string value) => value is "." or ".."
        ? throw new InvalidDataException("对象名称无效。") : Uri.EscapeDataString(value);
    private static string Query(params (string Key, string? Value)[] fields)
    {
        var encoded = fields.Where(item => !string.IsNullOrEmpty(item.Value))
            .Select(item => $"{Part(item.Key)}={Uri.EscapeDataString(item.Value!)}").ToArray();
        return encoded.Length == 0 ? "" : "?" + string.Join("&", encoded);
    }

    private object Route(string host) => DaemonClient.PublicConnectionRoute(scope.Route(host));
    private object[] Routes(IEnumerable<string> hosts) => hosts.Select(Route).ToArray();

    private static JsonElement Json(string value, JsonValueKind kind)
    {
        using var doc = JsonDocument.Parse(value);
        if (doc.RootElement.ValueKind != kind) throw new InvalidDataException("输入的 JSON 类型与字段要求不符。");
        return doc.RootElement.Clone();
    }

    private void Configure()
    {
        if (ConfigureExecution() || ConfigureFiles() || ConfigureAutomation() || ConfigureSettings()) return;
        throw new InvalidOperationException($"登记服务操作缺少表单：{tool.Name}");
    }
}
