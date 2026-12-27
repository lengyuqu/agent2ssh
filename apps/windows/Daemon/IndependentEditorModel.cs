using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;

namespace Agent2SSHNative;

internal sealed record IndependentEditorExitState(bool Dirty, bool Writing, bool Unknown, string Target);

internal sealed record IndependentEditorContent(byte[] Bytes, string? FileIdentity = null)
{
    internal string Sha256 { get; } = IndependentEditorText.Digest(Bytes);
}

internal sealed class IndependentEditorText
{
    private static readonly UTF8Encoding Utf8 = new(false, true);
    private static ReadOnlySpan<byte> Bom => [0xef, 0xbb, 0xbf];
    private readonly string[] endings;
    private readonly string preferredEnding;

    internal string Text { get; }
    internal bool HasBom { get; }

    private IndependentEditorText(string text, bool bom, string[] endings, string preferredEnding)
    {
        Text = text;
        HasBom = bom;
        this.endings = endings;
        this.preferredEnding = preferredEnding;
    }

    internal static string Digest(byte[] bytes) => Convert.ToHexStringLower(SHA256.HashData(bytes));

    internal static IndependentEditorText Read(byte[] bytes)
    {
        if (bytes.Length > IndependentSftpRead.Limit) throw TooLarge();
        bool bom = bytes.AsSpan().StartsWith(Bom);
        try
        {
            string raw = Utf8.GetString(bytes.AsSpan(bom ? Bom.Length : 0));
            ValidateText(raw);
            var endings = new List<string>();
            for (int i = 0; i < raw.Length; i++)
            {
                if (raw[i] == '\n') endings.Add("\n");
                if (raw[i] != '\r') continue;
                if (i + 1 < raw.Length && raw[i + 1] == '\n')
                {
                    endings.Add("\r\n");
                    i++;
                }
                else endings.Add("\r");
            }

            return new(Normalize(raw), bom, endings.ToArray(), endings.FirstOrDefault() ?? "\r\n");
        }
        catch (DecoderFallbackException ex)
        {
            throw new InvalidDataException("文件编码无效。只能编辑 UTF-8 文本。", ex);
        }
    }

    internal static string Normalize(string text) => text.Replace("\r\n", "\n").Replace('\r', '\n');

    internal IndependentEditorText Edit(string text)
    {
        text = Normalize(text);
        if (text == Text) return this;

        // The text control may report every newline using a single convention.
        // Keep the original separators around the edited span and reuse its
        // existing separators where possible, even for a whole-field paste.
        int prefix = 0, suffix = 0;
        while (prefix < Math.Min(Text.Length, text.Length) && Text[prefix] == text[prefix]) prefix++;
        while (suffix < Math.Min(Text.Length, text.Length) - prefix &&
            Text[^(suffix + 1)] == text[^(suffix + 1)]) suffix++;
        int head = Text.AsSpan(0, prefix).Count('\n');
        int tail = Text.AsSpan(Text.Length - suffix).Count('\n');
        int changed = text.AsSpan(prefix, text.Length - prefix - suffix).Count('\n');
        int existing = endings.Length - head - tail;
        var revised = new string[head + changed + tail];
        Array.Copy(endings, revised, head);
        Array.Copy(endings, head, revised, head, Math.Min(existing, changed));
        string insertedEnding = head > 0 ? endings[head - 1] : preferredEnding;
        for (int i = existing; i < changed; i++) revised[head + i] = insertedEnding;
        Array.Copy(endings, endings.Length - tail, revised, head + changed, tail);
        return new(text, HasBom, revised, preferredEnding);
    }

    internal byte[] Encode()
    {
        ValidateText(Text);
        try
        {
            int size = Utf8.GetByteCount(Text) + (HasBom ? Bom.Length : 0) + endings.Count(ending => ending.Length == 2);
            if (size > IndependentSftpRead.Limit) throw TooLarge();
            var body = new StringBuilder(Text.Length + endings.Length);
            int newline = 0;
            foreach (char character in Text)
            {
                if (character == '\n') body.Append(endings[newline++]);
                else body.Append(character);
            }

            var bytes = new byte[size];
            if (HasBom) Bom.CopyTo(bytes);
            Utf8.GetBytes(body.ToString(), bytes.AsSpan(HasBom ? Bom.Length : 0));
            return bytes;
        }
        catch (EncoderFallbackException ex)
        {
            throw new InvalidDataException("草稿中有无法编码为 UTF-8 的字符。", ex);
        }
    }

    private static void ValidateText(string text)
    {
        if (text.Any(c => char.IsControl(c) && c is not ('\t' or '\n' or '\r')))
            throw new InvalidDataException("文件含二进制或控制字符。只能编辑普通 UTF-8 文本。");
    }

    internal static IOException TooLarge() => new("文件或草稿超过 1 MiB 编辑上限。");
}

internal sealed class IndependentEditorDraft(IndependentEditorContent original)
{
    internal IndependentEditorContent Baseline { get; private set; } = original;
    private IndependentEditorText basis = IndependentEditorText.Read(original.Bytes);
    private IndependentEditorText? edited;
    internal string Text => (edited ?? basis).Text;
    internal bool Dirty => edited != null;
    internal IndependentEditorContent? Pending { get; private set; }

    internal void Edit(string text)
    {
        text = IndependentEditorText.Normalize(text);
        edited = text == basis.Text ? null : (edited ?? basis).Edit(text);
    }

    internal IndependentEditorContent Prepare() => new((edited ?? basis).Encode(), Baseline.FileIdentity);

    internal void RequireBaseline(IndependentEditorContent current)
    {
        if (current.Sha256 != Baseline.Sha256 || current.FileIdentity != Baseline.FileIdentity)
            throw new IOException("文件已被外部修改或替换。草稿已保留，可重新读取原文件。");
    }

    internal void MarkUnknown(IndependentEditorContent attempted) => Pending = attempted;

    internal bool ConfirmByRead(IndependentEditorContent current)
    {
        if (Pending is not { } pending || pending.Sha256 != current.Sha256 ||
            pending.FileIdentity != current.FileIdentity) return false;
        Reset(current);
        return true;
    }

    internal void Reset(IndependentEditorContent content)
    {
        var decoded = IndependentEditorText.Read(content.Bytes);
        Baseline = content;
        basis = decoded;
        edited = null;
        Pending = null;
    }
}
