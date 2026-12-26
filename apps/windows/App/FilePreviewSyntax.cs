using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace Agent2SSHNative;

internal enum PreviewLanguage { Plain, Json, Yaml, Toml, Ini, Shell, Log, JavaScript, TypeScript, Python, Rust, Go, C, Cpp, Java, Kotlin, Swift }
internal enum PreviewToken { Comment, Keyword, String, Number, Literal, Key, Punctuation, Variable, Attribute,
    Timestamp, Trace, Debug, Info, Notice, Warn, Error, Fatal }

internal readonly record struct PreviewSpan(int Start, int Length, PreviewToken Token);

/// <summary>RichEdit represents each line ending with a single CR. Use original offsets for copying.</summary>
internal sealed class FilePreviewDocument
{
    private readonly List<int> foldedCrLf = [];
    internal string Original { get; }
    internal string Display { get; }

    internal FilePreviewDocument(string original)
    {
        Original = original;
        var display = new StringBuilder(original.Length);
        for (int i = 0; i < original.Length; i++)
        {
            char c = original[i];
            if (c is '\r' or '\n')
            {
                if (c == '\r' && i + 1 < original.Length && original[i + 1] == '\n')
                {
                    foldedCrLf.Add(display.Length);
                    i++;
                }
                display.Append('\r');
            }
            else display.Append(c);
        }
        Display = display.ToString();
    }

    internal string LexText() => Display.Replace('\r', '\n');

    internal string OriginalRange(int start, int end) => Original[OriginalOffset(start)..OriginalOffset(end)];

    private int OriginalOffset(int displayOffset)
    {
        int clamped = Math.Clamp(displayOffset, 0, Display.Length);
        int index = foldedCrLf.BinarySearch(clamped);
        return clamped + (index < 0 ? ~index : index);
    }
}

internal static class FilePreviewSyntax
{
    internal static PreviewLanguage Detect(string name)
    {
        name = name.ToLowerInvariant();
        switch (name)
        {
            case ".bashrc" or ".bash_profile" or ".bash_login" or ".bash_logout" or
                 ".profile" or ".zshrc" or ".zprofile" or ".zshenv" or ".zlogin" or ".zlogout" or ".kshrc":
                return PreviewLanguage.Shell;
            case "syslog" or "messages": return PreviewLanguage.Log;
            case ".editorconfig" or ".gitconfig": return PreviewLanguage.Ini;
        }
        int dot = name.LastIndexOf('.');
        if (dot < 0) return PreviewLanguage.Plain;
        var extension = name.AsSpan(dot + 1);
        if (name.AsSpan(0, dot).EndsWith(".log") && extension.IndexOfAnyExcept("0123456789-") < 0)
            return PreviewLanguage.Log;
        return extension switch
        {
            "json" => PreviewLanguage.Json,
            "yaml" or "yml" => PreviewLanguage.Yaml,
            "toml" => PreviewLanguage.Toml,
            "ini" or "cfg" or "properties" => PreviewLanguage.Ini,
            "sh" or "bash" or "zsh" or "ksh" => PreviewLanguage.Shell,
            "log" => PreviewLanguage.Log,
            "js" or "jsx" or "mjs" or "cjs" => PreviewLanguage.JavaScript,
            "ts" or "tsx" or "mts" or "cts" => PreviewLanguage.TypeScript,
            "py" or "pyi" => PreviewLanguage.Python,
            "rs" => PreviewLanguage.Rust,
            "go" => PreviewLanguage.Go,
            "c" or "h" => PreviewLanguage.C,
            "cc" or "cpp" or "cxx" or "hpp" or "hh" or "hxx" => PreviewLanguage.Cpp,
            "java" => PreviewLanguage.Java,
            "kt" or "kts" => PreviewLanguage.Kotlin,
            "swift" => PreviewLanguage.Swift,
            _ => PreviewLanguage.Plain
        };
    }

    internal static string Label(PreviewLanguage language) => language switch
    {
        PreviewLanguage.Plain => "纯文本",
        PreviewLanguage.Json => "JSON",
        PreviewLanguage.Yaml => "YAML",
        PreviewLanguage.Toml => "TOML",
        PreviewLanguage.Ini => "INI",
        PreviewLanguage.Log => "日志",
        PreviewLanguage.Cpp => "C++",
        _ => language.ToString()
    };

    private const string DoubleString = "\"(?:[^\"\\\\\\n]|\\\\[^\\n])*(?:\"|(?=\\n|\\z))";
    private const string SingleString = "'(?:[^'\\\\\\n]|\\\\[^\\n])*(?:'|(?=\\n|\\z))";
    private const string HashComment = @"\#[^\n]*";
    private const string Number = @"(?<!\w)[+-]?(?:0[xX][0-9a-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d[\d_]*)?)(?!\w)";
    private const string Punctuation = @"[{}\[\]():,;=]";
    private const string TripleQuoted = "\"\"\"[\\s\\S]*?(?:\"\"\"|\\z)";
    private const string SingleTripleQuoted = "'''[\\s\\S]*?(?:'''|\\z)";
    private const string BlockComment = @"/\*[\s\S]*?(?:\*/|\z)";
    private const string ConfigKey = @"[\p{L}\p{N}_./-]+";
    private const string ShellVariable = @"\$(?:\{[^}\n]*\}|[A-Za-z_]\w*|[\d?#!*@$\-])";

    private sealed record TokenRule(Regex Expression, PreviewToken[] Kinds);
    private static readonly ConcurrentDictionary<PreviewLanguage, TokenRule> rules = new();
    // Limit UI formatting work for dense or generated files while keeping the complete text visible.
    private const int MaxSpans = 8000;

    internal static PreviewSpan[] Highlight(string text, PreviewLanguage language, CancellationToken ct)
    {
        if (language == PreviewLanguage.Plain || text.Length == 0) return [];
        var rule = rules.GetOrAdd(language, BuildRule);
        var spans = new List<PreviewSpan>();
        try
        {
            var match = rule.Expression.Match(text);
            while (match.Success && spans.Count < MaxSpans)
            {
                ct.ThrowIfCancellationRequested();
                for (int i = 0; i < rule.Kinds.Length; i++)
                {
                    var group = match.Groups[i + 1];
                    if (!group.Success || group.Length == 0) continue;
                    spans.Add(new(group.Index, group.Length, rule.Kinds[i]));
                    break;
                }
                match = match.NextMatch();
            }
        }
        catch (RegexMatchTimeoutException) { }
        ct.ThrowIfCancellationRequested();
        return spans.ToArray();
    }

    private static TokenRule BuildRule(PreviewLanguage language)
    {
        var patterns = new List<string>();
        var kinds = new List<PreviewToken>();
        void Add(PreviewToken kind, string pattern)
        {
            patterns.Add($"({pattern})");
            kinds.Add(kind);
        }
        void Words(PreviewToken kind, string words) => Add(kind, @"\b(?:" + words.Replace(' ', '|') + @")\b");
        void Strings(string pattern = DoubleString) => Add(PreviewToken.String, pattern);
        void NumericValues() => Add(PreviewToken.Number, Number);

        switch (language)
        {
            case PreviewLanguage.Json:
                Add(PreviewToken.Key, DoubleString + @"(?=[ \t]*:)");
                Strings();
                Words(PreviewToken.Literal, "true false null");
                NumericValues();
                Add(PreviewToken.Punctuation, Punctuation);
                break;
            case PreviewLanguage.Yaml:
                Add(PreviewToken.Comment, HashComment);
                Add(PreviewToken.Key, $"(?:{DoubleString}|{SingleString}|{ConfigKey})(?=[ \\t]*:(?:[ \\t\\n]|$))");
                Strings(DoubleString + "|" + SingleString + @"|[|>][+-]?(?=[ \t]*(?:#|$))");
                Add(PreviewToken.Attribute, @"(?:[&*!][\w.-]+|^---(?=\s|$)|^\.\.\.(?=\s|$))");
                Add(PreviewToken.Literal, @"\b(?i:true|false|null|yes|no|on|off)\b");
                NumericValues();
                Add(PreviewToken.Punctuation, Punctuation);
                break;
            case PreviewLanguage.Toml:
                Add(PreviewToken.Comment, HashComment);
                Add(PreviewToken.Attribute, @"^\s*\[\[?[^\]\n]+\]\]?");
                Add(PreviewToken.Key, $"(?:{DoubleString}|{SingleString}|{ConfigKey})(?=[ \\t]*=)");
                Strings(TripleQuoted + "|" + SingleTripleQuoted + "|" + DoubleString + "|" + SingleString);
                Words(PreviewToken.Literal, "true false inf nan");
                NumericValues();
                Add(PreviewToken.Punctuation, Punctuation);
                break;
            case PreviewLanguage.Ini:
                Add(PreviewToken.Comment, @"^[ \t]*[#;][^\n]*|(?<=[ \t])[;#][^\n]*");
                Add(PreviewToken.Attribute, @"^[ \t]*\[[^\]\n]+\]");
                Add(PreviewToken.Key, ConfigKey + @"(?=[ \t]*[:=])");
                Strings(DoubleString + "|" + SingleString);
                Add(PreviewToken.Literal, @"\b(?i:true|false|yes|no|on|off)\b");
                NumericValues();
                Add(PreviewToken.Punctuation, @"[:=]");
                break;
            case PreviewLanguage.Shell:
                Add(PreviewToken.Attribute, @"\A#![^\n]*");
                Add(PreviewToken.Comment, @"(?<![\w$])#[^\n]*");
                Strings(@"'[^']*(?:'|\z)|" + DoubleString + "|`[^`]*`");
                Add(PreviewToken.Variable, ShellVariable);
                Add(PreviewToken.Key, @"\b[A-Za-z_]\w*(?==)");
                Words(PreviewToken.Keyword, "if then elif else fi for while until do done case esac in function select time export local readonly unset source set shift return break continue");
                Words(PreviewToken.Literal, "true false");
                NumericValues();
                Add(PreviewToken.Punctuation, @"[|&;<>]");
                break;
            case PreviewLanguage.Log:
                Add(PreviewToken.Timestamp, @"^[ \t]*\[?(?:\d{4}-\d\d-\d\d(?:[T ]\d\d:\d\d:\d\d(?:[.,]\d+)?(?:Z|[+-]\d\d:?\d\d)?)?|\d\d:\d\d:\d\d(?:[.,]\d+)?|[A-Z][a-z]{2} +\d{1,2} +\d\d:\d\d:\d\d)");
                Strings(DoubleString + "|" + SingleString);
                Add(PreviewToken.Key, @"\b[\w.-]+(?==)");
                Words(PreviewToken.Trace, "TRACE TRC");
                Words(PreviewToken.Debug, "DEBUG DBG");
                Words(PreviewToken.Info, "INFO INFORMATION INF");
                Words(PreviewToken.Notice, "NOTICE NOTE");
                Words(PreviewToken.Warn, "WARN WARNING WRN");
                Words(PreviewToken.Error, "ERROR ERR SEVERE");
                Words(PreviewToken.Fatal, "FATAL CRITICAL CRIT ALERT EMERG EMERGENCY PANIC");
                NumericValues();
                break;
            case PreviewLanguage.Python:
                Add(PreviewToken.Comment, HashComment);
                Add(PreviewToken.Attribute, @"@[\p{L}_][\w.]*");
                Strings($"(?i:[rfbu]{{0,2}})(?:{TripleQuoted}|{SingleTripleQuoted}|{DoubleString}|{SingleString})");
                Words(PreviewToken.Keyword, "and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return try while with yield");
                Words(PreviewToken.Literal, "True False None");
                NumericValues();
                Add(PreviewToken.Punctuation, Punctuation);
                break;
            default:
                Add(PreviewToken.Comment, @"//[^\n]*|" + BlockComment);
                if (language is PreviewLanguage.C or PreviewLanguage.Cpp)
                    Add(PreviewToken.Attribute, @"^[ \t]*#[ \t]*[A-Za-z_]\w*");
                if (language is PreviewLanguage.Java or PreviewLanguage.Kotlin or PreviewLanguage.Swift)
                    Add(PreviewToken.Attribute, @"@[\p{L}_][\w.]*");
                if (language == PreviewLanguage.Rust)
                    Add(PreviewToken.Attribute, @"#!?\[[^\]\n]*\]|'[\p{L}_]\w*(?![\w'])");
                var quoted = DoubleString + "|" + SingleString;
                if (language is PreviewLanguage.Kotlin or PreviewLanguage.Swift or PreviewLanguage.Java)
                    quoted = TripleQuoted + "|" + quoted;
                if (language is PreviewLanguage.JavaScript or PreviewLanguage.TypeScript or PreviewLanguage.Go)
                    quoted = "`[\\s\\S]*?(?:`|\\z)|" + quoted;
                Strings(quoted);
                Words(PreviewToken.Keyword, SourceKeywords(language));
                Words(PreviewToken.Literal, "true false null nil NULL undefined NaN Infinity iota");
                NumericValues();
                Add(PreviewToken.Punctuation, Punctuation);
                break;
        }
        return new(new Regex(string.Join("|", patterns),
            RegexOptions.CultureInvariant | RegexOptions.Multiline, TimeSpan.FromSeconds(1)), kinds.ToArray());
    }

    private static string SourceKeywords(PreviewLanguage language) => language switch
    {
        PreviewLanguage.JavaScript or PreviewLanguage.TypeScript => "abstract arguments as async await break case catch class const continue debugger declare default delete do else enum export extends finally for from function get if implements import in infer instanceof interface keyof let module namespace new of package private protected public readonly return satisfies set static super switch this throw try type typeof var void while with yield",
        PreviewLanguage.Rust => "as async await break const continue crate dyn else enum extern fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait type unsafe use where while",
        PreviewLanguage.Go => "break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var",
        PreviewLanguage.C => "auto break case char const continue default do double else enum extern float for goto if inline int long register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while _Bool _Complex _Imaginary _Alignas _Alignof _Atomic _Generic _Noreturn _Static_assert _Thread_local",
        PreviewLanguage.Cpp => "alignas alignof and and_eq asm auto bitand bitor bool break case catch char char8_t char16_t char32_t class compl concept const consteval constexpr constinit const_cast continue co_await co_return co_yield decltype default delete do double dynamic_cast else enum explicit export extern final float for friend goto if inline int long mutable namespace new noexcept not not_eq nullptr operator or or_eq override private protected public register reinterpret_cast requires return short signed sizeof static static_assert static_cast struct switch template this thread_local throw try typedef typeid typename union unsigned using virtual void volatile wchar_t while xor xor_eq",
        PreviewLanguage.Java => "abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public record return sealed short static strictfp super switch synchronized this throw throws transient try var void volatile while yield permits",
        PreviewLanguage.Kotlin => "abstract actual annotation as break by catch class companion const constructor continue crossinline data do else enum expect external final finally for fun get if import in infix init inline inner interface internal is lateinit noinline object open operator out override package private protected public reified return sealed set super suspend tailrec this throw try typealias typeof val var vararg when where while",
        PreviewLanguage.Swift => "associatedtype async await actor any some as break case catch class continue default defer deinit do else enum extension fallthrough fileprivate for func guard if import in init inout internal is let open operator private protocol public repeat rethrows return static struct subscript super switch throw throws try typealias var where while",
        _ => throw new ArgumentException("Unsupported preview grammar", nameof(language))
    };
}
