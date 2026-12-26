import AppKit

enum HelpCatalog {
    struct Topic: Identifiable {
        let title: String
        let icon: String
        let documents: [Document]
        var id: String { icon }
    }

    struct Document: Identifiable {
        let title: String
        let path: String
        var id: String { path }
        var address: String { "https://github.com/lengyuqu/agent2ssh/blob/main/" + path }
    }

    struct Example: Identifiable {
        let id: String
        let action: String
        let command: String

        @MainActor
        func copy(to pasteboard: NSPasteboard) -> Bool {
            pasteboard.clearContents()
            return pasteboard.setString(command, forType: .string)
        }
    }

    static var topics: [Topic] {
        [
            Topic(title: L("入门与命令行"), icon: "terminal", documents: [
                .init(title: L("入门指南"), path: "README-zh_CN.md"),
                .init(title: L("CLI 快速开始"), path: "docs/guides/cli-quickstart.md"),
            ]),
            Topic(title: L("连接与配置"), icon: "slider.horizontal.3", documents: [
                .init(title: L("配置指南"), path: "docs/guides/configuration-guide.md"),
                .init(title: L("Web 控制台指南"), path: "docs/guides/web-console-guide.md"),
            ]),
            Topic(title: L("Agent 与审批"), icon: "person.crop.circle.badge.checkmark", documents: [
                .init(title: L("MCP 快速开始"), path: "docs/guides/mcp-quickstart.md"),
                .init(title: L("工具与审批规则"), path: "docs/skills.md"),
            ]),
            Topic(title: L("接口与排障"), icon: "stethoscope", documents: [
                .init(title: L("常见问题与帮助"), path: "docs/guides/help.md"),
                .init(title: L("Daemon API"), path: "docs/api.yaml"),
            ]),
        ]
    }

    static var examples: [Example] {
        [
            .init(id: "daemon-status", action: L("检查本地服务"),
                  command: "agent2ssh daemon status --json"),
            .init(id: "host-list", action: L("列出本地配置中的主机"),
                  command: "agent2ssh host list --json"),
            .init(id: "ssh-exec", action: L("在示例主机上查看运行时间"),
                  command: "agent2ssh exec example-host 'uptime'"),
            .init(id: "remote-host-list", action: L("读取示例远程服务的主机"),
                  command: "agent2ssh --daemon example-remote host list --json"),
            .init(id: "remote-doctor", action: L("检查示例远程服务"),
                  command: "agent2ssh doctor --daemon example-remote --json"),
        ]
    }
}
