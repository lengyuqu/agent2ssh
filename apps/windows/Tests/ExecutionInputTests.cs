using System;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Agent2SSHNative;

internal static class ExecutionInputTests
{
    internal static void Verify()
    {
        VerifyOutputLimit();
        VerifyJsonLimit();
        VerifyStdinFile();
        Console.WriteLine("execution stdin and output limit models passed");
    }

    private static void VerifyOutputLimit()
    {
        Check(ExecutionInput.TryParseOutputLimit(" ", ExecutionOutputUnit.Bytes, out var defaultLimit) && defaultLimit == null,
            "blank output limit keeps the daemon default");
        Check(ExecutionInput.TryParseOutputLimit(" 17 ", ExecutionOutputUnit.Bytes, out var bytes) && bytes == 17,
            "exact non-MiB byte counts are supported");
        Check(ExecutionInput.TryParseOutputLimit("4096", ExecutionOutputUnit.Mebibytes, out var bound) && bound == 4_294_967_296,
            "the macOS upper bound fits the Windows request type");
        foreach (string invalid in new[] { "0", "-7", "1.5", "+8", "4097", "9223372036854775808" })
            Check(!ExecutionInput.TryParseOutputLimit(invalid, ExecutionOutputUnit.Mebibytes, out _), $"invalid MiB value {invalid}");
        Check(!ExecutionInput.TryParseOutputLimit("4294967297", ExecutionOutputUnit.Bytes, out _), "byte bound is enforced");
        Check(ExecutionInput.TryFormatOutputLimit(bound, ExecutionOutputUnit.Mebibytes, out var mib) && mib == "4096",
            "unit conversion preserves a representable value");
        Check(!ExecutionInput.TryFormatOutputLimit(17, ExecutionOutputUnit.Mebibytes, out _),
            "unit conversion refuses a noninteger MiB value");
    }

    private static void VerifyJsonLimit()
    {
        var wire = new JsonSerializerOptions(JsonSerializerDefaults.Web)
        {
            PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
        };
        int baseLength = JsonSerializer.SerializeToUtf8Bytes(new InputBody("", 17), wire).Length;
        int asciiCapacity = ExecutionInput.RequestBodyLimit - baseLength;
        Check(ExecutionInput.RequestFits(new InputBody(new string('a', asciiCapacity), 17), wire),
            "JSON body exactly at 2 MiB is accepted");
        Check(!ExecutionInput.RequestFits(new InputBody(new string('a', asciiCapacity + 1), 17), wire),
            "one extra serialized byte causes rejection");
        Check(!ExecutionInput.RequestFits(new InputBody(new string('\u0001', asciiCapacity / 2), 17), wire),
            "JSON escape expansion counts against the body limit");
        string omitted = JsonSerializer.Serialize(new InputBody(null, null), wire);
        string empty = JsonSerializer.Serialize(new InputBody("", null), wire);
        Check(omitted == "{}" && empty == "{\"stdin\":\"\"}", "empty stdin differs from omitted stdin on the wire");
    }

    private static void VerifyStdinFile()
    {
        var dir = Directory.CreateTempSubdirectory("a2s-exec-input-tests-");
        try
        {
            var utf8 = new UTF8Encoding(false, true);
            string path = Path.Combine(dir.FullName, "stdin.txt");
            string text = "\uFEFF" + new string('a', 4092) + "😀\r\n输入\r\n";
            byte[] bytes = utf8.GetBytes(text);
            File.WriteAllBytes(path, bytes);
            var file = ExecutionStdinFile.Load(path);
            Check(file.Text == text && file.ByteCount == bytes.Length, "UTF-8 BOM, newline and emoji round-trip");
            Check(file.PreviewIsPartial && utf8.GetByteCount(file.Preview) == 4095 && !file.Preview.Contains('\uFFFD'),
                "preview stops before a scalar crossing the 4096 byte limit");
            Check(file.IsCurrent(), "unchanged selected file remains valid");
            File.Move(path, Path.Combine(dir.FullName, "old.txt"));
            File.WriteAllBytes(path, bytes);
            Check(!file.IsCurrent(), "replacement is detected even when its bytes match");

            File.WriteAllBytes(path, []);
            var empty = ExecutionStdinFile.Load(path);
            Check(empty.Text == "" && empty.ByteCount == 0 && !empty.PreviewIsPartial, "an empty file remains an input");
            File.Delete(path);
            Check(!empty.IsCurrent(), "deleted file is detected");
            File.WriteAllBytes(path, [0xC3, 0x28]);
            RejectFile(path, "UTF-8");
            RejectFile(dir.FullName, "普通文件");
            using (var large = File.Create(path)) large.SetLength(ExecutionInput.RequestBodyLimit + 1L);
            RejectFile(path, "2 MiB");
        }
        finally
        {
            foreach (string file in Directory.EnumerateFiles(dir.FullName)) File.Delete(file);
            dir.Delete();
        }
    }

    private static void RejectFile(string path, string reason)
    {
        try { ExecutionStdinFile.Load(path); }
        catch (InvalidDataException error) when (error.Message.Contains(reason, StringComparison.Ordinal)) { return; }
        throw new Exception($"execution input accepted invalid file: {reason}");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new Exception("execution input: " + message);
    }

    private sealed record InputBody(string? Stdin, long? MaxOutputBytes);
}
