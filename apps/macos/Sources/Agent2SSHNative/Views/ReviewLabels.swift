import Foundation

enum ReviewLabels {
    static let auditDecisions = ["approved", "approved_rewritten", "rejected", "timed_out", "auto_allowed", "blocked"]
    static let auditResults = ["success", "not_executed", "blocked", "error", "timeout", "terminal_input", "unknown"]

    static func decision(_ value: String) -> String {
        switch value.lowercased() {
        case "pending": "待审批"
        case "approved": "已批准"
        case "approved_rewritten": "已批准改写"
        case "rejected": "已拒绝"
        case "timedout", "timed_out": "已超时"
        case "revoked": "已撤销"
        case "auto_allowed": "策略放行"
        case "blocked": "策略阻止"
        default: value
        }
    }

    static func outcome(_ value: String) -> String {
        switch value {
        case "success": "成功"
        case "not_executed": "未执行"
        case "terminal_input": "已送入终端"
        case "blocked": "已阻止"
        case "error": "出错"
        case "timeout": "已超时"
        case "unknown": "缺少结果"
        default: value
        }
    }

    static func risk(_ value: String) -> String {
        switch value.lowercased() {
        case "low": "低风险"
        case "medium": "中风险"
        case "high": "高风险"
        case "blocked": "已阻止"
        default: value
        }
    }

    static func event(_ value: String) -> String {
        switch value {
        case "approval_requested": "请求审批"
        case "approval_responded": "审批已处理"
        case "gate_changed": "执行状态已更新"
        case "gate_rejected": "执行开关已阻止请求"
        case "limit_rejected": "请求触发执行限制"
        case "exec_started": "开始执行"
        case "exec_completed": "执行结束"
        case "session_opened": "会话已打开"
        case "session_closed": "会话已结束"
        case "host_connected": "主机已连接"
        case "host_disconnected": "主机已断开"
        case "audit_rotated": "审计日志已滚动"
        case "config_changed": "配置已更新"
        case "anomaly_detected": "发现异常"
        default: value
        }
    }
}
