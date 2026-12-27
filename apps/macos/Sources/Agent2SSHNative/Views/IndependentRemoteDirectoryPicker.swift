import SwiftUI

@MainActor
struct IndependentRemoteDirectoryPicker: View {
    struct Target: Identifiable {
        let id = UUID()
        let location: IndependentFilePaneModel.Location
        let directory: String
    }

    let model: IndependentFilePaneModel
    let target: Target
    let id: String
    let dismiss: () -> Void
    @State private var browser: FileBrowser

    init(model: IndependentFilePaneModel, target: Target, id: String, dismiss: @escaping () -> Void) {
        self.model = model
        self.target = target
        self.id = id
        self.dismiss = dismiss
        _browser = State(initialValue: FileBrowser(path: target.directory))
    }

    private var current: Bool { model.currentLocation == target.location }

    var body: some View {
        @Bindable var browser = browser
        VStack(alignment: .leading, spacing: 10) {
            Text(L("选择目录") + " · " + model.address).font(.headline)
            HStack {
                Button(L("返回上级目录"), systemImage: "arrow.up") { load(FilePath.parent(browser.path)) }
                    .labelStyle(.iconOnly)
                    .disabled(!current || browser.loading || browser.path == "/")
                TextField(L("目录路径"), text: $browser.draft)
                    .font(.body.monospaced())
                    .onSubmit { load(browser.draft) }
                    .disabled(!current || browser.loading)
                    .accessibilityIdentifier(id + "-directory-picker-path")
                Toggle(L("显示隐藏文件"), isOn: $browser.showHidden).toggleStyle(.checkbox)
            }
            if let error = browser.failure?.policyExplanation ?? browser.error {
                Text(error).foregroundStyle(.orange).textSelection(.enabled)
            }
            List(browser.visible.filter(\.isDirectory)) { entry in
                Button {
                    load(FilePath.join(browser.path, entry.name))
                } label: {
                    Label(entry.name, systemImage: "folder")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .disabled(!current || browser.loading)
            }
            .frame(minHeight: 175)
            HStack {
                if browser.loading { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("取消"), action: dismiss).keyboardShortcut(.cancelAction)
                Button(L("选择目录")) {
                    model.chooseRemoteDirectory(browser.path, at: target.location)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!current || !browser.settled || browser.error != nil)
                .accessibilityIdentifier(id + "-directory-picker-confirm")
            }
        }
        .padding(16)
        .frame(width: 500)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id + "-directory-picker")
        .onAppear { load(target.directory) }
        .onDisappear { browser.cancelRead() }
    }

    private func load(_ path: String) {
        guard current, let endpoint = model.endpoint else { return }
        let candidate = path.hasPrefix("/") ? path : FilePath.join(browser.path, path)
        browser.load(candidate) { path in
            let listing = try await IndependentFileAPI.list(workspace: model.workspace, endpoint: endpoint,
                path: path, revision: target.location.binding.revision)
            guard current else { throw IndependentFileAPI.directoryChanged }
            return listing
        }
    }
}
