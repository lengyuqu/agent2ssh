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
        ("ask", "逐条询问", "策略命中或高风险命令会弹出审批卡，由你决定。"),
        ("auto", "自动放行低中风险", "风险引擎自行放行低与中风险，只有高风险仍需要你决定。"),
        ("full", "全部放行", "不再弹出任何审批卡。禁止规则与审计依然生效——放行不等于不受监督。")
    ];

    internal string Title => Choices.FirstOrDefault(item => item.Id == Mode).Title ?? Mode;

    internal string Detail => Choices.FirstOrDefault(item => item.Id == Mode).Detail ?? "";

    internal bool IsFull => string.Equals(Mode, "full", StringComparison.OrdinalIgnoreCase);
}
