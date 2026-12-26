import SwiftUI

struct ContainerCapturePicker: View {
    let store: ContainerStore
    let model: ExecutionModel
    @State private var showing = false

    var body: some View {
        Button {
            showing = true
        } label: {
            Label(L("选择容器…"), systemImage: "shippingbox")
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .disabled(!store.supportsCapture)
        .help(store.supportsCapture ? L("选择用于单次命令捕获的容器。")
              : L("当前 daemon 不支持核对容器身份后执行。"))
        .accessibilityIdentifier("exec-container-targets")
        .popover(isPresented: $showing, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("容器执行目标")).font(.headline)
                    Spacer()
                    if store.captureLoading { ProgressView().controlSize(.small) }
                    Button(L("刷新"), systemImage: "arrow.clockwise") {
                        Task { await store.refreshCaptureChoices() }
                    }
                    .disabled(store.captureLoading)
                    .accessibilityIdentifier("exec-container-refresh")
                }
                if let failure = store.captureFailure {
                    Text(failure).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("exec-container-error")
                } else if store.captureChoices.isEmpty && !store.captureLoading {
                    Text(L("未发现正在运行的容器。")).font(.caption).foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(platforms, id: \.self) { platform in
                            Text(platformTitle(platform)).font(.caption.weight(.semibold))
                            ForEach(store.captureChoices.filter { $0.platform == platform }) { target in
                                targetRow(target)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 280)
            }
            .padding(12)
            .frame(width: 330)
            .task { await store.refreshCaptureChoices() }
        }
    }

    private var platforms: [String] { Array(Set(store.captureChoices.map(\.platform))).sorted() }

    private func platformTitle(_ platform: String) -> String {
        switch platform {
        case "docker": "Docker"
        case "apple": "Apple container"
        case "wslc": "wslc"
        case "k8s": "Kubernetes"
        default: platform
        }
    }

    private func targetRow(_ target: ContainerDiscoveryTarget) -> some View {
        let issue = store.captureIssue(for: target)
        return VStack(alignment: .leading, spacing: 3) {
            Button {
                model.setSingleTarget(.container(ContainerCaptureTarget(target)))
                showing = false
            } label: {
                VStack(alignment: .leading) {
                    Text(target.containerName)
                    Text("\(target.context) · \(target.containerId)")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(issue != nil || store.captureLoading)
            .accessibilityIdentifier("exec-container-\(target.id)")
            if let issue {
                Text(issue).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
