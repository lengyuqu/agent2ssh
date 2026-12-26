import Foundation

/// Ordered lexical rules for the additional preview formats. The earliest
/// match wins; ordering puts comments and strings ahead of the words in them.
enum PreviewSyntaxRules {
    struct Grammar: Sendable {
        private let expression: NSRegularExpression
        private let kinds: [PreviewTokenKind]
        // Dense generated files remain readable without formatting every token.
        private static let spanLimit = 16_000

        fileprivate init(_ rules: [Rule]) {
            kinds = rules.map(\.0)
            let pattern = rules.map { "(" + $0.1 + ")" }.joined(separator: "|")
            do {
                expression = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
            } catch {
                preconditionFailure("Invalid file preview grammar: \(error)")
            }
        }

        func scan(_ text: String, cancellation: PreviewHighlightCancellation) throws -> [PreviewHighlightSpan] {
            var spans: [PreviewHighlightSpan] = []
            let range = NSRange(location: 0, length: text.utf16.count)
            expression.enumerateMatches(in: text, options: [.reportProgress], range: range) { match, _, stop in
                if cancellation.isCancelled() || spans.count >= Self.spanLimit {
                    stop.pointee = true
                    return
                }
                guard let match else { return }
                for (index, kind) in kinds.enumerated() {
                    let range = match.range(at: index + 1)
                    if range.location != NSNotFound {
                        spans.append(.init(location: range.location, length: range.length, kind: kind))
                        break
                    }
                }
            }
            if cancellation.isCancelled() { throw CancellationError() }
            return spans
        }
    }

    fileprivate typealias Rule = (PreviewTokenKind, String)

    private static let hashComment: Rule = (.comment, #"#[^\r\n]*"#)
    private static let slashComment: Rule = (.comment, #"//[^\r\n]*"#)
    private static let dashComment: Rule = (.comment, #"--[^\r\n]*"#)
    private static let blockComment: Rule = (.comment, #"/\*[\s\S]*?(?:\*/|\z)"#)
    private static let markupComment: Rule = (.comment, #"<!--[\s\S]*?(?:-->|\z)"#)
    private static let quoted: Rule = (.string, #""(?:\\[^\r\n]|[^"\\\r\n])*+"|'(?:\\[^\r\n]|[^'\\\r\n])*+'"#)
    private static let number: Rule = (.number,
        #"(?<![\w.])(?:0[xX][0-9A-Fa-f]++|[0-9]++(?:\.[0-9]++)?(?:[eE][+-]?[0-9]++)?)(?![\w.])"#)
    private static let punctuation: Rule = (.punctuation, #"[{}\[\](),:;=<>+*/!|&%-]"#)
    private static let shellVariable: Rule = (.variable, #"\$(?:\{[^}\r\n]*+\}|[\p{L}_][\w:]*|\d+|[?#!*@$\-])"#)

    private static func words(_ kind: PreviewTokenKind, _ words: String, ignoreCase: Bool = false) -> Rule {
        let alternatives = words.split(whereSeparator: \.isWhitespace).joined(separator: "|")
        let group = ignoreCase ? "(?i:" : "(?:"
        return (kind, #"\b"# + group + alternatives + #")\b"#)
    }

    private static var markup: [Rule] {
        [
            markupComment,
            (.string, #"<!\[CDATA\[[\s\S]*?(?:\]\]>|\z)"#),
            (.keyword, #"<[!?][\p{L}][\w:-]*|</?[\p{L}_][\w:.-]*"#),
            (.attribute, #"(?<![\w:.-])[\p{L}_:][\w:.-]*+(?=[\t ]*=)"#),
            quoted,
            (.literal, #"&(?:#[xX]?[0-9A-Fa-f]+|[\p{L}][\w.-]*);"#),
            (.punctuation, #"[/?!]?>|="#)
        ]
    }

    private static var styleSheet: [Rule] {
        [
            blockComment, quoted,
            (.keyword, #"@[\p{L}_-][\w-]*"#),
            (.key, #"(?<![\w.#:-])(?:--)?[\p{L}_][\w-]{0,255}+(?=[\t ]*:(?!:)(?:[\t ]|[^;{}\r\n]{0,256}(?:[;}]|$)))"#),
            (.literal, #"#[0-9A-Fa-f]{3,8}\b|!important\b"#),
            (.number, #"(?<![\w-])[+-]?(?:[0-9]*+\.[0-9]++|[0-9]++)(?:[a-zA-Z]++|%)?"#),
            (.attribute, #"[.#][\p{L}_-][\w-]*"#),
            punctuation
        ]
    }

    static let grammars: [PreviewLanguage: Grammar] = [
        .markdown: Grammar([
            markupComment,
            (.string, #"^[\t ]{0,3}(?:\x60{3,}|~~~+)[^\r\n]*(?:\r\n|\r|\n|$)[\s\S]*?(?:^[\t ]{0,3}(?:\x60{3,}|~~~+)[\t ]*$|\z)"#),
            (.keyword, #"^[\t ]{0,3}#{1,6}[\t ]+[^\r\n]*"#),
            (.keyword, #"^[\t ]{0,3}(?:>|[-+*](?=[\t ])|[0-9]+[.)](?=[\t ]))|^[\t ]{0,3}(?:=+|-{2,})[\t ]*$"#),
            (.string, #"\x60[^\x60\r\n]+\x60"#),
            (.attribute, #"!?\[[^\]\r\n]*\]\([^)\r\n]+\)"#),
            (.literal, #"\*\*[^*\r\n]+\*\*|__[^_\r\n]+__|\*[^*\r\n]+\*|_[^_\r\n]+_"#)
        ]),
        .html: Grammar(markup),
        .xml: Grammar(markup),
        .css: Grammar(styleSheet),
        .scss: Grammar([slashComment, (.variable, #"\$[\p{L}_-][\w-]*"#)] + styleSheet),
        .less: Grammar([
            slashComment,
            (.variable, #"@[\p{L}_-][\w-]*(?=[\t ]*:)|@(?!(?:media|import|supports|layer|keyframes|font-face|container|page)\b)[\p{L}_-][\w-]*"#)
        ] + styleSheet),
        .sql: Grammar([
            dashComment, blockComment,
            (.string, #"'(?:''|[^'\r\n])*+'|"(?:""|[^"\r\n])*+"|\x60[^\x60\r\n]+\x60"#),
            words(.keyword, """
                select from where group by order having limit offset fetch join inner outer left right full cross on
                as distinct union intersect except with recursive insert into values update set delete create alter drop
                table view index database primary foreign key constraint references unique check default returning
                begin commit rollback transaction case when then else end and or not in exists is like between asc desc
                over partition row rows filter count sum min max avg coalesce cast explain truncate grant revoke
                """, ignoreCase: true),
            words(.literal, "true false null unknown", ignoreCase: true),
            (.variable, #"\$\d+|(?<!:):[\p{L}_]\w*"#), number, punctuation
        ]),
        .powershell: Grammar([
            (.comment, #"<#[\s\S]*?(?:#>|\z)"#), hashComment,
            (.string, #"@"[\t ]*\r?\n[\s\S]*?(?:^"@|\z)|@'[\t ]*\r?\n[\s\S]*?(?:^'@|\z)"#),
            (.string, #""(?:\x60[^\r\n]|[^"\x60\r\n])*+"|'(?:''|[^'\r\n])*+'"#),
            (.literal, #"(?i:\$(?:true|false|null)\b)"#), shellVariable,
            words(.keyword, "begin break catch class continue data do dynamicparam else elseif end enum exit filter finally for foreach from function if in param process return switch throw trap try until using var while", ignoreCase: true),
            (.keyword, #"\b[A-Za-z]+-(?:[A-Za-z][\w-]*)\b"#),
            (.attribute, #"\[[\p{L}_][\w.]*\]|(?<!\w)-[A-Za-z][\w-]*"#), number, punctuation
        ]),
        .csharp: Grammar([
            slashComment, blockComment,
            (.keyword, #"^[\t ]*#[\t ]*(?:if|elif|else|endif|define|undef|region|endregion|pragma|nullable|warning|error|line)\b"#),
            (.string, #"\$?@\"(?:\"\"|[^\"])*+\"|@\$\"(?:\"\"|[^\"])*+\"|\$?\"\"\"[\s\S]*?(?:\"\"\"|\z)"#),
            (.string, #"\$"(?:\\[^\r\n]|[^"\\\r\n])*+""#), quoted,
            words(.keyword, """
                as async await base bool break byte case catch char checked class const continue decimal default delegate
                do double else enum event explicit extern file finally fixed float for foreach from get global goto if
                implicit in init int interface internal is let lock long namespace new object operator out override params
                partial private protected public readonly record ref required return sbyte sealed set short sizeof stackalloc
                static string struct switch this throw try typeof uint ulong unchecked unmanaged unsafe ushort using var
                virtual void volatile when where while with yield
                """),
            words(.literal, "true false null"), number, punctuation
        ]),
        .php: Grammar([
            slashComment, blockComment, hashComment, quoted, shellVariable,
            (.keyword, #"<\?(?:php|=)?|\?>"#),
            words(.keyword, """
                abstract as break case catch class clone const continue declare default do echo else elseif empty enum
                extends final finally fn for foreach function global if implements include include_once instanceof
                interface match namespace new print private protected public readonly require require_once return static
                switch throw trait try unset use var while yield
                """, ignoreCase: true),
            words(.literal, "true false null", ignoreCase: true), number, punctuation
        ]),
        .ruby: Grammar([
            (.comment, #"^=begin\b[\s\S]*?(?:^=end\b[^\r\n]*|\z)"#), hashComment, quoted,
            (.variable, #"[@$]@?[\p{L}_]\w*"#),
            (.literal, #"(?<!:):[\p{L}_]\w*[?!]?"#),
            words(.keyword, """
                alias and begin break case class def defined do else elsif end ensure for if in module next not or
                redo rescue retry return self super then undef unless until when while yield require require_relative
                """),
            words(.literal, "true false nil"), number, punctuation
        ]),
        .lua: Grammar([
            (.comment, #"--\[\[[\s\S]*?(?:\]\]|\z)"#), dashComment,
            (.string, #"\[\[[\s\S]*?(?:\]\]|\z)"#), quoted,
            words(.keyword, "and break do else elseif end for function goto if in local not or repeat return then until while"),
            words(.literal, "true false nil"), number, punctuation
        ]),
        .perl: Grammar([
            hashComment, quoted,
            (.variable, #"[$@%](?:\{[^}\r\n]*+\}|[\p{L}_][\w:]*|\d+)"#),
            words(.keyword, "my our state local sub package use no require if elsif else unless given when for foreach while until do next last redo return die warn print say"),
            words(.literal, "undef"), number, punctuation
        ]),
        .r: Grammar([
            hashComment, quoted, (.attribute, #"\x60[^\x60\r\n]+\x60"#),
            words(.keyword, "function if else for in while repeat next break return library"),
            words(.literal, "TRUE FALSE NULL NA NA_integer_ NA_real_ NA_character_ NA_complex_ NaN Inf"),
            (.punctuation, #"<<-|->>|<-|->|:::{0,1}"#), number, punctuation
        ]),
        .scala: Grammar([
            slashComment, blockComment,
            (.string, #"(?:s|f|raw)?"""[\s\S]*?(?:"""|\z)"#),
            (.attribute, #"@[\p{L}_]\w*"#), quoted,
            words(.keyword, """
                abstract as case catch class def derives do else end enum export extends extension final finally for
                given if implicit import infix inline lazy match new object opaque open override package private protected
                return sealed super then this throw trait transparent try type using val var while with yield
                """),
            words(.literal, "true false null"), number, punctuation
        ]),
        .dart: Grammar([
            slashComment, blockComment,
            (.string, #"[rR]?(?:"""[\s\S]*?(?:"""|\z)|'''[\s\S]*?(?:'''|\z))"#),
            (.attribute, #"@[\p{L}_]\w*"#), quoted,
            words(.keyword, """
                abstract as assert async await break case catch class const continue covariant default deferred do
                dynamic else enum export extends extension external factory final finally for get hide if implements
                import in interface is late library mixin new on operator part required rethrow return sealed set
                show static super switch sync this throw try typedef var void while with yield
                """),
            words(.literal, "true false null"), number, punctuation
        ]),
        .graphql: Grammar([
            hashComment, (.string, #""""[\s\S]*?(?:"""|\z)"#), quoted,
            (.variable, #"\$[\p{L}_]\w*"#), (.attribute, #"@[\p{L}_]\w*"#),
            words(.keyword, "query mutation subscription fragment on schema scalar type interface union enum input directive extend implements repeatable"),
            words(.literal, "true false null"), (.key, #"\b[\p{L}_]\w*+(?=[\t ]*:)"#),
            number, punctuation
        ]),
        .protobuf: Grammar([
            slashComment, blockComment, quoted,
            words(.keyword, """
                syntax edition import weak public package option message enum service rpc returns stream extend
                extensions reserved to max oneof map optional required repeated group double float int32 int64
                uint32 uint64 sint32 sint64 fixed32 fixed64 sfixed32 sfixed64 bool string bytes
                """),
            words(.literal, "true false inf nan"), number, punctuation
        ]),
        .dockerfile: Grammar([
            (.comment, #"^[\t ]*#[^\r\n]*"#), quoted, shellVariable,
            (.keyword, #"(?i:^[\t ]*(?:FROM|RUN|CMD|LABEL|MAINTAINER|EXPOSE|ENV|ADD|COPY|ENTRYPOINT|VOLUME|USER|WORKDIR|ARG|ONBUILD|STOPSIGNAL|HEALTHCHECK|SHELL)\b)"#),
            words(.keyword, "as", ignoreCase: true), (.attribute, #"--[\w-]+"#),
            number, punctuation
        ]),
        .makefile: Grammar([
            hashComment, quoted,
            (.variable, #"\$\([^)\r\n]*+\)|\$\{[^}\r\n]*+\}|\$[@<^?*%+|$]"#),
            (.keyword, #"^[\t ]*(?:-?include|sinclude|ifeq|ifneq|ifdef|ifndef|else|endif|define|endef|override|export|unexport|vpath)\b"#),
            (.key, #"^[ ]*[\p{L}_.][\w./-]*(?=[\t ]*(?:::?=|\?=|\+=|=(?!=)|:(?![:=])))"#),
            number, punctuation
        ]),
        .cmake: Grammar([
            (.comment, #"#\[\[[\s\S]*?(?:\]\]|\z)"#), hashComment, quoted, shellVariable,
            (.keyword, #"\b[\p{L}_]\w*+(?=[\t ]*\()"#),
            words(.literal, "ON OFF YES NO TRUE FALSE", ignoreCase: true),
            number, punctuation
        ]),
        .conf: Grammar([
            hashComment, (.comment, #"^[\t ]*;[^\r\n]*"#), quoted,
            (.attribute, #"^[\t ]*\[[^\]\r\n]+\]"#), shellVariable,
            (.key, #"^[\t ]*[\p{L}_][\w.-]*(?=[\t ]*=|[\t ]+\S)"#),
            words(.literal, "true false on off yes no", ignoreCase: true),
            number, punctuation
        ])
    ]
}
