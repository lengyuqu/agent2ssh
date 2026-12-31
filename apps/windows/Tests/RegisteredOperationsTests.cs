using System;
using System.IO;
using System.Linq;
using System.Text.Json;

namespace Agent2SSHNative;

internal static class RegisteredOperationsTests
{
    internal static void Verify()
    {
        var catalog = RegisteredPaletteModel.Tools;
        Check(catalog.Length == 104 && catalog.Select(tool => tool.Name).Distinct(StringComparer.Ordinal).Count() == 104 &&
            catalog.Select(tool => tool.Name).ToHashSet(StringComparer.Ordinal).SetEquals(CommandPaletteModel.ToolNames),
            "all 104 unique tool names match the local palette");
        Check(catalog.Where(tool => tool.Surface == RegisteredPaletteSurface.Protocol).Select(tool => tool.Name)
            .SequenceEqual(["ssh_load_tools", "ssh_events_subscribe"]), "two protocol descriptions");

        Check(RegisteredPaletteModel.OperationTarget("ssh_exec", """{"host":"stage host"}""") is
            { Host: "stage host", Command: null }, "cross-window exec only selects the exact host");
        Check(RegisteredPaletteModel.OperationTarget("ssh_exec", """{"host":"stage host","command":"printf test\n"}""").Command
            == "printf test\n", "a supplied draft preserves command whitespace");
        Check(RegisteredPaletteModel.OperationTarget("ssh_audit", "{}") == new RegisteredPaletteTarget() &&
            RegisteredPaletteModel.OperationTarget("ssh_approval_list", "{}") == new RegisteredPaletteTarget(),
            "default audit and approval list forms");
        string id = Guid.NewGuid().ToString("D");
        Check(RegisteredPaletteModel.OperationTarget("ssh_forward_control", JsonSerializer.Serialize(new { id })).Object == id,
            "full tunnel UUID is retained");
        Refused(() => RegisteredPaletteModel.OperationTarget("ssh_exec", "{}"));
        Refused(() => RegisteredPaletteModel.OperationTarget("ssh_exec", """{"host":"a","host":"b"}"""));
        Refused(() => RegisteredPaletteModel.OperationTarget("ssh_exec", """{"host":"a","force":"true"}"""));
        Refused(() => RegisteredPaletteModel.OperationTarget("ssh_approval_list", """{"id":"not-an-id"}"""));
        Refused(() => RegisteredPaletteModel.OperationTarget("ssh_forward_control", """{"id":"not-an-id"}"""));
        Refused(() => RegisteredPaletteModel.OperationTarget("ssh_audit", "[]"));

        var upload = RegisteredFilesPrefill.Parse("ssh_sftp_upload", """{"host":"stage host","path":"/tmp/Case name"}""");
        var download = RegisteredFilesPrefill.Parse("ssh_sftp_download", """{"host":"stage host","path":"/tmp/Case name"}""");
        var exact = new TerminalFileEntry("Case name", "regular", 4, null);
        var substitute = exact with { Name = "case name" };
        Check(upload.AllowsTransfer(true, "/tmp", [exact]) && download.AllowsTransfer(false, "/tmp", [exact]),
            "named paths accept the exact file in the appropriate direction");
        Check(!upload.AllowsTransfer(true, "/home", [exact]) && !download.AllowsTransfer(false, "/tmp", [substitute]) &&
            !upload.AllowsTransfer(false, "/tmp", [exact]) && !upload.AllowsTransfer(true, "/tmp", [exact, substitute]),
            "named paths refuse substitution, case changes, opposite direction and extra items");
    }

    private static void Refused(Action action)
    {
        try { action(); }
        catch (Exception error) when (error is InvalidDataException or JsonException) { return; }
        throw new InvalidOperationException("Expected the registered operation to be refused.");
    }

    private static void Check(bool condition, string label)
    {
        if (!condition) throw new InvalidOperationException("Registered operations: " + label);
    }
}
