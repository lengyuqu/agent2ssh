import SwiftUI
import UniformTypeIdentifiers

private let independentFileDragType = UTType(exportedAs: "com.agent2ssh.native.independent-file-transfer")

extension View {
    @MainActor
    func independentFileDrag(_ drag: IndependentFileDragSession, entry: FileEntry,
                             from: IndependentFilePaneModel, to: IndependentFilePaneModel) -> some View {
        onDrag {
            let provider = NSItemProvider()
            guard let token = drag.start(entry: entry, from: from, to: to) else { return provider }
            let data = Data(token.uuidString.utf8)
            provider.registerDataRepresentation(forTypeIdentifier: independentFileDragType.identifier,
                                                visibility: .ownProcess) { completion in
                completion(data, nil)
                return nil
            }
            return provider
        }
    }

    @MainActor
    func independentFileDrop(_ drag: IndependentFileDragSession, from: IndependentFilePaneModel,
                             to: IndependentFilePaneModel, isTargeted: Binding<Bool>) -> some View {
        onDrop(of: [independentFileDragType], delegate: IndependentFileDropDelegate(
            drag: drag, from: from, to: to, isTargeted: isTargeted))
    }
}

@MainActor
private struct IndependentFileDropDelegate: DropDelegate {
    let drag: IndependentFileDragSession
    let from: IndependentFilePaneModel
    let to: IndependentFilePaneModel
    @Binding var isTargeted: Bool

    func validateDrop(info: DropInfo) -> Bool {
        drag.accepts(from: from, to: to) && info.hasItemsConforming(to: [independentFileDragType])
    }

    func dropEntered(info: DropInfo) { isTargeted = validateDrop(info: info) }
    func dropExited(info: DropInfo) { isTargeted = false }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        let providers = info.itemProviders(for: [independentFileDragType])
        guard validateDrop(info: info), providers.count == 1, let provider = providers.first else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: independentFileDragType.identifier) { data, _ in
            guard let data, let value = String(data: data, encoding: .utf8), let token = UUID(uuidString: value) else {
                return
            }
            Task { @MainActor in
                guard let intent = drag.take(token, from: from, to: to) else { return }
                await from.previewTransfer(to: to, intent: intent)
            }
        }
        return true
    }
}
