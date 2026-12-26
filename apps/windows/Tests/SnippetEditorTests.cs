using System.Text.Json;
using Agent2SSHNative;

internal static class SnippetEditorTests
{
    internal static void Verify()
    {
        VerifyParameterPayload();
        VerifyRowErrors();
        VerifyOneShotPreview();
        Console.WriteLine("Snippet editor: parameter payload, row validation and one-shot preview OK");
    }

    private static void VerifyParameterPayload()
    {
        const string notes = "  中文 | 说明\r\n第二行\n ";
        const string defaultValue = "  第一行|值\n第二行 ";
        var parameters = new SnippetParameter[]
        {
            new("空 默认", Description: "", Default: "", Required: true),
            new("缺省|参数", Description: null, Default: null),
            new("中文", Description: notes, Default: defaultValue)
        };
        var original = new Snippet("旧定义", "echo {{中文}}", null) { Params = parameters, Favorite = false };
        var reordered = new[] { parameters[2], parameters[0], parameters[1] };
        var edited = original with { Params = SnippetModel.ParametersForSave(original, reordered) };
        var payload = JsonSerializer.Serialize(edited, DaemonClient.ReviewJson);
        var restored = JsonSerializer.Deserialize<Snippet>(payload, DaemonClient.ReviewJson);
        Check(restored?.Params?.SequenceEqual(reordered) == true && restored.Favorite == false, "special values and row order survive JSON round trip");
        Check(SnippetModel.EditedText(notes, notes.ReplaceLineEndings("\r"), notes.ReplaceLineEndings("\r")) == notes,
            "an untouched field retains its original newline spelling");
        Check(SnippetModel.EditedText(null, "", "") == null && SnippetModel.EditedText("", "", "") == "",
            "absent and empty values stay distinct");
        Check(SnippetModel.EditedText(null, "", "  一|二\r三  ") == "  一|二\n三  ", "new field keeps spaces and line breaks");
        Check(SnippetModel.ParametersForSave(original, []) is { Length: 0 }, "clearing definitions sends an explicit empty list");
        Check(SnippetModel.ParametersForSave(original with { Params = null }, []) == null, "legacy definition can still omit params");
        var clear = JsonSerializer.Serialize(edited with { Params = SnippetModel.ParametersForSave(original, []) }, DaemonClient.ReviewJson);
        using var clearDoc = JsonDocument.Parse(clear);
        Check(clearDoc.RootElement.GetProperty("params").GetArrayLength() == 0, "clear payload reaches daemon as []");
        Check(SnippetModel.RequiredMissing(edited, new Dictionary<string, string>()) == null, "empty default satisfies required parameter");
    }

    private static void VerifyRowErrors()
    {
        SnippetParameter[] rows = [new("重复"), new(""), new("重复"), new("空格 "), new("x}}"), new("合法 | 名称", Default: "", Required: true)];
        var errors = SnippetModel.ParameterErrors(rows);
        Check(errors.Length == rows.Length && errors.Take(5).All(error => error != null) && errors[5] == null,
            "blank, padded, duplicate and unaddressable names have row-local errors");
    }

    private static void VerifyOneShotPreview()
    {
        var definition = new Snippet("name", "echo {{a}}", null);
        var route = SharedHostRoute.Create("host", [new HostEntry("host", "127.0.0.1", "user", 22)], [])!;
        var parameters = new Dictionary<string, string> { ["a"] = "one\u001fb\u001dtwo" };
        var input = new SnippetRunInput("host", parameters, false);
        parameters["a"] = "changed";
        var preview = new SnippetPreviewState();
        preview.Bind(new(input, route, definition));
        Check(preview.Take(new("host", parameters, false)) == null, "changing values blocks submission");
        Check(preview.Take(new("other", input.Parameters, false)) == null, "changing target blocks submission");
        Check(preview.Take(new("host", input.Parameters, true)) == null, "changing force blocks submission");
        Check(preview.Take(new("host", new Dictionary<string, string> { ["a"] = "one", ["b"] = "two" }, false)) == null,
            "control characters cannot create an equivalent binding");
        Check(preview.Take(input) is { Route.Host.Name: "host", Definition.Name: "name" }, "dispatch uses the frozen host and definition");
        Check(preview.Take(input) == null, "the same preview can only be submitted once");
        preview.Bind(new(input, route, definition));
        preview.Clear();
        Check(preview.Take(input) == null, "invalidation also consumes unused previews");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException("Snippet editor: " + message);
    }
}
