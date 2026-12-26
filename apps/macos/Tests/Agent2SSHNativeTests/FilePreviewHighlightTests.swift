import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

// MARK: - Helpers

private func tokenize(_ text: String, _ language: PreviewLanguage,
                      cancellation: PreviewHighlightCancellation = .none) throws -> [PreviewHighlightSpan] {
    try PreviewSyntax.tokenize(text: text, language: language, cancellation: cancellation).spans
}

private func utf16Range(of needle: String, in text: String, occurrence: Int = 0) -> NSRange? {
    let ns = text as NSString
    var search = NSRange(location: 0, length: ns.length)
    var found: NSRange?
    for _ in 0...occurrence {
        guard search.location + search.length <= ns.length else { return nil }
        found = ns.range(of: needle, options: [], range: search)
        guard let current = found else { return nil }
        let next = current.location + max(current.length, 1)
        search = NSRange(location: next, length: ns.length - next)
    }
    return found
}

private func kind(of needle: String, occurrence: Int = 0, in text: String,
                  spans: [PreviewHighlightSpan]) -> PreviewTokenKind? {
    guard let range = utf16Range(of: needle, in: text, occurrence: occurrence) else { return nil }
    let end = range.location + range.length
    for span in spans where span.location <= range.location && span.location + span.length >= end {
        return span.kind
    }
    return .plain
}

private func expectKind(_ needle: String, _ expected: PreviewTokenKind, occurrence: Int = 0,
                        in text: String, spans: [PreviewHighlightSpan],
                        sourceLocation: SourceLocation = #_sourceLocation) {
    let actual = kind(of: needle, occurrence: occurrence, in: text, spans: spans)
    #expect(actual == expected,
            "\(needle) 应为 \(expected.rawValue)，实际 \(actual?.rawValue ?? "nil")",
            sourceLocation: sourceLocation)
}

private func expectWellFormed(_ spans: [PreviewHighlightSpan], text: String,
                              sourceLocation: SourceLocation = #_sourceLocation) {
    let length = (text as NSString).length
    var cursor = 0
    for span in spans {
        #expect(span.kind != .plain, sourceLocation: sourceLocation)
        #expect(span.length > 0 && span.location >= cursor && span.location + span.length <= length,
                "span 越界或重叠：\(span)（长度 \(length)，前一项结束 \(cursor)）",
                sourceLocation: sourceLocation)
        cursor = span.location + span.length
    }
}

private func rgb(_ color: NSColor) -> PreviewRGB {
    let converted = color.usingColorSpace(.sRGB) ?? color
    func byte(_ value: CGFloat) -> UInt8 { UInt8(max(0, min(255, Int((value * 255).rounded())))) }
    return PreviewRGB(byte(converted.redComponent), byte(converted.greenComponent), byte(converted.blueComponent))
}

private func expectRGBClose(_ a: PreviewRGB, _ b: PreviewRGB,
                            sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(abs(Int(a.r) - Int(b.r)) <= 1 && abs(Int(a.g) - Int(b.g)) <= 1
            && abs(Int(a.b) - Int(b.b)) <= 1,
            "颜色 \(a) 与 \(b) 不一致", sourceLocation: sourceLocation)
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

private final class LockedStamps: @unchecked Sendable {
    private let lock = NSLock()
    private var gaps: [Duration] = []
    func add(_ gap: Duration) { lock.lock(); gaps.append(gap); lock.unlock() }
    var maxMilliseconds: Double {
        lock.lock(); defer { lock.unlock() }
        let maxGap = gaps.max() ?? .zero
        let components = maxGap.components
        return Double(components.seconds) * 1000
            + Double(components.attoseconds) / 1_000_000_000_000_000
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

/// A valid single-line JSON document just under the 1 MiB preview cap. Used to
/// exercise the worst case (large and one very long line) without touching the
/// filesystem.
private func nearLimitJSONLine(targetBytes: Int = 1_048_400) -> String {
    var text = "{\"items\":["
    var index = 0
    let item = { (i: Int) in "{\"id\":\(i),\"name\":\"中文😀 item \(i)\",\"active\":true,\"value\":-1.25e3}," }
    let suffix = "{}]}"
    while text.utf8.count + 48 + suffix.utf8.count < targetBytes {
        text += item(index)
        index += 1
    }
    text += "{}]}"
    return text
}

// MARK: - Language detection

@Suite struct PreviewLanguageDetectionTests {
    @Test func everySupportedExtensionSelectsItsGrammar() {
        let expectations: [(String, PreviewLanguage)] = [
            ("data.json", .json), ("CONFIG.JSON", .json),
            ("compose.yml", .yaml), ("config.yaml", .yaml),
            ("Cargo.toml", .toml),
            ("settings.ini", .ini), ("settings.cfg", .ini), ("app.properties", .ini),
            (".editorconfig", .ini), (".gitconfig", .ini),
            ("deploy.sh", .shell), ("run.bash", .shell), ("rc.zsh", .shell), ("env.ksh", .shell),
            (".bashrc", .shell), (".zshrc", .shell), (".profile", .shell),
            (".bash_profile", .shell), (".zprofile", .shell),
            ("app.log", .log), ("syslog", .log), ("messages", .log),
            ("app.log.1", .log), ("app.log.2026-12-25", .log),
            ("app.js", .javascript), ("view.jsx", .javascript), ("mod.mjs", .javascript),
            ("legacy.cjs", .javascript),
            ("app.ts", .typescript), ("view.tsx", .typescript), ("types.mts", .typescript),
            ("main.py", .python), ("stub.pyi", .python),
            ("lib.rs", .rust), ("main.go", .go),
            ("main.c", .c), ("main.h", .c),
            ("main.cc", .cpp), ("main.cpp", .cpp), ("main.cxx", .cpp), ("main.hpp", .cpp),
            ("Main.java", .java), ("App.kt", .kotlin), ("build.kts", .kotlin),
            ("Model.swift", .swift),
            ("notes.md", .markdown), ("notes.markdown", .markdown), ("index.html", .html),
            ("main.css", .css), ("main.scss", .scss), ("main.less", .less),
            ("index.htm", .html), ("metadata.xml", .xml), ("icon.svg", .xml),
            ("query.sql", .sql), ("Task.PS1", .powershell), ("Module.psm1", .powershell),
            ("Class.cs", .csharp), ("app.php", .php), ("script.rb", .ruby),
            ("tool.lua", .lua), ("script.pl", .perl), ("Lib.pm", .perl), ("viz.R", .r),
            ("Main.scala", .scala), ("main.dart", .dart), ("query.graphql", .graphql),
            ("schema.gql", .graphql), ("msg.proto", .protobuf),
            ("Dockerfile", .dockerfile), ("Dockerfile.dev", .dockerfile), ("app.DOCKERFILE", .dockerfile),
            ("Makefile", .makefile), ("GNUmakefile", .makefile), ("target.mk", .makefile),
            ("CMakeLists.txt", .cmake), ("config.cmake", .cmake), ("nginx.conf", .conf)
        ]
        for (name, language) in expectations {
            #expect(PreviewLanguage.detect(fileName: name) == language, "\(name) 应识别为 \(language.rawValue)")
        }
    }

    @Test func unknownAndLooselyNamedConfigurationStayPlain() {
        for name in ["app.env", ".env", "notes.txt", "README", ".gitignore", "archive.tar.gz",
                     "config.yaml.bak", "app.log.gz", ".npmrc", "custom"] {
            #expect(PreviewLanguage.detect(fileName: name) == .plain, "\(name) 应保持纯文本")
        }
    }

    @Test func eachConfigurationFamilyKeepsItsOwnGrammar() {
        let yaml = PreviewLanguage.detect(fileName: "service.yml")
        let toml = PreviewLanguage.detect(fileName: "service.toml")
        let ini = PreviewLanguage.detect(fileName: "service.ini")
        let json = PreviewLanguage.detect(fileName: "service.json")
        let conf = PreviewLanguage.detect(fileName: "service.conf")
        #expect(Set([yaml, toml, ini, json, conf]).count == 5)
        #expect(conf == .conf)
    }
}

// MARK: - Tokenizers

@Suite struct PreviewHighlightTokenTests {
    @Test func jsonKeysStringsNumbersAndLiterals() throws {
        let text = """
        {
          "name": "中文😀 value",
          "count": 42,
          "ratio": -1.5e+3,
          "ok": true,
          "missing": null,
          "nested": {"key": "true 123 // not comment"},
          "slogan"
          : "plain"
        }
        """
        let spans = try tokenize(text, .json)
        expectWellFormed(spans, text: text)
        expectKind("\"name\"", .key, in: text, spans: spans)
        expectKind("\"中文😀 value\"", .string, in: text, spans: spans)
        expectKind("42", .number, in: text, spans: spans)
        expectKind("-1.5e+3", .number, in: text, spans: spans)
        expectKind("true", .literal, in: text, spans: spans)
        expectKind("null", .literal, in: text, spans: spans)
        expectKind("\"key\"", .key, in: text, spans: spans)
        expectKind("\"slogan\"", .key, in: text, spans: spans)
        expectKind("\"plain\"", .string, in: text, spans: spans)
        expectKind("// not comment", .string, in: text, spans: spans)
        expectKind("{", .punctuation, in: text, spans: spans)
        #expect(try PreviewSyntax.tokenize(text: text, language: .json).spans == spans)
    }

    @Test func yamlMappingsQuotesCommentsAndBlockScalars() throws {
        let text = """
        # 顶部注释
        server:
          host: "127.0.0.1"   # 行尾注释
          port: 8080
          enabled: true
          name: 中文服务 😀
          hash: "a # b"
          list:
            - alpha
            - beta
          quoted: 'it''s fine'
          block: |
            line one 中文
            # not a comment
          anchor: &base
          ref: *base
          tag: !!str value
        ---
        """
        let spans = try tokenize(text, .yaml)
        expectWellFormed(spans, text: text)
        expectKind("# 顶部注释", .comment, in: text, spans: spans)
        expectKind("server", .key, in: text, spans: spans)
        expectKind("\"127.0.0.1\"", .string, in: text, spans: spans)
        expectKind("# 行尾注释", .comment, in: text, spans: spans)
        expectKind("8080", .number, in: text, spans: spans)
        expectKind("true", .literal, in: text, spans: spans)
        expectKind("中文服务", .string, in: text, spans: spans)
        expectKind("😀", .string, in: text, spans: spans)
        expectKind("\"a # b\"", .string, in: text, spans: spans)
        expectKind("-", .punctuation, in: text, spans: spans)
        expectKind("alpha", .string, in: text, spans: spans)
        expectKind("'it''s fine'", .string, in: text, spans: spans)
        expectKind("|", .keyword, in: text, spans: spans)
        expectKind("line one 中文", .string, in: text, spans: spans)
        expectKind("# not a comment", .string, in: text, spans: spans)
        expectKind("&base", .attribute, in: text, spans: spans)
        expectKind("*base", .attribute, in: text, spans: spans)
        expectKind("!!str", .attribute, in: text, spans: spans)
        expectKind("---", .keyword, in: text, spans: spans)
    }

    @Test func tomlTablesValuesMultilineStringsAndContinuationArrays() throws {
        let text = """
        # comment
        title = "TOML 示例 😀"
        [server]
        host = "127.0.0.1"
        ports = [
          80,
          443,
        ]
        enabled = true
        count = 1_000
        ratio = -3.14
        created = 1979-05-27T07:32:00Z
        literal = 'C:\\path'
        block = \"\"\"
        multi
        line # not comment
        \"\"\"
        inline = { key = "value", inner = 2 }
        [[products]]
        name = "Hammer"
        """
        let spans = try tokenize(text, .toml)
        expectWellFormed(spans, text: text)
        expectKind("# comment", .comment, in: text, spans: spans)
        expectKind("title", .key, in: text, spans: spans)
        expectKind("\"TOML 示例 😀\"", .string, in: text, spans: spans)
        expectKind("server", .key, in: text, spans: spans)
        expectKind("host", .key, in: text, spans: spans)
        expectKind("80", .number, in: text, spans: spans)
        expectKind("443", .number, in: text, spans: spans)
        expectKind("true", .literal, in: text, spans: spans)
        expectKind("1_000", .number, in: text, spans: spans)
        expectKind("-3.14", .number, in: text, spans: spans)
        expectKind("1979-05-27T07:32:00Z", .number, in: text, spans: spans)
        expectKind("'C:\\path'", .string, in: text, spans: spans)
        expectKind("\"\"\"\nmulti\nline # not comment\n\"\"\"", .string, in: text, spans: spans)
        expectKind("key", .key, in: text, spans: spans)
        expectKind("\"value\"", .string, in: text, spans: spans)
        expectKind("inner", .key, in: text, spans: spans)
        expectKind("products", .key, in: text, spans: spans)
    }

    @Test func iniSectionsKeysAndComments() throws {
        let text = """
        ; comment
        # hash comment
        [server]
        host = 127.0.0.1 ; trailing
        port: 8080
        name = "中文 😀"
        enabled = true
        tokens = ${TOKEN}
        path = /a#b ; real comment
        """
        let spans = try tokenize(text, .ini)
        expectWellFormed(spans, text: text)
        expectKind("; comment", .comment, in: text, spans: spans)
        expectKind("# hash comment", .comment, in: text, spans: spans)
        expectKind("server", .key, in: text, spans: spans)
        expectKind("host", .key, in: text, spans: spans)
        expectKind("127.0.0.1", .number, in: text, spans: spans)
        expectKind("; trailing", .comment, in: text, spans: spans)
        expectKind("port", .key, in: text, spans: spans)
        expectKind("8080", .number, in: text, spans: spans)
        expectKind("\"中文 😀\"", .string, in: text, spans: spans)
        expectKind("true", .literal, in: text, spans: spans)
        expectKind("${TOKEN}", .variable, in: text, spans: spans)
        expectKind("/a#b", .plain, in: text, spans: spans)
        expectKind("; real comment", .comment, in: text, spans: spans)
        expectKind("[", .punctuation, in: text, spans: spans)
    }

    @Test func shellKeywordsVariablesStringsAndComments() throws {
        let text = """
        #!/bin/bash
        # 注释
        set -e
        NAME="世界 😀"
        count=42
        if [ "$NAME" = "世界 😀" ]; then
          echo "hello ${NAME} and $USER!" # trailing
          printf '%s\\n' 'single $notvar # not comment'
        fi
        foo#bar
        """
        let spans = try tokenize(text, .shell)
        expectWellFormed(spans, text: text)
        expectKind("#!/bin/bash", .comment, in: text, spans: spans)
        expectKind("# 注释", .comment, in: text, spans: spans)
        expectKind("set", .keyword, in: text, spans: spans)
        expectKind("NAME", .variable, in: text, spans: spans)
        expectKind("\"世界 😀\"", .string, in: text, spans: spans)
        expectKind("count", .variable, in: text, spans: spans)
        expectKind("42", .number, in: text, spans: spans)
        expectKind("if", .keyword, in: text, spans: spans)
        expectKind("$NAME", .variable, in: text, spans: spans)
        expectKind("then", .keyword, in: text, spans: spans)
        expectKind("echo", .keyword, in: text, spans: spans)
        expectKind("${NAME}", .variable, in: text, spans: spans)
        expectKind("$USER", .variable, in: text, spans: spans)
        expectKind("# trailing", .comment, in: text, spans: spans)
        expectKind("printf", .keyword, in: text, spans: spans)
        expectKind("'single $notvar # not comment'", .string, in: text, spans: spans)
        expectKind("fi", .keyword, in: text, spans: spans)
        expectKind("foo#bar", .plain, in: text, spans: spans)
        expectKind("[", .punctuation, in: text, spans: spans)
    }

    @Test func logLevelsTimestampsAndQuotedText() throws {
        let text = """
        2026-12-25T22:00:00.123Z TRACE start
        2026-12-25 22:00:01 DEBUG debug 中文 😀
        Dec 25 22:00:02 host app[123]: [INFO] ready
        Dec  1 22:00:03 host app: level=notice notice
        2026-12-25T22:00:04+08:00 WARN disk
        ERROR failed
        level=error lowercase marker
        [error] bracket lowercase
        2026-12-25 22:00:05 FATAL boom
        2026-12-25 22:00:06 CRITICAL crit
        2026-12-25 22:00:07 NOTICE note
        2026-12-25 22:00:08 WARNING warn
        2026-12-25 22:00:09 ERR err
        2026-12-25 22:00:10 INFO "ERROR inside quotes is text"
        """
        let spans = try tokenize(text, .log)
        expectWellFormed(spans, text: text)
        expectKind("2026-12-25T22:00:00.123Z", .timestamp, in: text, spans: spans)
        expectKind("Dec 25 22:00:02", .timestamp, in: text, spans: spans)
        expectKind("Dec  1 22:00:03", .timestamp, in: text, spans: spans)
        expectKind("2026-12-25T22:00:04+08:00", .timestamp, in: text, spans: spans)
        expectKind("TRACE", .logTrace, in: text, spans: spans)
        expectKind("DEBUG", .logDebug, in: text, spans: spans)
        expectKind("INFO", .logInfo, in: text, spans: spans)
        expectKind("notice", .logNotice, in: text, spans: spans)
        expectKind("notice", .plain, occurrence: 1, in: text, spans: spans)
        expectKind("WARN", .logWarn, in: text, spans: spans)
        expectKind("ERROR", .logError, in: text, spans: spans)
        expectKind("error", .logError, occurrence: 0, in: text, spans: spans)
        expectKind("error", .logError, occurrence: 1, in: text, spans: spans)
        expectKind("FATAL", .logFatal, in: text, spans: spans)
        expectKind("CRITICAL", .logFatal, in: text, spans: spans)
        expectKind("NOTICE", .logNotice, in: text, spans: spans)
        expectKind("WARNING", .logWarn, in: text, spans: spans)
        expectKind("\"ERROR inside quotes is text\"", .string, in: text, spans: spans)
        let errOnly = "2026-12-25 22:00:09 ERR err\n"
        let errSpans = try tokenize(errOnly, .log)
        expectKind("ERR", .logError, in: errOnly, spans: errSpans)
    }

    @Test func logLowercaseWordsInProseAreNotLevels() throws {
        let text = "2026-12-25 22:00:00 an error occurred while reading /tmp/error.log\n"
        let spans = try tokenize(text, .log)
        expectKind("2026-12-25 22:00:00", .timestamp, in: text, spans: spans)
        expectKind("error", .plain, occurrence: 0, in: text, spans: spans)
        expectKind("error", .plain, occurrence: 1, in: text, spans: spans)
        expectWellFormed(spans, text: text)
    }

    @Test func clikeFamilyHighlightsKeywordsStringsCommentsAndSpecialForms() throws {
        let js = """
        // 注释
        const total = 42; /* 块注释 */
        function greet(name) { return `你好 ${name} 😀`; }
        let ok = true;
        interface P { name: string }
        """
        let jsSpans = try tokenize(js, .javascript)
        expectWellFormed(jsSpans, text: js)
        expectKind("// 注释", .comment, in: js, spans: jsSpans)
        expectKind("/* 块注释 */", .comment, in: js, spans: jsSpans)
        expectKind("const", .keyword, in: js, spans: jsSpans)
        expectKind("42", .number, in: js, spans: jsSpans)
        expectKind("function", .keyword, in: js, spans: jsSpans)
        expectKind("`你好 ${name} 😀`", .string, in: js, spans: jsSpans)
        expectKind("true", .literal, in: js, spans: jsSpans)
        expectKind("interface", .keyword, in: js, spans: jsSpans)

        let ts = "type Id = string;\nconst x: number = 1;\n"
        let tsSpans = try tokenize(ts, .typescript)
        expectKind("type", .keyword, in: ts, spans: tsSpans)
        expectKind("const", .keyword, in: ts, spans: tsSpans)
        expectKind("1", .number, in: ts, spans: tsSpans)

        let c = """
        #include <stdio.h>
        // note
        int main(void) { char c = 'a'; return 0; }
        """
        let cSpans = try tokenize(c, .c)
        expectWellFormed(cSpans, text: c)
        expectKind("#include", .keyword, in: c, spans: cSpans)
        expectKind("<stdio.h>", .string, in: c, spans: cSpans)
        expectKind("// note", .comment, in: c, spans: cSpans)
        expectKind("int", .keyword, in: c, spans: cSpans)
        expectKind("'a'", .string, in: c, spans: cSpans)
        expectKind("0", .number, in: c, spans: cSpans)

        let cpp = "namespace demo { class Box { public: int value = 0x1F; }; }"
        let cppSpans = try tokenize(cpp, .cpp)
        expectKind("namespace", .keyword, in: cpp, spans: cppSpans)
        expectKind("class", .keyword, in: cpp, spans: cppSpans)
        expectKind("public", .keyword, in: cpp, spans: cppSpans)
        expectKind("0x1F", .number, in: cpp, spans: cppSpans)

        let rust = """
        // 注释
        fn main<'a>(x: &'a str) {
            let s = "中文";
            let c = 'x';
            println!("{}", s);
        }
        """
        let rustSpans = try tokenize(rust, .rust)
        expectWellFormed(rustSpans, text: rust)
        expectKind("// 注释", .comment, in: rust, spans: rustSpans)
        expectKind("fn", .keyword, in: rust, spans: rustSpans)
        expectKind("'a", .attribute, occurrence: 0, in: rust, spans: rustSpans)
        expectKind("'a", .attribute, occurrence: 1, in: rust, spans: rustSpans)
        expectKind("let", .keyword, in: rust, spans: rustSpans)
        expectKind("\"中文\"", .string, in: rust, spans: rustSpans)
        expectKind("'x'", .string, in: rust, spans: rustSpans)
        expectKind("\"{}\"", .string, in: rust, spans: rustSpans)

        let go = """
        package main
        func main() {
            s := `raw
        string`
            ok := true
            n := 3
        }
        """
        let goSpans = try tokenize(go, .go)
        expectWellFormed(goSpans, text: go)
        expectKind("package", .keyword, in: go, spans: goSpans)
        expectKind("func", .keyword, in: go, spans: goSpans)
        expectKind("`raw\nstring`", .string, in: go, spans: goSpans)
        expectKind("true", .literal, in: go, spans: goSpans)
        expectKind("3", .number, in: go, spans: goSpans)

        let java = "@Override\npublic class App { char c = 'x'; int n = 7; }\n"
        let javaSpans = try tokenize(java, .java)
        expectKind("@Override", .attribute, in: java, spans: javaSpans)
        expectKind("public", .keyword, in: java, spans: javaSpans)
        expectKind("class", .keyword, in: java, spans: javaSpans)
        expectKind("'x'", .string, in: java, spans: javaSpans)
        expectKind("7", .number, in: java, spans: javaSpans)

        let kotlin = "fun greet() = \"hi\"\nval n = 1\n"
        let kotlinSpans = try tokenize(kotlin, .kotlin)
        expectKind("fun", .keyword, in: kotlin, spans: kotlinSpans)
        expectKind("\"hi\"", .string, in: kotlin, spans: kotlinSpans)
        expectKind("val", .keyword, in: kotlin, spans: kotlinSpans)

        let swift = """
        @MainActor struct Demo {
            let name = "中文😀"
            func run() async -> Int { return 1 } // 注释
        }
        """
        let swiftSpans = try tokenize(swift, .swift)
        expectWellFormed(swiftSpans, text: swift)
        expectKind("@MainActor", .attribute, in: swift, spans: swiftSpans)
        expectKind("struct", .keyword, in: swift, spans: swiftSpans)
        expectKind("let", .keyword, in: swift, spans: swiftSpans)
        expectKind("\"中文😀\"", .string, in: swift, spans: swiftSpans)
        expectKind("func", .keyword, in: swift, spans: swiftSpans)
        expectKind("async", .keyword, in: swift, spans: swiftSpans)
        expectKind("return", .keyword, in: swift, spans: swiftSpans)
        expectKind("1", .number, in: swift, spans: swiftSpans)
        expectKind("// 注释", .comment, in: swift, spans: swiftSpans)
    }

    @Test func pythonHighlightsDecoratorsTripleStringsAndKeywords() throws {
        let text = """
        # 注释
        @decorator
        def greet(name: str) -> str:
            \"\"\"多行
            字符串 😀\"\"\"
            value = 0xFF + 1.5e-3
            return f"hello {name}" if True else None
        """
        let spans = try tokenize(text, .python)
        expectWellFormed(spans, text: text)
        expectKind("# 注释", .comment, in: text, spans: spans)
        expectKind("@decorator", .attribute, in: text, spans: spans)
        expectKind("def", .keyword, in: text, spans: spans)
        expectKind("\"\"\"多行\n    字符串 😀\"\"\"", .string, in: text, spans: spans)
        expectKind("0xFF", .number, in: text, spans: spans)
        expectKind("1.5e-3", .number, in: text, spans: spans)
        expectKind("return", .keyword, in: text, spans: spans)
        expectKind("f\"hello {name}\"", .string, in: text, spans: spans)
        expectKind("if", .keyword, in: text, spans: spans)
        expectKind("True", .literal, in: text, spans: spans)
        expectKind("else", .keyword, in: text, spans: spans)
        expectKind("None", .literal, in: text, spans: spans)
    }

    @Test func unknownLanguageNeverProducesSpans() throws {
        let text = "key = value # looks like config\n{\"json\": true}\n"
        let result = try PreviewSyntax.tokenize(text: text, language: .plain)
        #expect(result.spans.isEmpty)
        #expect(result.language == .plain)
    }
}

// MARK: - Fidelity, colors and cancellation

@Suite(.serialized) @MainActor struct PreviewHighlightFidelityTests {
    private let samples: [(String, String, PreviewLanguage)] = [
        ("sample.json", "{\n\t\"key\": \"中文 😀 value\",\r\n\t\"n\": 12.5\r\n}\r\n", .json),
        ("sample.yaml", "a: 中文 😀\r\nb: 2\n", .yaml),
        ("sample.toml", "k = \"😀\"\n", .toml),
        ("sample.ini", "[s]\nk = v ; 注释\n", .ini),
        ("sample.sh", "#!/bin/sh\r\nIFS=$'\\t\\n'\necho \"中文 😀\"\n", .shell),
        ("sample.log", "2026-12-25 22:00:00 ERROR 中文 😀\r\n", .log),
        ("sample.js", "const s = `😀`;\n", .javascript),
        ("sample.py", "x = \"中文\"\n", .python),
        ("sample.swift", "let s = \"😀\" // 中文\n", .swift)
    ]

    @Test func attributedStringPreservesTheExactSourceCharactersInEveryPalette() throws {
        let palettes: [PreviewPalette] = [.light, .dark, .highContrastLight, .highContrastDark]
        for (name, text, language) in samples {
            let spans = try tokenize(text, language)
            expectWellFormed(spans, text: text)
            for palette in palettes {
                let style = PreviewHighlightStyle(palette: palette)
                let attributed = PreviewHighlightRenderer.makeAttributedString(
                    text: text, spans: spans, style: style)
                #expect(attributed.string == text, "\(name) 的字符被改动")
                #expect(attributed.length == (text as NSString).length)
                // Length-preserving attributes only: every character compares equal.
                let ns = text as NSString
                let original = ns.copy() as! NSString
                #expect(attributed.string == original as String)
                for span in spans where span.location + span.length <= attributed.length {
                    guard let color = attributed.attribute(.foregroundColor, at: span.location,
                                                           effectiveRange: nil) as? NSColor else {
                        Issue.record("\(name) 缺少颜色属性")
                        continue
                    }
                    expectRGBClose(rgb(color), palette.rgb(for: span.kind))
                }
            }
        }
    }

    @Test func unchangedAnnotationsDoNotDisturbPlainCharacters() throws {
        let text = "  plain 中文 😀\n"
        let style = PreviewHighlightStyle(palette: .light)
        let attributed = PreviewHighlightRenderer.plain(text: text, style: style)
        #expect(attributed.string == text)
        #expect(attributed.length == (text as NSString).length)
        let plain = attributed.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        expectRGBClose(rgb(plain ?? .black), PreviewPalette.light.plain)
    }

    @Test func emptyAndWhitespaceInputsAreHandled() throws {
        for language in PreviewLanguage.allCases {
            #expect(try PreviewSyntax.tokenize(text: "", language: language).spans.isEmpty)
        }
        let whitespace = "\r\n\t \n"
        let spans = try PreviewSyntax.tokenize(text: whitespace, language: .json).spans
        #expect(spans.isEmpty)
        let attributed = PreviewHighlightRenderer.plain(text: whitespace,
                                                         style: PreviewHighlightStyle(palette: .dark))
        #expect(attributed.string == whitespace)
    }

    @Test func everyPaletteMeetsItsContrastFloor() {
        let palettes: [PreviewPalette] = [.light, .dark, .highContrastLight, .highContrastDark]
        for palette in palettes {
            let floor = palette.isHighContrast ? 7.0 : 4.5
            for kind in PreviewTokenKind.allCases {
                let color = palette.rgb(for: kind)
                let ratio = color.contrast(with: palette.background)
                #expect(ratio >= floor,
                        "\(palette.appearance.rawValue) \(kind.rawValue) 对比度 \(ratio) 低于 \(floor)")
            }
            let plainRatio = palette.plain.contrast(with: palette.background)
            #expect(plainRatio >= (palette.isHighContrast ? 7.0 : 12.0))
        }
        #expect(PreviewPalette.light != PreviewPalette.dark)
        #expect(PreviewPalette.highContrastLight != PreviewPalette.light)
        #expect(PreviewPalette.highContrastDark != PreviewPalette.dark)
        #expect(PreviewPalette.resolve(dark: true, highContrast: true) == .highContrastDark)
        #expect(PreviewPalette.resolve(dark: false, highContrast: false) == .light)
    }

    @Test func cancellationStopsEveryTokenizer() throws {
        let samples: [(PreviewLanguage, String)] = [
            (.json, "{\"a\": [1, true, null]}"),
            (.yaml, "a: 1\nb: [x, y]\n"),
            (.toml, "a = [1, 2]\n"),
            (.ini, "[s]\na = b\n"),
            (.shell, "if true; then echo \"$HOME\"; fi\n"),
            (.log, "2026-12-25 22:00:00 ERROR boom\n"),
            (.javascript, "const x = 1; // c\n"),
            (.typescript, "type T = string;\n"),
            (.python, "def f(): return 1\n"),
            (.rust, "fn main() { let x = 1; }\n"),
            (.go, "package main\nfunc main() {}\n"),
            (.c, "int main(void) { return 0; }\n"),
            (.cpp, "class A { int x = 1; };\n"),
            (.java, "class A { int x = 1; }\n"),
            (.kotlin, "fun f() = 1\n"),
            (.swift, "let x = 1\n")
        ]
        let cancelled = PreviewHighlightCancellation(isCancelled: { true })
        for (language, text) in samples {
            #expect(throws: CancellationError.self) {
                try PreviewSyntax.tokenize(text: text, language: language, cancellation: cancelled)
            }
        }
        // Delayed cancellation: the requested request is honoured mid-scan.
        let large = String(repeating: "{\"a\":1,\"b\":\"中文😀\"},", count: 2_000)
        let counter = LockedCounter()
        let delayed = PreviewHighlightCancellation(isCancelled: { counter.increment() > 2 })
        #expect(throws: CancellationError.self) {
            try PreviewSyntax.tokenize(text: large, language: .json, cancellation: delayed)
        }
        #expect(counter.value >= 2)
    }
}

// MARK: - Model ordering and main-thread behaviour

@Suite(.serialized) @MainActor struct PreviewHighlightModelTests {
    private func style(_ palette: PreviewPalette) -> PreviewHighlightStyle {
        PreviewHighlightStyle(palette: palette)
    }

    @Test func aNewerRequestCancelsAndDiscardsTheOlderResult() async throws {
        let model = PreviewHighlightModel()
        let palette = PreviewPalette.light
        let slowID = UUID()
        let fastID = UUID()
        let slowStarted = LockedFlag()
        model.highlight(text: "slow", fileName: "slow.json", requestID: slowID,
                        palette: palette, style: style(palette)) { _, _, _, cancellation in
            slowStarted.set()
            for _ in 0..<100 {
                if cancellation.isCancelled() { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(5))
            }
            return NSAttributedString(string: "STALE")
        }
        #expect(model.isHighlighting)
        try await waitUntil { slowStarted.value }
        model.highlight(text: "fast", fileName: "fast.json", requestID: fastID,
                        palette: palette, style: style(palette)) { _, _, _, _ in
            NSAttributedString(string: "FRESH")
        }
        try await waitUntil { !model.isHighlighting }
        #expect(model.requestID == fastID)
        #expect(model.highlighted?.string == "FRESH")
        #expect(slowStarted.value)
    }

    @Test func cancelDuringTokenizationDiscardsAndDoesNotNotify() async throws {
        let model = PreviewHighlightModel()
        let palette = PreviewPalette.dark
        let started = LockedFlag()
        let cancelled = LockedFlag()
        let updates = LockedCounter()
        model.onUpdate = { _ = updates.increment() }
        model.highlight(text: "x", fileName: "x.json", requestID: UUID(),
                        palette: palette, style: style(palette)) { _, _, _, cancellation in
            started.set()
            for _ in 0..<200 {
                if cancellation.isCancelled() {
                    cancelled.set()
                    throw CancellationError()
                }
                do {
                    try await Task.sleep(for: .milliseconds(5))
                } catch {
                    if cancellation.isCancelled() { cancelled.set() }
                    throw error
                }
            }
            return NSAttributedString(string: "LATE")
        }
        try await waitUntil { started.value }
        model.cancel()
        try await Task.sleep(for: .milliseconds(80))
        #expect(cancelled.value)
        #expect(model.highlighted == nil)
        #expect(model.requestID == nil)
        #expect(!model.isHighlighting)
        #expect(updates.value == 0, "取消后不得再交付结果")
    }

    @Test func paletteChangeRehighlightsWithTheNewPalette() async throws {
        let model = PreviewHighlightModel()
        let light = style(.light)
        let dark = style(.dark)
        let id = UUID()
        let firstCancelled = LockedFlag()
        let firstStarted = LockedFlag()
        model.highlight(text: "a", fileName: "a.log", requestID: id,
                        palette: .light, style: light) { _, _, _, cancellation in
            firstStarted.set()
            for _ in 0..<100 {
                if cancellation.isCancelled() { firstCancelled.set(); throw CancellationError() }
                do {
                    try await Task.sleep(for: .milliseconds(5))
                } catch {
                    if cancellation.isCancelled() { firstCancelled.set() }
                    throw error
                }
            }
            return NSAttributedString(string: "old")
        }
        try await waitUntil { firstStarted.value }
        model.highlight(text: "a", fileName: "a.log", requestID: id,
                        palette: .dark, style: dark) { _, _, style, _ in
            NSAttributedString(string: "new-\(style.palette.appearance.rawValue)")
        }
        try await waitUntil { !model.isHighlighting }
        #expect(firstCancelled.value)
        #expect(model.palette == .dark)
        #expect(model.highlighted?.string == "new-dark")
    }

    @Test func plainTextNeverStartsAHighlightTask() async throws {
        let model = PreviewHighlightModel()
        let called = LockedFlag()
        model.highlight(text: "hello", fileName: "notes.txt", requestID: UUID(),
                        palette: .light, style: style(.light)) { _, _, _, _ in
            called.set()
            return NSAttributedString(string: "should not run")
        }
        #expect(model.language == .plain)
        #expect(!model.isHighlighting)
        #expect(model.highlighted == nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(!called.value)
    }

    @Test func mainActorStaysResponsiveWhileANearLimitFileHighlights() async throws {
        let model = PreviewHighlightModel()
        let palette = PreviewPalette.light
        let text = nearLimitJSONLine()
        #expect(text.utf8.count <= Int(FilePreviewPlanner.byteLimit))
        #expect(text.utf8.count > 1_000_000)
        #expect(!text.contains("\n"), "应为单行大文件")

        let ticks = LockedCounter()
        let gaps = LockedStamps()
        let clock = ContinuousClock()
        let heartbeat = Task { @MainActor in
            var last = ContinuousClock.now
            for _ in 0..<200 {
                _ = ticks.increment()
                let now = ContinuousClock.now
                gaps.add(now - last)
                last = now
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let id = UUID()
        let start = clock.now
        model.highlight(text: text, fileName: "near-limit.json", requestID: id,
                        palette: palette, style: style(palette))
        let callDuration = clock.now - start
        #expect(model.isHighlighting, "1 MiB 文档应异步着色")
        #expect(callDuration < .milliseconds(100), "提交着色不得阻塞主线程：\(callDuration)")

        let deadline = clock.now + .seconds(20)
        while model.isHighlighting && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let total = clock.now - start
        heartbeat.cancel()
        #expect(!model.isHighlighting, "1 MiB 着色未在 20 秒内完成")
        #expect(ticks.value > 0, "着色期间主线程必须能继续响应")
        let highlighted = try #require(model.highlighted)
        #expect(highlighted.string == text, "着色不得改动原文任何字符")
        print("PERF highlight \(text.utf8.count) bytes JSON: submit=\(callDuration) total=\(total) mainTicks=\(ticks.value) maxGap=\(gaps.maxMilliseconds)ms")
        #expect(ticks.value > 0, "着色期间主线程应保持调度")
        #expect(gaps.maxMilliseconds < 250, "主线程单次停顿过长：\(gaps.maxMilliseconds) ms")
    }

    @Test func mainActorKeepsTickingDuringASlowOffMainOperation() async throws {
        let model = PreviewHighlightModel()
        let palette = PreviewPalette.dark
        let ticks = LockedCounter()
        let clock = ContinuousClock()
        let start = clock.now
        let heartbeat = Task { @MainActor in
            for _ in 0..<80 {
                _ = ticks.increment()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        model.highlight(text: "x", fileName: "a.json", requestID: UUID(),
                        palette: palette, style: style(palette)) { _, _, _, cancellation in
            for _ in 0..<60 {
                if cancellation.isCancelled() { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(5))
            }
            return NSAttributedString(string: "done")
        }
        try await waitUntil(timeout: .seconds(5)) { !model.isHighlighting }
        let elapsed = clock.now - start
        heartbeat.cancel()
        #expect(model.highlighted?.string == "done")
        #expect(elapsed >= .milliseconds(200))
        #expect(ticks.value >= 10, "慢任务在后台执行期间主线程必须继续调度，实际 \(ticks.value)")
        print("PERF injected 300ms off-main highlight: mainTicks=\(ticks.value) elapsed=\(elapsed)")
    }

    @Test func longSingleLineTokenizerIsBoundedAndCancellable() throws {
        let line = nearLimitJSONLine()
        let clock = ContinuousClock()
        let start = clock.now
        let spans = try tokenize(line, .json)
        let elapsed = clock.now - start
        expectWellFormed(spans, text: line)
        #expect(spans.count > 1_000)
        #expect(elapsed < .seconds(10), "单行大文件着色耗时异常：\(elapsed)")
        print("PERF tokenize \(line.utf8.count) bytes single-line JSON: \(elapsed) spans=\(spans.count)")
    }

    private func waitUntil(timeout: Duration = .seconds(3),
                           _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                Issue.record("等待超时")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}


// MARK: - Read-only AppKit surface

@Suite(.serialized) @MainActor struct PreviewReadOnlyTextTests {
    @Test func readOnlyTextViewRefusesEditsAndPreservesEveryCharacter() {
        _ = NSApplication.shared
        let view = PreviewReadOnlyTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 160))
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        let original = "a\r\nb\t中文😀\n"
        view.textStorage?.setAttributedString(NSAttributedString(
            string: original, attributes: [.foregroundColor: NSColor.red]))
        #expect(view.string == original)
        #expect(view.string.utf16.count == original.utf16.count)
        #expect(!view.isEditable)
        #expect(view.isSelectable)
        #expect(!view.allowsUndo)
        // Every editing entry point is refused; no caller can change the source.
        #expect(!view.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "x"))
        view.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        view.insertNewline(nil)
        view.paste(nil)
        view.pasteAsPlainText(nil)
        view.pasteAsRichText(nil)
        view.cut(nil)
        view.delete(nil)
        #expect(view.string == original)
        // Selection is length-preserving and still covers the exact characters.
        view.selectAll(nil)
        let selected = view.selectedRange()
        #expect(selected.location == 0 && selected.length == (original as NSString).length)
    }
}

@Suite struct FilePreviewAdditionalSyntaxTests {
    struct Sample: Sendable {
        let language: PreviewLanguage
        let source: String
        let tokens: [(String, PreviewTokenKind)]

        init(_ language: PreviewLanguage, _ source: String, _ tokens: [(String, PreviewTokenKind)]) {
            self.language = language
            self.source = source
            self.tokens = tokens
        }
    }

    static let samples: [Sample] = [
        .init(.markdown, "# 部署😀\r\nSee [guide](/docs) and \u{60}test\u{60}\n",
              [("# 部署😀", .keyword), ("[guide](/docs)", .attribute), ("\u{60}test\u{60}", .string)]),
        .init(.html, "<!-- 注意😀 -->\r\n<section aria-label=\"中文😀\">A &amp; B</section>",
              [("<!-- 注意😀 -->", .comment), ("section", .keyword), ("aria-label", .attribute),
               ("\"中文😀\"", .string), ("&amp;", .literal)]),
        .init(.xml, "<?xml version=\"1.0\"?>\r\n<x:node id='测试😀'><![CDATA[<raw>]]></x:node>",
              [("<?xml", .keyword), ("version", .attribute), ("x:node", .keyword),
               ("'测试😀'", .string), ("<![CDATA[<raw>]]>", .string)]),
        .init(.css, "/* 中文😀 */\r\n.card { color: #fff; padding: 12px; }",
              [("/* 中文😀 */", .comment), (".card", .attribute), ("color", .key),
               ("#fff", .literal), ("12px", .number)]),
        .init(.scss, "// 主题😀\r\n$space: 8px;\n@mixin card { padding: $space; }",
              [("// 主题😀", .comment), ("$space", .variable), ("8px", .number), ("@mixin", .keyword)]),
        .init(.less, "// 主题😀\r\n@pad: 8px;\n@media print { .card { padding: @pad; } }",
              [("// 主题😀", .comment), ("@pad", .variable), ("@media", .keyword), ("padding", .key)]),
        .init(.sql, "-- 搜索😀\r\nsElEcT 'it''s 中文😀' FROM items WHERE id = $1 AND active IS TRUE;",
              [("-- 搜索😀", .comment), ("sElEcT", .keyword), ("'it''s 中文😀'", .string),
               ("$1", .variable), ("TRUE", .literal)]),
        .init(.powershell, "<# 脚本😀 #>\r\nparam([string]$Name); Write-Output \"你好😀\"; $TRUE",
              [("<# 脚本😀 #>", .comment), ("param", .keyword), ("[string]", .attribute),
               ("$Name", .variable), ("Write-Output", .keyword), ("\"你好😀\"", .string),
               ("$TRUE", .literal)]),
        .init(.csharp, "// 备注😀\npublic record Item(string Name) { string Label = @\"你好😀\"; }",
              [("// 备注😀", .comment), ("record", .keyword), ("string", .keyword), ("@\"你好😀\"", .string)]),
        .init(.php, "<?php\r\n// 备注😀\nfunction title() { $name = \"你好😀\"; return $name; }",
              [("<?php", .keyword), ("// 备注😀", .comment), ("function", .keyword),
               ("$name", .variable), ("\"你好😀\"", .string), ("return", .keyword)]),
        .init(.ruby, "# 备注😀\r\ndef title; @name = '你好😀'; nil; end\nkind = :ready",
              [("# 备注😀", .comment), ("def", .keyword), ("@name", .variable), ("'你好😀'", .string),
               ("nil", .literal), (":ready", .literal)]),
        .init(.lua, "--[[ 备注😀 ]]\nlocal name = [[你好😀]]\nreturn true",
              [("--[[ 备注😀 ]]", .comment), ("local", .keyword), ("[[你好😀]]", .string), ("true", .literal)]),
        .init(.perl, "# 备注😀\r\nmy $var = '你好😀'; print $var;",
              [("# 备注😀", .comment), ("my", .keyword), ("$var", .variable), ("'你好😀'", .string)]),
        .init(.r, "# 备注😀\r\nf <- function(x = NA) c(\"你好😀\", x, 2)",
              [("# 备注😀", .comment), ("<-", .punctuation), ("function", .keyword),
               ("NA", .literal), ("\"你好😀\"", .string), ("2", .number)]),
        .init(.scala, "// 备注😀\r\n@main def hello = println(\"你好😀\")",
              [("// 备注😀", .comment), ("@main", .attribute), ("def", .keyword), ("\"你好😀\"", .string)]),
        .init(.dart, "// 备注😀\r\nFuture<void> main() async { final hello = '''你好😀'''; }",
              [("// 备注😀", .comment), ("async", .keyword), ("final", .keyword), ("'''你好😀'''", .string)]),
        .init(.graphql, "# 备注😀\r\nquery($id: ID!) { item(name: $id) @include(if: true) }",
              [("# 备注😀", .comment), ("query", .keyword), ("$id", .variable),
               ("name", .key), ("@include", .attribute), ("true", .literal)]),
        .init(.protobuf, "// 备注😀\nsyntax = \"proto3\"; message Test { string name = 1; }",
              [("// 备注😀", .comment), ("syntax", .keyword), ("\"proto3\"", .string),
               ("message", .keyword), ("string", .keyword), ("1", .number)]),
        .init(.dockerfile, "# 备注😀\r\nFROM alpine AS build\nARG NAME=\"你好😀\"\nRUN --mount=cache echo \u{24}NAME",
              [("# 备注😀", .comment), ("FROM", .keyword), ("AS", .keyword), ("ARG", .keyword),
               ("\"你好😀\"", .string), ("--mount", .attribute), ("$NAME", .variable)]),
        .init(.makefile, "# 备注😀\r\nNAME := hello\nall: file\n\t@echo \"你好😀\" $(NAME) $@",
              [("# 备注😀", .comment), ("NAME", .key), ("all", .key), ("\"你好😀\"", .string),
               ("$(NAME)", .variable), ("$@", .variable)]),
        .init(.cmake, "# 备注😀\r\noption(MY_OPTION \"你好😀\" OFF)\nmessage(\u{24}{MY_OPTION})",
              [("# 备注😀", .comment), ("option", .keyword), ("\"你好😀\"", .string),
               ("OFF", .literal), ("message", .keyword), ("\u{24}{MY_OPTION}", .variable)]),
        .init(.conf, "# 备注😀\r\n[server]\nport = 8080\nsendfile on;\nroot \"中文😀\";",
              [("# 备注😀", .comment), ("[server]", .attribute), ("port", .key),
               ("8080", .number), ("sendfile", .key), ("on", .literal), ("\"中文😀\"", .string)])
    ]

    @Test(arguments: samples) func recognizedTokensHaveTheirExactUTF16Ranges(_ sample: Sample) throws {
        let spans = try tokenize(sample.source, sample.language)
        expectWellFormed(spans, text: sample.source)
        for (word, expected) in sample.tokens {
            expectKind(word, expected, in: sample.source, spans: spans)
        }
        let counter = LockedCounter()
        let cancellation = PreviewHighlightCancellation(isCancelled: { counter.increment() > 3 })
        #expect(throws: CancellationError.self) {
            try tokenize(String(repeating: sample.source, count: 30), sample.language, cancellation: cancellation)
        }
    }

    @Test func aNearLimitStylesheetWithLongNonMatchingTextHasBoundedWork() throws {
        let source = String(repeating: "a", count: 1_000_000) + " { padding: 5px; }"
        let clock = ContinuousClock()
        let start = clock.now
        let spans = try tokenize(source, .css)
        expectWellFormed(spans, text: source)
        expectKind("padding", .key, in: source, spans: spans)
        #expect(clock.now - start < .seconds(5))
    }
}

@Suite(.serialized) @MainActor struct FilePreviewDocumentInteractionTests {
    @Test func literalFindHandlesUnicodeCaseSpacesAndWraparound() throws {
        let text = "前😀 A.b\r\n中 a.B\t尾😀 A.b\n"
        let ranges = try FilePreviewMatches.scan(text, query: "a.b")
        #expect(ranges == [NSRange(location: 4, length: 3),
                           NSRange(location: 11, length: 3),
                           NSRange(location: 19, length: 3)])
        var matches = FilePreviewMatches(ranges: ranges)
        #expect(matches.current == 0)
        matches.move(forward: false)
        #expect(matches.current == 2)
        matches.move(forward: true)
        #expect(matches.selected == ranges.first)
        #expect(try FilePreviewMatches.scan(text, query: "😀").count == 2)
        #expect(try FilePreviewMatches.scan("xxx  y", query: "  ") == [NSRange(location: 3, length: 2)])
        #expect(try FilePreviewMatches.scan(text, query: "").isEmpty)
        #expect(try FilePreviewMatches.scan(text, query: "missing").isEmpty)
    }

    @Test func findControlsNavigateKeepSelectionAndDropPreviousDocuments() async throws {
        let view = makeView()
        let clipboard = ClipboardCopyCenter()
        defer { view.dismantle() }
        let text = "中文😀\r\nfirst NEEDLE then second needle\t\n"
        configure(view, text: text, clipboard: clipboard)
        let sourceSelection = NSRange(location: 0, length: 4)
        view.textView.setSelectedRange(sourceSelection)
        view.findButton.performClick(nil)
        view.searchField.stringValue = "needle"
        view.startSearch("needle")
        try await waitUntil { view.findCount.stringValue == L("第 \(1) 项，共 \(2) 项") }
        #expect(view.nextButton.isEnabled)
        view.previousButton.performClick(nil)
        #expect(view.findCount.stringValue == L("第 \(2) 项，共 \(2) 项"))
        view.nextButton.performClick(nil)
        #expect(view.findCount.stringValue == L("第 \(1) 项，共 \(2) 项"))
        #expect(view.textView.selectedRange() == sourceSelection)
        #expect(Array(view.textView.string.utf8) == Array(text.utf8))
        view.searchField.stringValue = "missing"
        view.startSearch("missing")
        try await waitUntil { view.findCount.stringValue == L("无匹配项") }
        #expect(!view.nextButton.isEnabled)

        view.startSearch("needle")
        configure(view, text: "different file", clipboard: clipboard)
        view.findButton.performClick(nil)
        #expect(view.searchField.stringValue.isEmpty)
        try await Task.sleep(for: .milliseconds(30))
        #expect(view.findCount.stringValue.isEmpty)
        #expect(!view.nextButton.isEnabled)
        view.closeFindButton.performClick(nil)
        #expect(view.searchField.isHiddenOrHasHiddenAncestor || view.searchField.superview?.superview == nil)
    }

    @Test func wrappingChangesLineGeometryAndPreservesSelectionAndBytes() throws {
        let view = makeView()
        defer { view.dismantle() }
        let text = String(repeating: "中文😀 rapid wrap ", count: 120) + "\r\n尾\t\n"
        configure(view, text: text, clipboard: ClipboardCopyCenter())
        let selection = NSRange(location: 0, length: 4)
        view.textView.setSelectedRange(selection)
        let layout = try #require(view.textView.layoutManager)
        let container = try #require(view.textView.textContainer)
        func wrapsFirstLine() -> Bool {
            layout.ensureLayout(for: container)
            return layout.lineFragmentRect(forGlyphAt: 400, effectiveRange: nil).minY
                > layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).minY
        }

        #expect(!view.scroll.wraps)
        #expect(!wrapsFirstLine())
        view.wrapButton.performClick(nil)
        view.layoutSubtreeIfNeeded()
        #expect(view.scroll.wraps && !view.scroll.hasHorizontalScroller)
        #expect(container.widthTracksTextView)
        #expect(wrapsFirstLine())
        #expect(view.textView.selectedRange() == selection)
        #expect(Array(view.textView.string.utf8) == Array(text.utf8))

        view.frame.size.width = 560
        view.layoutSubtreeIfNeeded()
        #expect(abs(view.textView.frame.width - view.scroll.contentSize.width) < 1)
        view.wrapButton.performClick(nil)
        view.layoutSubtreeIfNeeded()
        #expect(!view.scroll.wraps && view.scroll.hasHorizontalScroller)
        #expect(!wrapsFirstLine())
        #expect(view.textView.selectedRange() == selection)
    }

    @Test func selectedBytesReachOnlyTheExistingRedactionPipeline() async throws {
        let view = makeView()
        defer { view.dismantle() }
        let clipboard = ClipboardCopyCenter()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("old", forType: .string)
        let selection = "token=preview-fixture\r\n中文😀\t"
        var redactionInput: String?
        clipboard.redact = { text in
            redactionInput = text
            return text.replacingOccurrences(of: "preview-fixture", with: "[redacted]")
        }
        clipboard.writeClipboard = { text in
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }

        configure(view, text: selection + "unselected", clipboard: clipboard)
        view.textView.setSelectedRange(NSRange(location: 0, length: selection.utf16.count))
        #expect(!view.textView.writeSelection(to: pasteboard, type: .string))
        #expect(pasteboard.string(forType: .string) == "old")
        view.textView.copy(nil)
        try await waitUntil { pasteboard.string(forType: .string) != "old" }
        #expect(redactionInput.map { Array($0.utf8) } == Array(selection.utf8))
        #expect(pasteboard.string(forType: .string) == selection.replacingOccurrences(of: "preview-fixture", with: "[redacted]"))

        clipboard.redact = { _ in throw CocoaError(.fileReadUnknown) }
        var errors = 0
        configure(view, text: selection, clipboard: clipboard, report: { _, isError in
            if isError { errors += 1 }
        })
        view.textView.selectAll(nil)
        view.textView.copy(nil)
        try await waitUntil { errors == 1 }
        #expect(pasteboard.string(forType: .string)?.contains("[redacted]") == true)

        clipboard.redact = { _ in
            try await Task.sleep(for: .milliseconds(60))
            return "late copy"
        }
        view.textView.copy(nil)
        try await waitUntil { clipboard.hasPendingRequest }
        configure(view, text: "new file", clipboard: clipboard)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!clipboard.hasPendingRequest)
        #expect(pasteboard.string(forType: .string)?.contains("[redacted]") == true)
    }

    private func makeView() -> FilePreviewDocumentView {
        _ = NSApplication.shared
        let view = FilePreviewDocumentView()
        view.frame = NSRect(x: 0, y: 0, width: 350, height: 220)
        return view
    }

    private func configure(_ view: FilePreviewDocumentView, text: String, clipboard: ClipboardCopyCenter,
                           report: @escaping (String, Bool) -> Void = { _, _ in }) {
        view.configure(text: text, requestID: UUID(), clipboard: clipboard, reportCopy: report, onEscape: {})
        view.textView.textStorage?.setAttributedString(NSAttributedString(
            string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)]))
        view.scroll.resetPosition()
        view.layoutSubtreeIfNeeded()
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), "预览交互未在期限内完成")
    }
}
