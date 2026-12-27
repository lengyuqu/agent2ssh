import Foundation

enum RemoteConnectionAction: String, Sendable {
    case connect, disconnect, reconnect

    static let capability = "remote.workflow.connection_control"

    var title: String {
        switch self {
        case .connect: L("保持连接")
        case .disconnect: L("断开连接")
        case .reconnect: L("重连")
        }
    }

    var icon: String {
        switch self {
        case .connect: "link"
        case .disconnect: "link.badge.minus"
        case .reconnect: "arrow.clockwise"
        }
    }

    var confirmationTitle: String? {
        switch self {
        case .connect: nil
        case .disconnect: L("断开保持连接？")
        case .reconnect: L("重新建立保持连接？")
        }
    }

    func isAvailable(for status: RemoteHostConnectionStatus?) -> Bool {
        switch (self, status) {
        case (.connect, .unretained), (.connect, .automatic),
             (.disconnect, .retained), (.disconnect, .unhealthy),
             (.reconnect, .retained), (.reconnect, .unhealthy):
            true
        default:
            false
        }
    }
}

struct RemoteConnectionPlan: Sendable {
    struct Body: Encodable, Sendable {
        let expectedRoute: RemoteEditorRoutePayload
    }

    let action: RemoteConnectionAction
    let service: String
    let instance: UUID
    let revision: UUID
    let route: SharedHostRoute

    var host: String { route.host.name }
    var path: String { "/connections/\(DaemonSettings.pathSegment(host))/\(action.rawValue)" }
    var body: Body { .init(expectedRoute: .init(route: route)) }

    func matches(service: String?, instance: UUID, revision: UUID?, route: SharedHostRoute?) -> Bool {
        guard service == self.service, instance == self.instance, revision == self.revision,
              let route else { return false }
        return body.expectedRoute == RemoteEditorRoutePayload(route: route)
    }
}

enum RemoteConnectionFeedback {
    case submitting
    case accepted(RemoteConnectionAction)
    case refused(String)
    case unknown

    var message: String {
        switch self {
        case .submitting: L("正在处理连接。若需审批，请在审阅中处理。")
        case .accepted(let action): L("服务已确认：\(action.title)")
        case .refused(let message): message
        case .unknown: L("操作结果待确认。请核对连接状态；请求未自动重发。")
        }
    }

    static func failure(_ error: any Error) -> Self {
        if let daemon = error as? DaemonError {
            if daemon.kind == .resultUnknown || daemon.code == "remote_connection_result_unknown" {
                return .unknown
            }
            if daemon.code == "route_changed" {
                return .refused(L("主机连接配置已变化，请重新选择目标。"))
            }
        }
        return .refused(error.localizedDescription)
    }
}
