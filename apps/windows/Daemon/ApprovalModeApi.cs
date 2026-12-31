using System;
using System.Linq;

namespace Agent2SSHNative;

/// <summary>
/// PW11: the daemon's approval posture. The wire value is the same three strings the daemon
/// persists — `ask`, `auto`, `full` — so no translation happens here.
/// </summary>
internal sealed record ApprovalMode(string Mode)
{
    internal static readonly (string Id, string Title, string Detail)[] Choices =
    [
        ("ask", "逐条询问", "策略要求审批或命令为高风险、极高风险时，需要人工确认。force 不能代替确认。"),
        ("auto", "自动放行低中风险", "低、中风险自动放行。高风险和内置极高风险命令仍需人工确认。禁止规则继续生效。"),
        ("full", "全部放行", "跳过 Agent 常规及高风险审批。交互终端的高风险命令和所有内置极高风险命令仍需确认。禁止规则继续生效。")
    ];

    internal string Title => Choices.FirstOrDefault(item => item.Id == Mode).Title ?? Mode;

    internal string Detail => Choices.FirstOrDefault(item => item.Id == Mode).Detail ?? "";

    internal bool IsFull => string.Equals(Mode, "full", StringComparison.OrdinalIgnoreCase);
}
