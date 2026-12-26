import AppKit
import SwiftUI

struct BinaryFileReadControls: View {
    @Bindable var model: BinaryFileModel
    let hasTarget: Bool

    var body: some View {
        GroupBox(L("分段读取和日志")) {
            VStack(alignment: .leading, spacing: 8) {
                Picker(L("读取方式"), selection: $model.rangeKind) {
                    ForEach(BinaryFileRangeKind.allCases) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("binary-file-read-mode")
                HStack {
                    switch model.rangeKind {
                    case .bytes:
                        field(L("起始字节（从 0 开始）"), $model.rangeOffset, "binary-file-read-offset")
                    case .lines:
                        field(L("起始行（从 1 开始）"), $model.rangeStartLine, "binary-file-read-start-line")
                        field(L("行数"), $model.rangeLineCount, "binary-file-read-line-count")
                    case .tailLines:
                        field(L("末尾行数"), $model.rangeLineCount, "binary-file-read-line-count")
                    case .tailBytes:
                        field(L("末尾字节数"), $model.rangeTailBytes, "binary-file-read-tail-bytes")
                    }
                    field(L("单页字节上限"), $model.rangeBudget, "binary-file-read-budget")
                }
                HStack {
                    Button(L("读取分段")) { Task { await model.readSegment() } }
                        .disabled(!hasTarget || model.draftRange == nil)
                        .accessibilityIdentifier("binary-file-read-segment")
                    Button(L("只读刷新")) { Task { await model.refreshPage() } }
                        .disabled(!model.hasCurrentPage)
                        .accessibilityIdentifier("binary-file-read-refresh")
                    Spacer()
                    Button(L("上一页")) { Task { await model.readPreviousPage() } }
                        .disabled(!model.canReadPreviousPage)
                        .accessibilityIdentifier("binary-file-read-previous")
                    Button(L("下一页")) { Task { await model.readNextPage() } }
                        .disabled(model.nextRange == nil)
                        .accessibilityIdentifier("binary-file-read-next")
                }
                if model.draftRange == nil {
                    Text(L("请核对范围。行号从 1 开始，单页为 1 至 5242880 字节。"))
                        .font(.caption).foregroundStyle(.orange)
                }
                if model.hasCurrentPage, let page = model.page {
                    pageFields(page)
                }
            }
            .padding(6)
        }
    }

    private func field(_ title: String, _ value: Binding<String>, _ identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption)
            TextField(title, text: value).labelsHidden().textFieldStyle(.roundedBorder)
                .accessibilityIdentifier(identifier)
        }
    }

    @ViewBuilder private func pageFields(_ page: BinaryFileReadPage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("字节 \(page.offset) 至 \(page.next)（不含末位） · \(page.bytes.count) 字节"))
                .font(.caption.monospaced())
            if let size = page.size { Text(L("文件大小 \(size) 字节")).font(.caption) }
            if let modified = page.modified {
                LabeledContent(L("修改时间")) {
                    Text(Date(timeIntervalSince1970: Double(modified)), format: .dateTime)
                }.font(.caption)
            }
            Text("SHA-256  " + page.sha256).font(.caption.monospaced())
            if page.truncated {
                Text(L("此分段已达到读取上限。可调整范围或继续分页。")).font(.caption).foregroundStyle(.orange)
            }
            Text(L("分段摘要仅对应本页字节。替换和追加仍需读取完整文件。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("binary-file-page-summary")
        .padding(.top, 4)
        output(page)
    }

    private func output(_ page: BinaryFileReadPage) -> some View {
        let sampleBytes = 3072
        let sampleCharacters = 16384
        let content = model.pageText
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(content == nil ? L("二进制或含控制字符 · Base64") : L("UTF-8 文本")).fontWeight(.semibold)
                Spacer()
                Button(L("复制本页 Base64")) { copy(page.bytes.base64EncodedString()) }
                    .accessibilityIdentifier("binary-file-page-copy-base64")
                if let content {
                    Button(L("复制本页文本")) { copy(content.value) }
                        .accessibilityIdentifier("binary-file-page-copy-text")
                }
            }
            if let content, content.omittedPrefix > 0 || !content.carry.isEmpty {
                Text(L("有 UTF-8 字符跨越分段边界。Base64 保留本页原始字节。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                Text(content.map { String($0.value.prefix(sampleCharacters)) }
                     ?? page.bytes.prefix(sampleBytes).base64EncodedString())
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            }
            .frame(height: 170)
            .border(.quaternary)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("binary-file-page-output")
            if content.map({ $0.value.count > sampleCharacters }) ?? (page.bytes.count > sampleBytes) {
                Text(L("此处只预览页首。复制按钮可获取本页内容。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}
