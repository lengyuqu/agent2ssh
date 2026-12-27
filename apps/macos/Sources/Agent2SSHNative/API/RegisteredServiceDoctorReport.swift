import Foundation

struct RegisteredServiceDoctorReport: Decodable, Sendable {
    enum Status: String, Decodable, Sendable {
        case ok, warning, error

        var label: String {
            switch self {
            case .ok: L("通过")
            case .warning: L("警告")
            case .error: L("失败")
            }
        }
    }

    struct Check: Decodable, Sendable, Identifiable {
        enum ID: String, Decodable, Sendable {
            case daemon
            case configDirectory = "config_directory"
            case hostsConfig = "hosts_config"
            case embeddedSSH = "embedded_ssh"
            case embeddedKeygen = "embedded_keygen"

            var label: String {
                switch self {
                case .daemon: L("服务进程")
                case .configDirectory: L("配置目录")
                case .hostsConfig: L("主机配置")
                case .embeddedSSH: L("内置 SSH 传输")
                case .embeddedKeygen: L("内置密钥生成")
                }
            }
        }

        enum Detail: String, Decodable, Sendable {
            case serving, available, unavailable, loaded, defaults, invalid, unreadable
            case notChecked = "not_checked"
            case builtIn = "built_in"

            var label: String {
                switch self {
                case .serving: L("正在响应请求。")
                case .available: L("服务配置目录可用。")
                case .unavailable: L("服务配置目录不可用。")
                case .loaded: L("主机配置文件可读取并符合配置格式。")
                case .defaults: L("尚未保存主机配置，服务使用默认设置。")
                case .invalid: L("主机配置文件的格式无效。")
                case .unreadable: L("无法读取主机配置文件。")
                case .notChecked: L("需要可用的服务配置目录才能检查主机配置。")
                case .builtIn: L("随当前服务构建提供。")
                }
            }
        }

        let id: ID
        let status: Status
        let detail: Detail
    }

    let version: String
    let uptimeSecs: UInt64
    let overallStatus: Status
    let checks: [Check]
}
