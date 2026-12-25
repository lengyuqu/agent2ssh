using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace Agent2SSHNative;

internal enum TerminalCommandPanelMode { Blocks, History }

internal enum TerminalCommandOrigin { Shell, Inferred }

internal enum TerminalCommandState { Submitted, Running, Finished, PromptReturned, ConnectionEnded }

internal static class TerminalCommandLabels
{
    internal static string StateTitle(TerminalCommandState state) => state switch
    {
        TerminalCommandState.Submitted => "已提交输入",
        TerminalCommandState.Running => "运行中",
        TerminalCommandState.Finished => "已结束",
        TerminalCommandState.PromptReturned => "提示符已返回",
        TerminalCommandState.ConnectionEnded => "结果待确认",
        _ => state.ToString()
    };

    internal static string OriginTitle(TerminalCommandOrigin origin) => origin == TerminalCommandOrigin.Shell ? "Shell 标记" : "提示符推断";
}

internal sealed record TerminalCommandBlockInfo(
    Guid Id,
    Guid OwnerId,
    string? Command,
    DateTimeOffset StartedAt,
    DateTimeOffset? EndedAt,
    int? ExitCode,
    TerminalCommandOrigin Origin,
    TerminalCommandState State,
    bool CanLocate,
    bool CanFold)
{
    internal string StatusSummary
    {
        get
        {
            string exit = ExitCode.HasValue ? $" · 退出码 {ExitCode.Value}" : string.Empty;
            return $"{TerminalCommandLabels.OriginTitle(Origin)} · {TerminalCommandLabels.StateTitle(State)}{exit}";
        }
    }
}

internal sealed record TerminalHistoryEntry(Guid Id, Guid OwnerId, string Text, DateTimeOffset SubmittedAt, TerminalCommandOrigin Origin);

/// <summary>Owns one libghostty tracked grid reference. It follows reflow and scrolling, and
/// becomes invalid when the referenced cells are pruned from the page list.</summary>
internal sealed class CommandGridAnchor : IDisposable
{
    private nint reference;

    internal CommandGridAnchor(nint tracked) => reference = tracked;

    internal Ghostty.PointCoordinate? Point(int tag = 2)
    {
        nint handle = reference;
        if (handle == 0) return null;
        Ghostty.PointCoordinate point;
        if (Ghostty.ghostty_tracked_grid_ref_point(handle, tag, out point) != 0) return null;
        return point;
    }

    public void Dispose()
    {
        nint handle = reference;
        reference = 0;
        if (handle != 0) Ghostty.ghostty_tracked_grid_ref_free(handle);
    }
}

internal static class TerminalPromptRecognizer
{
    private static readonly Regex[] Patterns = BuildPatterns();
    private static readonly TimeSpan Timeout = TimeSpan.FromSeconds(1);

    private static Regex[] BuildPatterns()
    {
        string[] sources =
        [
            @"^PS(?:\s+[^>\r\n]{0,200})?>",
            @"^(?:[A-Za-z]:\\|\\\\)[^>\r\n]{0,200}>",
            @"^(?:(?:\([^)\r\n]{1,80}\)|\[[^\]\r\n]{1,120}\])\s*)*[^\s@:\r\n]+@[^\s:\r\n]+(?:(?::|\s+)[^#$%>\r\n]{0,160})?[#$%>]",
            @"^\[[^\]\r\n]{1,160}\][#$%>]",
            @"^[A-Za-z0-9._-]{1,80}:[^#$%>\r\n]{0,120}\s+[A-Za-z0-9._-]{1,80}[#$%>]",
            @"^(?:[^❯➜➤λ\r\n]{1,160}\s)?[❯➜➤λ](?=\s|$)",
            @"^[A-Za-z][A-Za-z0-9._-]{0,60}[#$%>](?=\s|$)",
            @"^[#$%>](?=\s|$)"
        ];
        return sources.Select(source => new Regex(source, RegexOptions.CultureInvariant)).ToArray();
    }

    internal static bool MatchesReturn(string text, string? previous)
    {
        int? current = PatternIndex(text);
        if (current == null) return false;
        if (previous == null) return true;
        string old = previous.Trim(), next = text.Trim();
        if (old == next) return true;
        int? prior = PatternIndex(previous);
        if (prior == null) return false;
        if (prior == current && current < Patterns.Length - 2) return true;
        bool oldPrompt = old.Length > 0 && (old[^1] is '#' or '$' or '%');
        bool newPrompt = next.Length > 0 && (next[^1] is '#' or '$' or '%');
        return oldPrompt && newPrompt;
    }

    private static int? PatternIndex(string text)
    {
        for (int i = 0; i < Patterns.Length; i++)
        {
            Match match = Patterns[i].Match(text);
            if (match.Success && match.Index == 0 && text[match.Length..].Trim().Length == 0) return i;
        }
        return null;
    }
}

/// <summary>Best-effort shell line estimate from bytes that entered the PTY send queue.
/// Complex edits mark the estimate unreliable; echoed cells then supply the command text.</summary>
internal sealed class TerminalInputEstimate
{
    private readonly List<byte> escape = new();
    private readonly List<byte> utf8 = new();
    private bool bracketedPaste, previousCR;
    private static readonly UTF8Encoding StrictUtf8 = new(false, true);

    internal const int ByteLimit = 48 * 1024;
    internal string Text { get; private set; } = string.Empty;
    internal bool Reliable { get; private set; } = true;
    internal bool HasInput { get; private set; }

    internal enum EventKind { Submitted, Cancelled }
    internal readonly record struct Event(EventKind Kind, string? Command);

    internal void Reset()
    {
        escape.Clear();
        utf8.Clear();
        bracketedPaste = previousCR = false;
        Text = string.Empty;
        Reliable = true;
        HasInput = false;
    }

    internal static bool IsSubmission(ReadOnlySpan<byte> data)
    {
        if (data is [13] or [10] or [13, 10]) return true;
        return data.Length <= 32 && data.Length > 0 && data[0] == 27 && IsEncodedReturn(Encoding.UTF8.GetString(data));
    }

    private static bool IsEncodedReturn(string sequence)
    {
        if (!sequence.StartsWith("\u001b[", StringComparison.Ordinal) || !sequence.EndsWith('u')) return false;
        string body = sequence[2..^1];
        string[] fields = body.Split(';');
        string code = fields[0].Split(':')[0];
        if (code is not ("13" or "57414")) return false;
        if (fields.Length <= 1) return true;
        return fields[1] is "" or "1" or "1:1" or "1:2" or ":1" or ":2";
    }

    internal List<Event> Consume(ReadOnlySpan<byte> data)
    {
        List<Event> events = new();
        if (data.Length > 0) HasInput = true;
        foreach (byte b in data)
        {
            if (escape.Count > 0)
            {
                escape.Add(b);
                if (escape.Count == 2 && b != '[' && b != 'O')
                {
                    Reliable = false;
                    escape.Clear();
                }
                else if (escape.Count >= 3 && ((b >= 0x40 && b <= 0x7e) || escape.Count >= 32))
                {
                    string sequence = Encoding.UTF8.GetString(escape.ToArray());
                    if (sequence == "\u001b[200~") bracketedPaste = true;
                    else if (sequence == "\u001b[201~") bracketedPaste = false;
                    else if (!bracketedPaste && IsEncodedReturn(sequence))
                    {
                        events.Add(new Event(EventKind.Submitted, Reliable ? Text : null));
                        Text = string.Empty;
                        Reliable = true;
                        previousCR = false;
                    }
                    else Reliable = false;
                    escape.Clear();
                }
                continue;
            }
            if (b == 27)
            {
                FlushUtf8(false);
                escape.Add(b);
                continue;
            }
            if (b >= 32 && b != 127)
            {
                utf8.Add(b);
                previousCR = false;
                if (utf8.Count + Encoding.UTF8.GetByteCount(Text) > ByteLimit)
                {
                    Reliable = false;
                    utf8.Clear();
                }
                continue;
            }
            FlushUtf8(false);
            if (bracketedPaste)
            {
                if (b is 10 or 13 or 9)
                {
                    if (b == 10 && previousCR) { previousCR = false; continue; }
                    if (Encoding.UTF8.GetByteCount(Text) < ByteLimit) Text += b == 9 ? "\t" : "\n";
                    else Reliable = false;
                    previousCR = b == 13;
                }
                else
                {
                    Reliable = false;
                    previousCR = false;
                }
                continue;
            }
            switch (b)
            {
                case 13 or 10:
                    if (b == 10 && previousCR) { previousCR = false; continue; }
                    events.Add(new Event(EventKind.Submitted, Reliable ? Text : null));
                    Text = string.Empty;
                    Reliable = true;
                    previousCR = b == 13;
                    break;
                case 3:
                    Reset();
                    events.Add(new Event(EventKind.Cancelled, null));
                    break;
                case 8 or 127:
                    if (Text.Length > 0) Text = DropLastRune(Text);
                    previousCR = false;
                    break;
                case 21:
                    Text = string.Empty;
                    previousCR = false;
                    break;
                default:
                    Reliable = false;
                    previousCR = false;
                    break;
            }
        }
        FlushUtf8(true);
        return events;
    }

    private static string DropLastRune(string value) =>
        value.Length >= 2 && char.IsLowSurrogate(value[^1]) && char.IsHighSurrogate(value[^2])
            ? value[..^2] : value[..^1];

    private void FlushUtf8(bool keepIncomplete)
    {
        if (utf8.Count == 0) return;
        try
        {
            Text += StrictUtf8.GetString(utf8.ToArray());
            utf8.Clear();
        }
        catch (DecoderFallbackException)
        {
            if (keepIncomplete)
            {
                for (int tail = 1; tail <= Math.Min(3, utf8.Count); tail++)
                {
                    int split = utf8.Count - tail;
                    byte lead = utf8[split];
                    if (lead < 0xc2 || lead > 0xf4) continue;
                    try
                    {
                        Text += StrictUtf8.GetString(utf8.GetRange(0, split).ToArray());
                        utf8.RemoveRange(0, split);
                        return;
                    }
                    catch (DecoderFallbackException) { }
                }
            }
            Reliable = false;
            utf8.Clear();
        }
    }
}

/// <summary>Per-PTY command block and history journal. Never parses VT itself: OSC 133
/// semantic events are queued by the callback and applied after write_until stops at OSC_END.</summary>
internal sealed class TerminalCommandJournal
{
    private const int BlockLimit = 200;
    private const int HistoryLimit = 200;
    internal const int CommandByteLimit = TerminalInputEstimate.ByteLimit;

    private sealed class FoldWatch(CommandGridAnchor start, CommandGridAnchor end, ulong fingerprint) : IDisposable
    {
        internal readonly CommandGridAnchor Start = start;
        internal readonly CommandGridAnchor End = end;
        internal readonly ulong Fingerprint = fingerprint;
        public void Dispose() { Start.Dispose(); End.Dispose(); }
    }

    private sealed class Block
    {
        internal Guid Id = Guid.NewGuid();
        internal string? Command;
        internal DateTimeOffset StartedAt = DateTimeOffset.Now;
        internal DateTimeOffset? EndedAt;
        internal int? ExitCode;
        internal TerminalCommandOrigin Origin;
        internal TerminalCommandState State;
        internal readonly CommandGridAnchor Start;
        internal CommandGridAnchor? End;
        internal bool EndSharesRow, FoldInvalidated, MayBeContinuation;
        internal FoldWatch? Watch;

        internal Block(Guid ownerId, string? command, TerminalCommandOrigin origin, TerminalCommandState state, CommandGridAnchor start)
        {
            OwnerId = ownerId;
            Command = command;
            Origin = origin;
            State = state;
            Start = start;
        }

        internal readonly Guid OwnerId;

        public override string ToString() => Command ?? string.Empty;
    }

    private readonly List<Block> blocks = new();
    private readonly List<TerminalHistoryEntry> history = new();
    private Block? active;
    private CommandGridAnchor? promptAnchor, inputAnchor, rightPromptAnchor;
    private TerminalInputEstimate estimate = new();
    private bool semanticSeen, awaitingPrompt, preserveEstimate, redrawingSubmission, echoPending;
    private string? inferredPrompt;
    private int inputContext; // 0 none, 1 primary, 2 continuation
    private int? pendingPromptKind;
    private bool resetPending;
    private readonly List<SemanticCommandEvent> markers = new();

    private readonly record struct SemanticCommandEvent(int Kind, int PromptKind, string? Command, int? ExitCode);

    internal Guid OwnerId { get; } = Guid.NewGuid();
    internal bool ResetOccurred { get; private set; }

    internal IReadOnlyList<TerminalHistoryEntry> History
    {
        get { lock (history) return history.ToArray(); }
    }

    internal void Capture(int kind, int promptKind, string? command, int? exitCode)
    {
        markers.Add(new SemanticCommandEvent(kind, promptKind, command, exitCode));
    }

    internal void CaptureReset()
    {
        resetPending = true;
        markers.Clear();
    }

    internal void ReleaseAnchors()
    {
        active = null;
        foreach (var block in blocks) { block.Start.Dispose(); block.End?.Dispose(); block.Watch?.Dispose(); }
        blocks.Clear();
        Replace(ref promptAnchor, null);
        Replace(ref inputAnchor, null);
        Replace(ref rightPromptAnchor, null);
        history.Clear();
    }

    private static void Replace(ref CommandGridAnchor? target, CommandGridAnchor? value)
    {
        if (ReferenceEquals(target, value)) return;
        target?.Dispose();
        target = value;
    }

    internal void AfterWrite(VtSession vt)
    {
        lock (vt.SyncRoot)
        {
            if (resetPending)
            {
                resetPending = false;
                ResetOccurred = true;
                ReleaseAnchors();
                inputContext = 0;
                semanticSeen = false;
                inferredPrompt = null;
                awaitingPrompt = preserveEstimate = redrawingSubmission = echoPending = false;
                pendingPromptKind = null;
                estimate.Reset();
            }
            var events = markers.ToArray();
            markers.Clear();
            if (!IsPrimary(vt)) return;
            foreach (var item in events) Apply(vt, item);
        }
    }

    internal void AfterFeed(VtSession vt)
    {
        lock (vt.SyncRoot)
        {
            if (!IsPrimary(vt)) return;
            Prune(vt);
            if (inputContext != 0) echoPending = false;

            if (semanticSeen)
            {
                if (active == null && inputContext == 0 && !awaitingPrompt &&
                    (pendingPromptKind == null || pendingPromptKind == 0) && vt.CursorAtPrompt())
                {
                    ArmPrompt(vt, promptAnchor, preserveEstimate);
                    preserveEstimate = false;
                }
                return;
            }
            if (inputContext == 1)
            {
                if (!estimate.HasInput)
                {
                    using var line = PromptLine(vt);
                    using var boundary = line != null ? InferredBoundary(vt, line) : null;
                    var original = promptAnchor?.Point();
                    var current = boundary?.Point();
                    if (line != null && boundary != null && original != null && current != null &&
                        original.Value.X == current.Value.X && original.Value.Y == current.Value.Y)
                    {
                        RememberPrompt(vt, line.Start);
                        Replace(ref inputAnchor, vt.CursorAnchor());
                    }
                }
                return;
            }
            using (var currentLine = PromptLine(vt))
            {
                if (currentLine == null) return;
                using var found = InferredBoundary(vt, currentLine);
                if (found == null)
                {
                    if (active is { State: TerminalCommandState.Submitted })
                        active.MayBeContinuation = currentLine.Text.Trim() == ">" &&
                            (inferredPrompt?.Trim() ?? string.Empty) != ">";
                    return;
                }
                var blockStart = active?.Start.Point();
                var foundPoint = found.Point();
                if (blockStart != null && foundPoint != null && foundPoint.Value.Y > blockStart.Value.Y)
                    Close(vt, found, TerminalCommandState.PromptReturned, false, disposeBoundary: false);
                if (active == null)
                {
                    var previous = promptAnchor?.Point();
                    if (awaitingPrompt && previous != null && foundPoint != null && foundPoint.Value.Y <= previous.Value.Y) return;
                    RememberPrompt(vt, currentLine.Start);
                    ArmPrompt(vt, found, false);
                }
            }
        }
    }

    internal bool AcceptsHistory(VtSession vt)
    {
        lock (vt.SyncRoot)
            return IsPrimary(vt) && inputContext == 1 && active == null && !vt.MouseTracking;
    }

    internal void AcceptedInput(ReadOnlySpan<byte> data, VtSession vt)
    {
        lock (vt.SyncRoot)
        {
            if (!IsPrimary(vt)) return;
            if (inputContext == 0)
            {
                if (!data.IsEmpty && active?.MayBeContinuation == true)
                {
                    active.Command = null;
                    active.MayBeContinuation = false;
                }
                return;
            }
            bool submissionOnly = TerminalInputEstimate.IsSubmission(data);
            bool canUseEcho = submissionOnly && !echoPending;
            if (!submissionOnly) echoPending = true;
            foreach (var item in estimate.Consume(data))
            {
                if (item.Kind == TerminalInputEstimate.EventKind.Cancelled)
                {
                    if (inputContext == 2 && active != null) active.Command = null;
                    inputContext = 0;
                    awaitingPrompt = true;
                    Replace(ref inputAnchor, null);
                    continue;
                }
                if (inputContext == 0) return;
                int context = inputContext;
                string? candidate = item.Command ?? (canUseEcho ? EchoedInput(vt) : null);
                inputContext = 0;
                awaitingPrompt = true;
                if (context == 2 && active != null)
                {
                    active.Command = active.Command != null && candidate != null
                        ? ValidCommand(active.Command + "\n" + candidate) : null;
                }
                else if (ValidCommand(candidate) is string normalized)
                {
                    Open(vt, normalized, TerminalCommandOrigin.Inferred, TerminalCommandState.Submitted);
                }
                else if (item.Command == null)
                {
                    Open(vt, null, TerminalCommandOrigin.Inferred, TerminalCommandState.Submitted);
                }
            }
        }
    }

    internal void CloseConnection(VtSession vt)
    {
        lock (vt.SyncRoot)
        {
            using var cursor = vt.CursorAnchor();
            Close(vt, cursor, TerminalCommandState.ConnectionEnded, true);
            inputContext = 0;
            estimate.Reset();
        }
    }

    internal List<TerminalCommandBlockInfo> Summaries(VtSession vt)
    {
        lock (vt.SyncRoot)
        {
            Prune(vt);
            var spans = ScreenSpans(vt).ToDictionary(s => s.Id);
            return blocks.Select(b =>
            {
                spans.TryGetValue(b.Id, out var span);
                bool canFold = b.EndedAt != null && !b.FoldInvalidated && span != null && span.LastFoldableRow.HasValue;
                bool canLocate = b.Start.Point() != null;
                return new TerminalCommandBlockInfo(b.Id, b.OwnerId, b.Command, b.StartedAt, b.EndedAt,
                    b.ExitCode, b.Origin, b.State, canLocate, canFold);
            }).ToList();
        }
    }

    internal string? Text(Guid id, VtSession vt, int limit = 1_048_576)
    {
        lock (vt.SyncRoot)
        {
            if (!IsPrimary(vt)) return null;
            var block = blocks.FirstOrDefault(b => b.Id == id);
            if (block == null) return null;
            var first = block.Start.Point();
            var last = EndCoordinate(block, vt);
            if (first == null || last == null || !Ordered(first.Value, last.Value)) return null;
            return vt.FormatScreenRange(first.Value, last.Value, limit, unwrap: true, trim: true);
        }
    }

    internal int? StartRow(Guid id, VtSession vt)
    {
        lock (vt.SyncRoot)
            return IsPrimary(vt) ? blocks.FirstOrDefault(b => b.Id == id)?.Start.Point()?.Y is uint y ? (int)y : null : null;
    }

    internal List<TerminalCommandSpan> ScreenSpans(VtSession vt)
    {
        lock (vt.SyncRoot)
        {
            var result = new List<TerminalCommandSpan>();
            if (!IsPrimary(vt)) return result;
            var starts = blocks.Select(b => b.Start.Point()).ToList();
            int? promptRow = active == null ? (int?)promptAnchor?.Point()?.Y : null;
            for (int i = 0; i < blocks.Count; i++)
            {
                var block = blocks[i];
                var endCoord = EndCoordinate(block, vt);
                if (starts[i] is not { } first || endCoord is not { } last || !Ordered(first, last)) continue;
                int firstRow = (int)first.Y, lastRow = (int)last.Y;
                int? foldEnd = null;
                if (block.EndedAt != null && !block.FoldInvalidated)
                {
                    int? nextRow = null;
                    for (int j = i + 1; j < starts.Count; j++)
                        if (starts[j] is { } s) { nextRow = (int)s.Y; break; }
                    int lastOwned = Math.Min(lastRow - (block.EndSharesRow ? 1 : 0),
                        (nextRow ?? promptRow ?? lastRow + 1) - 1);
                    if (firstRow < lastOwned) foldEnd = lastOwned;
                }
                result.Add(new TerminalCommandSpan(block.Id, firstRow, lastRow, foldEnd));
            }
            return result;
        }
    }

    internal bool CanFold(Guid id, VtSession vt)
    {
        lock (vt.SyncRoot)
        {
            if (!IsPrimary(vt)) return false;
            var block = blocks.FirstOrDefault(b => b.Id == id);
            if (block == null || block.EndedAt == null) return false;
            var span = ScreenSpans(vt).FirstOrDefault(s => s.Id == id);
            return span != null && span.LastFoldableRow.HasValue && ValidateFold(vt, block);
        }
    }

    internal List<Guid> InvalidatedFolds(IEnumerable<Guid>? scope, VtSession vt)
    {
        lock (vt.SyncRoot)
        {
            if (!IsPrimary(vt)) return new List<Guid>();
            HashSet<Guid>? filter = scope?.ToHashSet();
            return blocks.Where(b => (filter == null || filter.Contains(b.Id)) && !ValidateFold(vt, b))
                .Select(b => b.Id).ToList();
        }
    }

    internal void RefreshFoldWatches(VtSession vt)
    {
        lock (vt.SyncRoot)
        {
            if (!IsPrimary(vt)) return;
            var byId = blocks.ToDictionary(b => b.Id);
            foreach (var span in ScreenSpans(vt))
            {
                if (!byId.TryGetValue(span.Id, out var block)) continue;
                block.Watch?.Dispose();
                block.Watch = null;
                if (span.LastFoldableRow is int last)
                    WatchFold(vt, block, span.FirstRow, last);
            }
        }
    }

    internal void AnchorsChanged(VtSession vt) { lock (vt.SyncRoot) Prune(vt); }

    private void WatchFold(VtSession vt, Block block, int top, int bottom)
    {
        block.Watch?.Dispose();
        block.Watch = null;
        int activeTop = checked((int)vt.GetData<nuint>(15));
        if (bottom <= top || bottom < activeTop) return;
        ushort cols = vt.GetData<ushort>(1);
        if (cols == 0) return;
        var start = vt.AnchorAt(0, (uint)Math.Max(activeTop, top));
        var end = vt.AnchorAt((ushort)(cols - 1), (uint)bottom);
        if (start == null || end == null)
        {
            start?.Dispose();
            end?.Dispose();
            block.FoldInvalidated = true;
            return;
        }
        ulong? digest = Fingerprint(vt, new Ghostty.PointCoordinate { X = 0, Y = (uint)Math.Max(activeTop, top) },
            new Ghostty.PointCoordinate { X = (ushort)(cols - 1), Y = (uint)bottom });
        if (digest == null)
        {
            start.Dispose();
            end.Dispose();
            block.FoldInvalidated = true;
            return;
        }
        block.Watch = new FoldWatch(start, end, digest.Value);
    }

    private bool ValidateFold(VtSession vt, Block block)
    {
        if (block.FoldInvalidated) return false;
        if (block.Watch == null) return true;
        var first = block.Watch.Start.Point();
        var last = block.Watch.End.Point();
        bool ok = first != null && last != null && Ordered(first.Value, last.Value) &&
            Fingerprint(vt, first.Value, last.Value) is { } digest && digest == block.Watch.Fingerprint;
        int activeTop = checked((int)vt.GetData<nuint>(15));
        if (!ok)
        {
            block.Watch.Dispose();
            block.Watch = null;
            block.FoldInvalidated = true;
            return false;
        }
        if (last!.Value.Y < (uint)activeTop) { block.Watch.Dispose(); block.Watch = null; }
        return true;
    }

    private static ulong? Fingerprint(VtSession vt, Ghostty.PointCoordinate first, Ghostty.PointCoordinate last)
    {
        byte[]? bytes = vt.FormatScreenBytes(first, last, 4 * 1024 * 1024, unwrap: false, trim: false, vtEmit: true);
        if (bytes == null) return null;
        ulong hash = 14695981039346656037UL;
        foreach (byte b in bytes) { hash ^= b; hash *= 1099511628211UL; }
        return hash;
    }

    private Ghostty.PointCoordinate? EndCoordinate(Block block, VtSession vt)
    {
        if (block.EndedAt != null) return block.End?.Point();
        using var cursor = vt.CursorAnchor();
        return LastOutputPoint(vt, cursor, true);
    }

    private void Apply(VtSession vt, SemanticCommandEvent item)
    {
        semanticSeen = true;
        switch (item.Kind)
        {
            case 1: // PROMPT_START
                pendingPromptKind = item.PromptKind;
                if (item.PromptKind == 1)
                {
                    Replace(ref rightPromptAnchor, vt.CursorAnchor());
                    return;
                }
                if (item.PromptKind != 0) return;
                using (var startAnchor = vt.CursorAnchor())
                {
                    var current = startAnchor?.Point();
                    var previous = active?.Start.Point();
                    if (active is { State: TerminalCommandState.Submitted } && previous != null && current != null &&
                        previous.Value.Y == current.Value.Y)
                    {
                        redrawingSubmission = true;
                        return;
                    }
                    redrawingSubmission = false;
                    if (active == null && inputContext == 1) preserveEstimate = true;
                    else if (active != null || awaitingPrompt) preserveEstimate = false;
                    if (active != null) Close(vt, startAnchor, TerminalCommandState.PromptReturned, false, disposeBoundary: false);
                    Replace(ref promptAnchor, startAnchor != null ? vt.CloneAnchor(startAnchor) : vt.RowStartAnchor());
                    Replace(ref inputAnchor, null);
                    Replace(ref rightPromptAnchor, null);
                    inputContext = 0;
                    awaitingPrompt = false;
                    if (!preserveEstimate)
                    {
                        estimate.Reset();
                        echoPending = false;
                    }
                }
                break;
            case 2: // INPUT_START
            {
                int? kind = pendingPromptKind;
                pendingPromptKind = null;
                if (kind == 1) return;
                if (redrawingSubmission && kind == 0) { redrawingSubmission = false; return; }
                if (kind is 2 or 3)
                {
                    if (active is { State: TerminalCommandState.Submitted })
                    {
                        Replace(ref inputAnchor, vt.CursorAnchor());
                        if (inputContext != 2) { estimate.Reset(); echoPending = false; }
                        inputContext = 2;
                        awaitingPrompt = false;
                        return;
                    }
                    if (active != null) return;
                }
                if (active != null)
                {
                    using var row = vt.RowStartAnchor();
                    Close(vt, row, TerminalCommandState.PromptReturned, false, disposeBoundary: false);
                    Replace(ref promptAnchor, vt.RowStartAnchor());
                    Replace(ref rightPromptAnchor, null);
                }
                if (inputContext == 1)
                {
                    if (!estimate.HasInput) Replace(ref inputAnchor, vt.CursorAnchor());
                }
                else ArmPrompt(vt, promptAnchor, preserveEstimate);
                preserveEstimate = false;
                break;
            }
            case 3: // OUTPUT_START
            {
                string? command = ValidCommand(item.Command);
                if (active == null) Open(vt, command, TerminalCommandOrigin.Shell, TerminalCommandState.Running);
                if (active != null)
                {
                    if (command != null) active.Command = command;
                    active.Origin = TerminalCommandOrigin.Shell;
                    active.State = TerminalCommandState.Running;
                }
                inputContext = 0;
                awaitingPrompt = true;
                pendingPromptKind = null;
                preserveEstimate = redrawingSubmission = false;
                estimate.Reset();
                break;
            }
            case 4: // COMMAND_END
                if (active != null)
                {
                    active.Origin = TerminalCommandOrigin.Shell;
                    active.ExitCode = item.ExitCode;
                    using var cursor = vt.CursorAnchor();
                    Close(vt, cursor, TerminalCommandState.Finished, true, disposeBoundary: false);
                }
                inputContext = 0;
                Replace(ref promptAnchor, null);
                Replace(ref inputAnchor, null);
                Replace(ref rightPromptAnchor, null);
                pendingPromptKind = null;
                preserveEstimate = redrawingSubmission = false;
                break;
        }
    }

    private void ArmPrompt(VtSession vt, CommandGridAnchor? start, bool preservingEstimate)
    {
        if (active != null) return;
        using var cursor = vt.CursorAnchor();
        if (cursor == null) return;
        Replace(ref promptAnchor, start != null ? vt.CloneAnchor(start) : vt.RowStartAnchor());
        Replace(ref inputAnchor, vt.CursorAnchor());
        inputContext = 1;
        awaitingPrompt = false;
        if (!preservingEstimate)
        {
            estimate.Reset();
            echoPending = false;
        }
    }

    private void RememberPrompt(VtSession vt, CommandGridAnchor start)
    {
        var first = start.Point();
        using var cursor = vt.CursorAnchor();
        var last = cursor?.Point();
        if (first == null || last == null || last.Value.X == 0) return;
        var end = last.Value;
        end.X -= 1;
        inferredPrompt = vt.FormatScreenRange(first.Value, end, 4096, unwrap: true, trim: false);
    }

    private void Open(VtSession vt, string? command, TerminalCommandOrigin origin, TerminalCommandState state)
    {
        CommandGridAnchor? start = promptAnchor?.Point() is { } p ? vt.AnchorAt(p.X, p.Y) : vt.RowStartAnchor();
        if (start == null) return;
        var block = new Block(OwnerId, command, origin, state, start);
        blocks.Add(block);
        active = block;
        if (blocks.Count > BlockLimit)
        {
            int remove = blocks.Count - BlockLimit;
            for (int i = 0; i < remove; i++)
            {
                blocks[i].Start.Dispose();
                blocks[i].End?.Dispose();
                blocks[i].Watch?.Dispose();
            }
            blocks.RemoveRange(0, remove);
        }
    }

    private void Close(VtSession vt, CommandGridAnchor? boundary, TerminalCommandState state, bool atCursor, bool disposeBoundary = false)
    {
        try
        {
            if (active == null) return;
            var last = LastOutputPoint(vt, boundary, atCursor);
            if (last != null && IsPrimary(vt))
            {
                Replace(ref active.End, vt.AnchorAt(last.Value.X, last.Value.Y));
                active.EndSharesRow = boundary?.Point()?.Y == last.Value.Y;
                var first = active.Start.Point();
                if (first != null)
                {
                    active.Watch?.Dispose();
                    active.Watch = null;
                    int through = (int)last.Value.Y - (active.EndSharesRow ? 1 : 0);
                    WatchFold(vt, active, (int)first.Value.Y, through);
                }
            }
            active.EndedAt = DateTimeOffset.Now;
            active.State = state;
            Record(active);
            active = null;
            inputContext = 0;
        }
        finally
        {
            if (disposeBoundary) boundary?.Dispose();
        }
    }

    private void Record(Block block)
    {
        if (block.Command == null) return;
        lock (history)
        {
            history.RemoveAll(h => h.Id == block.Id || h.Text == block.Command);
            history.Insert(0, new TerminalHistoryEntry(block.Id, block.OwnerId, block.Command, block.StartedAt, block.Origin));
            if (history.Count > HistoryLimit) history.RemoveRange(HistoryLimit, history.Count - HistoryLimit);
        }
    }

    private static string? ValidCommand(string? command)
    {
        if (command == null || Encoding.UTF8.GetByteCount(command) > CommandByteLimit) return null;
        if (command.Trim().Length == 0) return null;
        foreach (char c in command)
            if ((c < 32 && c is not '\t' and not '\n') || (c >= 127 && c <= 159)) return null;
        return command;
    }

    private void Prune(VtSession vt)
    {
        for (int i = blocks.Count - 1; i >= 0; i--)
        {
            var block = blocks[i];
            bool invalid = block.Start.Point() == null || (block.End != null && block.End.Point() == null);
            if (!invalid) continue;
            if (ReferenceEquals(active, block))
            {
                Record(block);
                active = null;
                inputContext = 0;
            }
            block.Start.Dispose();
            block.End?.Dispose();
            block.Watch?.Dispose();
            blocks.RemoveAt(i);
        }
    }

    private static bool IsPrimary(VtSession vt) => vt.GetData<int>(6, 1) == 0;

    private static bool Ordered(Ghostty.PointCoordinate first, Ghostty.PointCoordinate last) =>
        first.Y < last.Y || (first.Y == last.Y && first.X <= last.X);

    private static Ghostty.PointCoordinate? LastOutputPoint(VtSession vt, CommandGridAnchor? boundary, bool atCursor)
    {
        var point = boundary?.Point();
        if (point == null) return null;
        if (atCursor && vt.GetData<byte>(5) != 0) return point;
        ushort cols = vt.GetData<ushort>(1, 1);
        var value = point.Value;
        if (value.X > 0) value.X -= 1;
        else if (value.Y > 0) { value.Y -= 1; value.X = (ushort)(cols - 1); }
        return value;
    }

    private sealed class PromptLineHandle(string text, CommandGridAnchor start) : IDisposable
    {
        internal readonly string Text = text;
        internal readonly CommandGridAnchor Start = start;
        public void Dispose() => Start.Dispose();
    }

    private PromptLineHandle? PromptLine(VtSession vt)
    {
        using var cursor = vt.CursorAnchor();
        var last = cursor?.Point();
        if (last == null || last.Value.X == 0) return null;
        var first = last.Value;
        first.X = 0;
        for (int i = 0; i < 32; i++)
        {
            if (first.Y == 0 || !vt.RowFlagAt(first.Y, 2)) break;
            first.Y -= 1;
        }
        var end = last.Value;
        end.X -= 1;
        string? text = vt.FormatScreenRange(first, end, 4096, unwrap: true, trim: false);
        if (text == null) return null;
        var start = vt.AnchorAt(first.X, first.Y);
        return start == null ? null : new PromptLineHandle(text, start);
    }

    private CommandGridAnchor? InferredBoundary(VtSession vt, PromptLineHandle line)
    {
        if (inferredPrompt != null && line.Text.Trim().EndsWith(inferredPrompt.Trim(), StringComparison.Ordinal))
        {
            var previousStart = promptAnchor?.Point();
            var previousInput = inputAnchor?.Point();
            using var cursor = vt.CursorAnchor();
            var cursorPoint = cursor?.Point();
            if (previousStart != null && previousInput != null && cursorPoint != null &&
                previousStart.Value.Y == previousInput.Value.Y && previousInput.Value.X > previousStart.Value.X &&
                cursorPoint.Value.Y == line.Start.Point()?.Y)
            {
                string prompt = inferredPrompt;
                int oldTrailing = prompt.Reverse().TakeWhile(c => c == ' ').Count();
                int newTrailing = line.Text.Reverse().TakeWhile(c => c == ' ').Count();
                int width = (int)(previousInput.Value.X - previousStart.Value.X) - oldTrailing + newTrailing;
                if (width > 0 && width <= cursorPoint.Value.X)
                {
                    uint x = cursorPoint.Value.X - (uint)width;
                    string? expected = vt.FormatScreenRange(new Ghostty.PointCoordinate { X = (ushort)x, Y = cursorPoint.Value.Y },
                        new Ghostty.PointCoordinate { X = (ushort)(cursorPoint.Value.X - 1), Y = cursorPoint.Value.Y }, 4096, unwrap: true, trim: false);
                    if (expected != null && expected.Trim() == prompt.Trim())
                        return vt.AnchorAt((ushort)x, cursorPoint.Value.Y);
                }
            }
        }
        return TerminalPromptRecognizer.MatchesReturn(line.Text, inferredPrompt) ? vt.CloneAnchor(line.Start) : null;
    }

    private string? EchoedInput(VtSession vt)
    {
        var first = inputAnchor?.Point();
        var last = vt.CursorScreenPoint();
        if (first == null || last == null || first.Value.Y > last.Value.Y) return null;
        uint y = last.Value.Y;
        ushort cols = vt.GetData<ushort>(1, 1);
        for (int i = 0; i < 64; i++)
        {
            int total = checked((int)vt.GetData<nuint>(14));
            if (y + 1 >= (uint)total || !vt.RowFlagAt(y, 1)) break;
            y += 1;
        }
        ushort lastX = (ushort)(cols - 1);
        var right = rightPromptAnchor?.Point();
        if (right != null && right.Value.Y == y && right.Value.X > 0) lastX = (ushort)(right.Value.X - 1);
        if (lastX < first.Value.X && first.Value.Y == y) return null;
        string? text = vt.FormatScreenRange(first.Value, new Ghostty.PointCoordinate { X = lastX, Y = y },
            CommandByteLimit, unwrap: true, trim: false);
        return text?.TrimEnd(' ', '\n');
    }
}
