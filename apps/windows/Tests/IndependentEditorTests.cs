using System;
using System.IO;
using System.Linq;
using System.Text;

namespace Agent2SSHNative;

internal static class IndependentEditorTests
{
    internal static void Verify()
    {
        static void Check(bool condition, string message)
        {
            if (!condition) throw new InvalidOperationException("Independent editor: " + message);
        }

        static void Refuses(Action run, string token)
        {
            try { run(); }
            catch (Exception ex) when (ex is IOException or InvalidDataException && ex.Message.Contains(token, StringComparison.Ordinal)) { return; }
            throw new InvalidOperationException("Independent editor: expected refusal containing " + token);
        }

        static byte[] Bytes(string text) => Encoding.UTF8.GetBytes(text);

        var raw = Bytes("\uFEFF第一行\r\nline2\nline3\rlast\n");
        var baseline = new IndependentEditorContent(raw, "same-file");
        var draft = new IndependentEditorDraft(baseline);
        Check(draft.Text == "第一行\nline2\nline3\nlast\n", "UI line ending conversion");
        Check(draft.Prepare().Bytes.SequenceEqual(raw), "BOM, mixed separators and final newline byte round-trip");
        draft.Edit("第一行\r\nLINE2\r\nline3\r\nlast\r\n");
        var changed = draft.Prepare();
        Check(draft.Dirty && changed.Bytes.SequenceEqual(Bytes("\uFEFF第一行\r\nLINE2\nline3\rlast\n")),
            "single-line edit must retain mixed separators");
        draft.Edit(draft.Text.TrimEnd('\n'));
        Check(draft.Prepare().Bytes.SequenceEqual(Bytes("\uFEFF第一行\r\nLINE2\nline3\rlast")),
            "explicit removal of final newline");
        draft.Edit("第一行\r\nline2\r\nline3\r\nlast\r\n");
        Check(!draft.Dirty && draft.Prepare().Bytes.SequenceEqual(raw), "undo restores original bytes");

        Refuses(() => IndependentEditorText.Read([0xc0, 0xaf]), "编码");
        Refuses(() => IndependentEditorText.Read([65, 0, 66]), "二进制");
        Refuses(() => IndependentEditorText.Read(new byte[IndependentSftpRead.Limit + 1]), "上限");
        Refuses(() => draft.RequireBaseline(new(raw, "replacement-file")), "外部");
        Refuses(() => draft.RequireBaseline(new(Bytes("\uFEFF另一行\r\nline2\nline3\rlast\n"), "same-file")), "外部");

        draft.Edit("new");
        var intent = draft.Prepare();
        draft.MarkUnknown(intent);
        Check(!draft.ConfirmByRead(baseline) && draft.Pending != null && draft.Dirty, "mismatching read keeps draft and uncertainty");
        Check(!draft.ConfirmByRead(new(intent.Bytes, "replacement-file")), "same contents at a replacement local file stay unknown");
        Check(draft.ConfirmByRead(intent) && draft.Pending == null && !draft.Dirty, "same-file read-back settles observed bytes");
        var receipt = new IndependentSftpWrite("/same", (ulong)intent.Bytes.Length, intent.Sha256, true, true, null);
        Check(receipt.Confirms("/same", intent.Bytes), "complete write receipt accepted");
        Check(!(receipt with { Path = "/other" }).Confirms("/same", intent.Bytes) &&
              !(receipt with { Verified = false }).Confirms("/same", intent.Bytes) &&
              !(receipt with { Replaced = false }).Confirms("/same", intent.Bytes) &&
              !(receipt with { Sha256 = baseline.Sha256 }).Confirms("/same", intent.Bytes),
              "mismatching receipts stay unconfirmed");

        if (!OperatingSystem.IsWindows()) return;
        var root = Directory.CreateTempSubdirectory("a2s-editor-test-");
        try
        {
            string file = Path.Combine(root.FullName, "note.txt");
            File.WriteAllBytes(file, Bytes("alpha"));
            var localBaseline = IndependentLocalEditor.Read(file);
            var localDraft = new IndependentEditorDraft(localBaseline);
            localDraft.Edit("gamma");
            var localIntent = localDraft.Prepare();
            int writes = 0;
            File.WriteAllBytes(file, Bytes("bravo"));
            Refuses(() => IndependentLocalEditor.Write(file, localBaseline, localIntent, () => { }, () => writes++), "外部");
            Check(writes == 0 && File.ReadAllBytes(file).SequenceEqual(Bytes("bravo")), "same-size external change must not be overwritten");
            var current = IndependentLocalEditor.Read(file);
            Refuses(() => IndependentLocalEditor.Write(file, current, localIntent,
                () => throw new IOException("invalid target"), () => writes++), "invalid target");
            Check(writes == 0, "invalid context cannot reach first write");
            IndependentLocalEditor.Write(file, current, localIntent, () => { }, () => writes++);
            Check(writes == 1 && File.ReadAllBytes(file).SequenceEqual(Bytes("gamma")) &&
                IndependentLocalEditor.Read(file).FileIdentity == current.FileIdentity,
                "local file identity and verified byte write");
            if (TryCreateLink(Path.Combine(root.FullName, "link.txt"), file))
                Refuses(() => IndependentLocalEditor.Read(Path.Combine(root.FullName, "link.txt")), "链接");
        }
        finally { root.Delete(recursive: true); }
    }

    private static bool TryCreateLink(string link, string target)
    {
        try { File.CreateSymbolicLink(link, target); return true; }
        catch (IOException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
    }
}
