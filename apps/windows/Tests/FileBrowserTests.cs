using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;

namespace Agent2SSHNative;

internal static class FileBrowserTests
{
    internal static void Verify()
    {
        LocalShellFiles();
        LocalDirectoryReports();
        SortAndSelection();
        FrozenDrag();
        PreviewSyntaxAndCopy();
        PreviewSearch();
        Console.WriteLine("PASS file browser sorting, selection, drag binding and read-only preview syntax");
    }

    private static void LocalShellFiles()
    {
        Check(FilePanelLayout.Browsers(true, false, true, true) == (true, false, false, false) &&
            FilePanelLayout.Browsers(true, false, false, false) == (true, false, false, false), "shell starts local only");
        Check(FilePanelLayout.Browsers(true, true, false, false) == (true, false, true, false) &&
            FilePanelLayout.Browsers(true, true, true, true) == (false, false, true, true) &&
            FilePanelLayout.Browsers(true, true, true, false) == (true, false, false, true), "peer split and narrow switch");
        Check(FilePanelLayout.Browsers(false, false, false, false) == (true, true, false, false) &&
            FilePanelLayout.Browsers(false, false, true, true) == (false, true, false, true), "SSH layout preserved");
        var root = Directory.CreateTempSubdirectory("a2s-w3-");
        try
        {
            var first = new TerminalFileWorkspace();
            var second = new TerminalFileWorkspace();
            string folder = WindowsTerminalFiles.Join(false, root.FullName, "中文 空格");
            WindowsTerminalFiles.Change(new("mkdir", folder));
            string path = Path.Combine(folder, "hello.txt");
            File.WriteAllText(path, "first");
            var browser = first.Local;
            browser.SetListing(WindowsTerminalFiles.List(root.FullName), false);
            browser.SetListing(WindowsTerminalFiles.List(folder), false);
            Check(browser.Settled && browser.BackPath == root.FullName && browser.ListingRevision == 2, "confirmed history");
            var file = browser.Entries.Single();
            browser.ChangeSelection([], [file]);
            long selected = browser.SelectionRevision;
            browser.ChangeSelection([file], []);
            browser.ChangeSelection([], [file]);
            Check(browser.SelectionRevision > selected && browser.Selection.SetEquals(["hello.txt"]), "selection change and restore");
            var data = IndependentLocalEditor.Read(path, file);
            var replacement = new IndependentEditorContent("第二版"u8.ToArray());
            IndependentLocalEditor.Write(path, data, replacement, () => { }, () => { });
            Check(File.ReadAllText(path) == "第二版", "local edit on real file");
            string missing = Path.Combine(folder, "missing");
            browser.SetDraft(missing);
            try { browser.SetListing(WindowsTerminalFiles.List(missing), false); }
            catch (DirectoryNotFoundException ex) { browser.Error = ex.Message; }
            Check(!browser.Settled && browser.Path == folder && browser.BackPath == folder &&
                browser.Selection.Contains(file.Name) && browser.ListingRevision == 2, "failed listing does not overwrite the original");
            browser.SetListing(WindowsTerminalFiles.List(folder), false, goingBack: true);
            Check(browser.Settled && browser.BackPath == root.FullName, "discard failed draft before consuming history");
            browser.SetListing(WindowsTerminalFiles.List(root.FullName), false, goingBack: true);
            Check(browser.Settled && browser.BackPath == null && browser.Selection.Count == 0, "back consumes one confirmed location");
            Check(!first.Remote.HasListing && !second.Local.HasListing && second.Local.Selection.Count == 0, "no attachment or shared local state");
            File.Delete(path);
            WindowsTerminalFiles.Change(new("remove", folder, Directory: true));
            Check(!Directory.Exists(folder), "local directory removal");
        }
        finally { root.Delete(true); }
    }

    private static void LocalDirectoryReports()
    {
        using var vt = new VtSession(80, 24);
        string? Report(string hint, string shell = "pwsh.exe")
        {
            var bytes = System.Text.Encoding.UTF8.GetBytes("\x1b]7;" + hint + "\a");
            vt.Feed(bytes.AsSpan(0, 5));
            vt.Feed(bytes.AsSpan(5));
            Check(vt.WorkingDirectory() == hint, "Ghostty must preserve the original report including authority");
            return WindowsTerminalFiles.LocalShellDirectory(shell, vt.WorkingDirectory());
        }
        Check(Report("file:///C:/Dev%20Shell") == @"C:\Dev Shell" &&
            Report("file://localhost/D:/项目/%2520") == @"D:\项目\%20" &&
            Report($"file://{Environment.MachineName}/C:/本机") == @"C:\本机" &&
            Report(@"C:\plain", "cmd.exe") == @"C:\plain", "native reports use only local absolute drives, decoded once");
        foreach (var invalid in new[] { "file://foreign.invalid/C:/foreign", "file://user@localhost/C:/x",
            "file:///C:/x?query", "file:///C:/x#fragment", @"\\server\share", "file:///mnt/c/root",
            "/c/root", "C:relative", "file:///C:/%00", "file:///C:/nested:drive" })
            Check(Report(invalid) == null, $"reject ambiguous directory {invalid}");
        foreach (var shell in new[] { "wsl.exe", "bash.exe", "git-bash.exe", "unknown" })
            Check(Report("file:///C:/might-not-be-local", shell) == null, $"unconfirmed path space {shell}");
        Console.WriteLine("PASS W3 local Shell files: real edit, history, isolation, peer layout and Ghostty OSC 7 origin");
    }

    private static void SortAndSelection()
    {
        var files = new TerminalFileWorkspace();
        var browser = files.Remote;
        var two = new TerminalFileEntry("file2", "regular", 10, 20);
        var ten = new TerminalFileEntry("file10", "regular", 2, 10);
        var unknown = new TerminalFileEntry("other", "regular", null, null);
        var folder = new TerminalFileEntry("folder", "directory", null, null);
        var accent = new TerminalFileEntry("é", "regular", 10, 20);
        var decomposed = accent with { Name = "e\u0301" };
        browser.SetListing(new("/remote", [unknown, ten, folder, two, accent, decomposed]), false);
        Check(browser.Visible("file", false).SequenceEqual([two, ten]), "numeric name order");
        browser.ChangeSelection([], [ten, accent, decomposed]);
        browser.Sort = browser.Sort.Toggle(FileSortKey.Size);
        var smallFirst = browser.Visible("", false);
        Check(smallFirst[0] == folder && smallFirst[1] == ten && smallFirst[^1] == unknown &&
            Array.IndexOf(smallFirst, decomposed) < Array.IndexOf(smallFirst, accent), "known size and UTF-8 tie");
        browser.Sort = browser.Sort.Toggle(FileSortKey.Size);
        var largeFirst = browser.Visible("", false);
        Check(largeFirst[0] == folder && largeFirst[^2] == ten && largeFirst[^1] == unknown &&
            Array.IndexOf(largeFirst, decomposed) < Array.IndexOf(largeFirst, accent), "descending and stable tie");
        browser.Sort = browser.Sort.Toggle(FileSortKey.Modified);
        Check(browser.Visible("file", false).SequenceEqual([ten, two]), "time ascending");
        browser.Sort = browser.Sort.Toggle(FileSortKey.Modified);
        Check(browser.Visible("file", false).SequenceEqual([two, ten]), "time descending");
        Check(files.Local.Sort == new FileBrowserSort(FileSortKey.Name, false), "independent local sort");
        browser.ChangeSelection([ten], [two]); // only visible rows changed while the accent names are filtered out
        browser.SetListing(new("/remote", [accent, two with { Size = 42 }, decomposed]), false);
        Check(browser.Selection.SetEquals([two.Name, accent.Name, decomposed.Name]), "refresh/filter preserve identity");
        browser.SetListing(new("/new", [two]), false);
        Check(browser.Selection.Count == 0, "navigation clears selection");
    }

    private static void FrozenDrag()
    {
        var files = new TerminalFileWorkspace();
        var first = new TerminalFileEntry("one", "regular", 4, 1);
        var next = first with { Name = "中文 文档" };
        var directory = new TerminalFileEntry("folder", "directory", null, 0);
        files.Local.SetListing(new("L", [first, next, directory]), false);
        files.Remote.SetListing(new("/R", [next]), false);
        var binding = new FileTransferBinding(1, Guid.NewGuid(), "original", "daemon", 10);
        var selected = new[] { first, next };
        Check(FileDragSnapshot.PickRows(first, selected, false).SequenceEqual(selected), "selected drag carries group");
        Check(FileDragSnapshot.PickRows(directory, selected, false).SequenceEqual([directory]), "unselected drag is one row");
        Check(FileDragSnapshot.PickRows(first with { Name = "ONE" }, selected, true).Length == 1,
            "remote identities preserve case");
        Check(!FileDragSnapshot.CrossedThreshold(100, 105) && FileDragSnapshot.CrossedThreshold(100, 92) &&
            FileDragSnapshot.CrossedThreshold(100, 108), "hover/click tolerance and bidirectional drag threshold");
        var drag = new FileDragSnapshot(binding, 10, true, "L", "/R",
            files.Local.Revision, files.Remote.Revision, selected);
        Check(drag.Rejection(true, 10, binding, files) == null, "opposite side accepts");
        Check(drag.Rejection(false, 10, binding, files)?.Contains("本机和远端") == true, "same side rejects");
        Check(drag.Rejection(true, 11, binding, files)?.Contains("窗格") == true, "switch-away-and-back rejects");
        Check(drag.Rejection(true, 10, binding with { TerminalId = Guid.NewGuid() }, files) != null, "session change rejects");
        Check(drag.Rejection(true, 10, binding with { DaemonPid = 11 }, files) != null, "daemon change rejects");
        files.Local.SetListing(new("L", [first with { Size = 12 }, next, directory]), false);
        Check(drag.Rejection(true, 10, binding, files)?.Contains("源项目") == true, "entry replacement rejects");
        files.Local.SetListing(new("L", [first, next, directory]), false);
        files.Remote.SetDraft("/somewhere");
        files.Remote.SetDraft("/R");
        Check(drag.Rejection(true, 10, binding, files)?.Contains("目录") == true, "draft change and restore rejects");
        var download = drag with
        {
            Upload = false, Entries = [next], RemoteRevision = files.Remote.Revision
        };
        Check(download.Rejection(false, 10, binding, files) == null, "remote-to-local accepts");
        var plan = new FileTransferPlan(true, "L", "/R", [first, next, directory],
            new HashSet<string>([first.Name, next.Name], StringComparer.Ordinal));
        var reviewed = plan.WithReplacements(new HashSet<string>([next.Name], StringComparer.Ordinal));
        Check(reviewed.Entries.SequenceEqual([next, directory]) && reviewed.Replacements.SetEquals([next.Name]),
            "skip omits only the unapproved replacement");
    }

    private static void PreviewSyntaxAndCopy()
    {
        (string Name, PreviewLanguage Language, string Text, string Token, PreviewToken Kind)[] cases =
        [
            ("config.JSON", PreviewLanguage.Json, "{\"键🔧\": \"plain\", \"x\": 42}", "\"键🔧\"", PreviewToken.Key),
            ("a.yml", PreviewLanguage.Yaml, "name: value # note", "name", PreviewToken.Key),
            ("a.toml", PreviewLanguage.Toml, "[server]\nport = 22", "[server]", PreviewToken.Attribute),
            (".editorconfig", PreviewLanguage.Ini, "[*]\nindent_size = 2", "indent_size", PreviewToken.Key),
            (".zshrc", PreviewLanguage.Shell, "export ROOT=$HOME", "$HOME", PreviewToken.Variable),
            ("app.log.2026-12-26", PreviewLanguage.Log, "2026-12-26T15:02:01Z WARN id=3", "WARN", PreviewToken.Warn),
            ("a.jsx", PreviewLanguage.JavaScript, "const x = true;", "const", PreviewToken.Keyword),
            ("a.mts", PreviewLanguage.TypeScript, "interface A {}", "interface", PreviewToken.Keyword),
            ("a.pyi", PreviewLanguage.Python, "@property\ndef run():\n    return True", "@property", PreviewToken.Attribute),
            ("a.rs", PreviewLanguage.Rust, "#[derive(Debug)] fn x() {}", "#[derive(Debug)]", PreviewToken.Attribute),
            ("a.go", PreviewLanguage.Go, "var x = `data`", "`data`", PreviewToken.String),
            ("a.h", PreviewLanguage.C, "#include <stdio.h>", "#include", PreviewToken.Attribute),
            ("a.hxx", PreviewLanguage.Cpp, "namespace test {}", "namespace", PreviewToken.Keyword),
            ("a.java", PreviewLanguage.Java, "@Override class A {}", "@Override", PreviewToken.Attribute),
            ("a.kts", PreviewLanguage.Kotlin, "fun test() = true", "fun", PreviewToken.Keyword),
            ("a.swift", PreviewLanguage.Swift, "let x = 2", "let", PreviewToken.Keyword)
        ];
        foreach (var test in cases)
        {
            var language = FilePreviewSyntax.Detect(test.Name);
            Check(language == test.Language, $"detect {test.Name}");
            var spans = FilePreviewSyntax.Highlight(test.Text, language, CancellationToken.None);
            Check(spans.Any(span => span.Token == test.Kind &&
                test.Text.Substring(span.Start, span.Length) == test.Token), $"highlight {test.Name}");
            int end = 0;
            foreach (var span in spans)
            {
                Check(span.Start >= end && span.Start + span.Length <= test.Text.Length, $"span order {test.Name}");
                end = span.Start + span.Length;
            }
        }
        foreach (string name in new[] { "untyped.conf", "readme.txt", "app.log.old", "file" })
        {
            var type = FilePreviewSyntax.Detect(name);
            Check(type == PreviewLanguage.Plain && FilePreviewSyntax.Highlight("{\"x\":42}", type, default).Length == 0,
                $"plain fallback {name}");
        }
        string raw = "甲🔧\r\nline two\r第三行\n";
        var document = new FilePreviewDocument(raw);
        Check(document.Display == "甲🔧\rline two\r第三行\r" &&
            document.OriginalRange(0, document.Display.Length + 1) == raw &&
            document.OriginalRange(3, 4) == "\r\n" && document.OriginalRange(4, 12) == "line two",
            "clipboard offsets preserve UTF-16 and mixed line endings");
    }

    private static void PreviewSearch()
    {
        var document = new FilePreviewDocument("甲🔧 [CAFÉ.*] \r\n  Cafe\u0301 👩‍💻 cafe\u0301\rone");
        FilePreviewMatches Search(string query) => FilePreviewMatches.Scan(document.Display, query, default);
        string? CurrentText(FilePreviewMatches matches) => matches.Current is { } range
            ? document.OriginalRange(range.Start, range.End) : null;

        var literal = Search(" [café.*] ");
        Check(literal.Count == 1 && CurrentText(literal) == " [CAFÉ.*] ", "literal punctuation and outer spaces");
        Check(Search(" ").Count > 0 && Search(".*X").Count == 0 && Search("").Count == 0, "spaces and empty query");
        Check(Search("甲🔧").Current == new PreviewMatch(0, 3) && Search("👩💻").Count == 0 &&
            CurrentText(Search("👩‍💻")) == "👩‍💻", "UTF-16, Chinese and emoji joiners");
        var accent = Search("café");
        Check(accent.Count == 3 && CurrentText(accent) == "CAFÉ", "composed accent and case");
        accent.Move(forward: false);
        Check(accent.CurrentNumber == 3 && CurrentText(accent) == "cafe\u0301", "previous wraps to decomposed match");
        accent.Move(forward: true);
        Check(accent.CurrentNumber == 1, "next wraps to first");
        accent.Move(forward: true);
        Check(CurrentText(accent) == "Cafe\u0301" && Search("cafe\u0301").Count == 3, "decomposed query and selected range");
        Check(CurrentText(Search(" \r\n  Cafe\u0301")) == " \r\n  Cafe\u0301", "CRLF display and source copy offsets");
        var none = Search("cafe");
        none.Move(forward: true);
        Check(none.CurrentNumber == 0 && none.Current == null, "accent-sensitive no-result navigation");
        var longLine = FilePreviewMatches.Scan(new string('x', 100_000) + "end", "END", default);
        Check(longLine.Current == new PreviewMatch(100_000, 100_003) &&
            FilePreviewMatches.Scan("aaaaaa", "aa", default).Count == 3, "long lines and non-overlapping matches");
        using var canceled = new CancellationTokenSource();
        canceled.Cancel();
        try
        {
            FilePreviewMatches.Scan(document.Display, "café", canceled.Token);
            throw new InvalidDataException("canceled search published matches");
        }
        catch (OperationCanceledException) { }
        Console.WriteLine("PASS file preview literal Unicode search, cyclic navigation, source offset mapping and cancellation");
    }

    private static void Check(bool condition, string label)
    {
        if (!condition) throw new InvalidDataException(label);
    }
}
