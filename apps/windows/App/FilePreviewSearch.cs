using System;
using System.Collections.Generic;
using System.Globalization;
using System.Text;
using System.Threading;

namespace Agent2SSHNative;

internal readonly record struct PreviewMatch(int Start, int End);

internal sealed class FilePreviewMatches(PreviewMatch[] ranges)
{
    internal int Count => ranges.Length;
    internal int CurrentNumber { get; private set; } = ranges.Length == 0 ? 0 : 1;
    internal PreviewMatch? Current => CurrentNumber == 0 ? null : ranges[CurrentNumber - 1];

    internal void Move(bool forward)
    {
        if (Count == 0) return;
        CurrentNumber = (CurrentNumber - 1 + (forward ? 1 : Count - 1)) % Count + 1;
    }

    internal static FilePreviewMatches Scan(string display, string query, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        if (query.Length == 0) return new([]);
        string needle = query.Replace("\r\n", "\r", StringComparison.Ordinal).Replace('\n', '\r').Normalize();
        string text = display;
        List<ChangedElement> changes = [];
        if (!display.IsNormalized())
        {
            // NFC allows a composed query to find decomposed text. Keep a sparse map back to
            // the original RichEdit coordinates and never let normalization change copied text.
            var normalized = new StringBuilder(display.Length);
            for (int offset = 0; offset < display.Length;)
            {
                ct.ThrowIfCancellationRequested();
                int length = StringInfo.GetNextTextElementLength(display.AsSpan(offset));
                var element = display.AsSpan(offset, length);
                if (length == 1 && element[0] <= '\u007F') normalized.Append(element);
                else
                {
                    string composed = element.ToString().Normalize();
                    if (!element.SequenceEqual(composed))
                        changes.Add(new(normalized.Length, composed.Length, offset, length));
                    normalized.Append(composed);
                }
                offset += length;
            }
            text = normalized.ToString();
        }

        List<PreviewMatch> matches = [];
        for (int offset = 0; offset < text.Length;)
        {
            ct.ThrowIfCancellationRequested();
            int start = text.IndexOf(needle, offset, StringComparison.OrdinalIgnoreCase);
            if (start < 0) break;
            offset = start + needle.Length;
            var match = new PreviewMatch(DisplayOffset(start, end: false), DisplayOffset(offset, end: true));
            if (matches.Count == 0 || match.Start >= matches[^1].End) matches.Add(match);
        }
        ct.ThrowIfCancellationRequested();
        return new(matches.ToArray());

        int DisplayOffset(int offset, bool end)
        {
            int index = changes.BinarySearch(new(offset, 0, 0, 0));
            if (index >= 0) return changes[index].DisplayStart;
            if (~index == 0) return offset;
            var change = changes[~index - 1];
            int tail = offset - change.NormalizedStart - change.NormalizedLength;
            if (tail < 0 && !end) return change.DisplayStart;
            return change.DisplayStart + change.DisplayLength + Math.Max(0, tail);
        }
    }

    private readonly record struct ChangedElement(int NormalizedStart, int NormalizedLength, int DisplayStart,
        int DisplayLength) : IComparable<ChangedElement>
    {
        public int CompareTo(ChangedElement other) => NormalizedStart.CompareTo(other.NormalizedStart);
    }
}
