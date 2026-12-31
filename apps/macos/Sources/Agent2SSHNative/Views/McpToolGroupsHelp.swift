import SwiftUI

struct McpToolGroupsHelp: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("MCP 工具组")).font(.headline)
            Text(L("客户端的 tools/list 默认列出 core 组 36 项。"))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                group("core", L("执行、文件、会话和连接"))
                group("ops", L("连接档案、共享记忆、转发、剧本、片段和高级文件操作"))
                group("admin", L("主机、服务、审批、Webhook 和团队配置"))
                group("rules", L("脱敏、高亮和 SSH 算法偏好"))
                group("diagnostics", L("诊断、指标、健康状态和审计导出"))
            }
            Text(L("调用 ssh_load_tools 可在当前 MCP 会话中列出或加载可选组。用 AGENT2SSH_MCP_TOOLS=all 启动 MCP 服务可列出全部 104 项。"))
            Text(L("工具组只影响客户端列出的工具。每次调用仍受当前服务的授权策略约束。命令面板显示原生操作入口。"))
        }
        .font(.callout)
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mcp-tool-groups-help")
    }

    private func group(_ name: String, _ summary: String) -> some View {
        GridRow {
            Text(name).font(.system(.callout, design: .monospaced))
            Text(summary)
        }
    }
}
