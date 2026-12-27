using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace Agent2SSHNative;

internal static class LocalEnvironmentEditorModel
{
    internal static readonly string[] Bases = ["default", "pwsh", "cmd", "gitbash", "vs", "wsl"];

    internal static string? Validate(LocalEnvironmentDefinition item, string? originalId,
        LocalEnvironmentSnapshot snapshot, bool remote = false, int retainedVariables = 0)
    {
        if (!Regex.IsMatch(item.Id, @"\A[a-z0-9][a-z0-9_-]{0,31}\z"))
            return "环境 ID 需要 1 至 32 个小写字母、数字、短横线或下划线，并以字母或数字开头。";
        if (Bases.Contains(item.Id) || item.Id is "local" or "docker" or "wslc" or "apple")
            return "该 ID 已由内置环境或运行时使用。";
        if (snapshot.Definitions.Count(row => row.Id == item.Id) > (originalId == item.Id ? 1 : 0))
            return "该环境 ID 已存在。";
        if (item.Base is { } shell && !Bases.Contains(shell.Trim().ToLowerInvariant()))
            return "请选择有效的基底 Shell。";
        bool wsl = item.Base?.Trim().Equals("wsl", StringComparison.OrdinalIgnoreCase) == true;
        if (item.Distro != null && (!wsl || !Regex.IsMatch(item.Distro, @"\A(?!-)[A-Za-z0-9._-]+\z")))
            return "发行版仅用于 WSL，名称支持字母、数字、点、短横线和下划线，不可以短横线开头。";
        if (item.Cwd is { } cwd && (cwd.Contains('\0') ||
            !remote && !(Path.IsPathFullyQualified(cwd) || cwd.StartsWith("~/", StringComparison.Ordinal) || cwd.StartsWith("~\\", StringComparison.Ordinal))))
            return "工作目录需要使用绝对路径或 ~/ 开头的路径。";
        if (item.Prelude is { } prelude && (string.IsNullOrWhiteSpace(prelude) || prelude.Contains('\r') ||
            prelude.Contains('\n') || prelude.Contains('\0') || Encoding.UTF8.GetByteCount(prelude.Trim()) > 4096))
            return "前置命令需要填写单行，长度最多 4096 字节。";
        int variableCount = item.Env.Count + retainedVariables;
        if (wsl && variableCount != 0) return "WSL 请在前置命令使用 export 设置变量。";
        if (variableCount > 64) return "最多可设置 64 个变量。";
        foreach (var (name, value) in item.Env)
        {
            if (!Regex.IsMatch(name, @"\A[A-Za-z_][A-Za-z0-9_]*\z") ||
                name.Equals("AGENT2SSH_LOCAL_EXEC_DEPTH", StringComparison.OrdinalIgnoreCase))
                return $"变量名「{name}」无效或为保留名称。";
            if (value.Contains('\0') || Encoding.UTF8.GetByteCount(value) > 8192)
                return $"变量「{name}」的值不能含空字符，长度最多 8192 字节。";
        }
        return null;
    }

    internal static bool SameDefinition(LocalEnvironmentDefinition left, LocalEnvironmentDefinition right) =>
        left.Id == right.Id && left.Description == right.Description && left.Base == right.Base &&
        left.Distro == right.Distro && left.Cwd == right.Cwd && left.Prelude == right.Prelude &&
        left.Env.Count == right.Env.Count && left.Env.All(pair => right.Env.TryGetValue(pair.Key, out var value) && value == pair.Value);

    internal static bool Observed(LocalEnvironmentEdit edit, LocalEnvironmentSnapshot snapshot) =>
        edit.ExpectedRevision != snapshot.Revision && (edit.Definition is { } wanted
            ? snapshot.Definitions.Count(item => item.Id == wanted.Id) == 1 &&
                snapshot.Definitions.Any(item => SameDefinition(item, wanted)) &&
                (edit.OriginalId == wanted.Id || snapshot.Definitions.All(item => item.Id != edit.OriginalId))
            : edit.Action == "delete" && snapshot.Definitions.All(item => item.Id != edit.Id));
}
