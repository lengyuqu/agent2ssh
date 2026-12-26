using System.Text.Json;

namespace Agent2SSHNative;

internal static class AdvancedSftpTests
{
    internal static void Verify()
    {
        Check(AdvancedSftpModel.ParseMode("640") == 416 && AdvancedSftpModel.ParseMode("0777") == 511 &&
            AdvancedSftpModel.ParseMode("000") == 0 && AdvancedSftpModel.ParseMode("7777") == 4095 &&
            AdvancedSftpModel.ModeText(416) == "0640", "octal range and display");
        foreach (string text in new[] { "", "64", "06408", "0648", " 640", "６４０", "-640", "0o640" })
            Check(AdvancedSftpModel.ParseMode(text) == null, $"invalid octal {text}");
        Check(AdvancedSftpModel.ValidPattern(" with space *.txt") && AdvancedSftpModel.ValidPattern(new string('中', 85)) &&
            !AdvancedSftpModel.ValidPattern(new string('中', 86)) && !AdvancedSftpModel.ValidPattern("sub/*.txt") &&
            !AdvancedSftpModel.ValidPattern(" "), "glob uses daemon UTF-8 length and preserves spaces");

        // Round-trip the actual daemon response field names and numeric modes.
        var reply = JsonSerializer.Deserialize<AdvancedSftpStatReply>("""
            {"entries":[{"metadata":{"path":"/tmp/with space 中文.txt","name":"with space 中文.txt",
            "file_type":"file","mode":416,"permissions":"-rw-r-----"},
            "target":{"path":"/tmp/with space 中文.txt","canonical_path":"/actual/with space 中文.txt",
            "file_type":"file","mode":416,"size":5,"uid":1000,"gid":1001,"modified_unix":10}}]}
            """, DaemonClient.ReviewJson)!;
        string path = "/tmp/with space 中文.txt";
        var stats = AdvancedSftpModel.MatchStat(reply, [path]);
        var target = stats[0].Target!;
        Check(AdvancedSftpModel.Locate(stats[0].Metadata) == ("/tmp", "with space 中文.txt") &&
            AdvancedSftpModel.Locate(stats[0].Metadata with { Name = "../../other" }) == null &&
            AdvancedSftpModel.Locate(stats[0].Metadata with { Path = "/elsewhere/other" }) == null,
            "result location binds the exact POSIX name and path");
        Check(JsonSerializer.Serialize(target, DaemonClient.ReviewJson).Contains("\"modified_unix\":10"),
            "the prepare fingerprint preserves metadata");
        Check(AdvancedSftpModel.Targets([stats[0] with { Target = null }]) == null &&
            AdvancedSftpModel.Targets([stats[0], stats[0]]) == null &&
            AdvancedSftpModel.Targets([stats[0] with { Target = target with { CanonicalPath = "/" } }]) == null,
            "no writes to links, duplicate canonical targets or root");

        var binding = new FileTransferBinding(1, Guid.NewGuid(), "original", "daemon", 10);
        var scope = new AdvancedSftpScope(binding, 3, "/tmp", 7, [path]);
        Check(scope.Matches(binding, 3, "/tmp", 7, [path]) &&
            !scope.Matches(binding with { PaneId = 2 }, 3, "/tmp", 7, [path]) &&
            !scope.Matches(binding with { TerminalId = Guid.NewGuid() }, 3, "/tmp", 7, [path]) &&
            !scope.Matches(binding with { DaemonPid = 11 }, 3, "/tmp", 7, [path]) &&
            !scope.Matches(binding, 4, "/tmp", 7, [path]) &&
            !scope.Matches(binding, 3, "/tmp", 8, [path]) &&
            !scope.Matches(binding, 3, "/tmp", 7, ["/tmp/other"]), "frozen pane, terminal, instance, directory and selection");

        var draft = new AdvancedSftpModeDraft();
        draft.Load(stats);
        Check(!draft.CanPreview("0640"), "unchanged mode cannot be submitted");
        draft.Stage("0600");
        draft.CancelPreview();
        Check(draft.Take() == null, "mode edit invalidates preview");
        draft.Stage("0600");
        var plan = draft.Take();
        Check(plan is { Mode: 384 } && plan.Targets.SequenceEqual([target]) &&
            draft.Take() == null && !draft.CanPreview("0600"), "a preview is consumed once until a fresh stat");

        var result = new AdvancedSftpCommitItem(path, stats[0].Metadata with { Path = target.CanonicalPath, Mode = 384 }, true, null);
        Check(AdvancedSftpModel.Verify(new([result]), [target], 384)[0].Verified &&
            !AdvancedSftpModel.Verify(new([result with { Path = "/other" }]), [target], 384)[0].Verified &&
            !AdvancedSftpModel.Verify(new([result with { Metadata = result.Metadata! with { Mode = 416 } }]), [target], 384)[0].Verified &&
            !AdvancedSftpModel.Verify(new([result with { Metadata = result.Metadata! with { Path = path } }]), [target], 384)[0].Verified,
            "receipt identity, canonical path and actual permissions must match");
        var second = target with { Path = "/tmp/second", CanonicalPath = "/actual/second" };
        var partial = AdvancedSftpModel.Verify(new([result]), [target, second], 384);
        Check(partial is [{ Verified: true }, { Verified: false, Path: "/tmp/second" }], "partial receipt keeps the missing path visible");
        Console.WriteLine("PASS advanced terminal SFTP scope, mode plan, paths and per-item verification");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Advanced terminal SFTP: {message}");
    }
}
