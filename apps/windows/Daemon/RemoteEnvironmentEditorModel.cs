using System;
using System.IO;
using System.Linq;
using System.Text.Json.Serialization;

namespace Agent2SSHNative;

internal sealed record RemoteEnvironmentBinding(MonitorHealth Local, MonitorHealth Remote, string Alias,
    string Registry, bool Trusted)
{
    internal const string Capability = "remote.workflow.service_management";
    internal string Prefix => $"remote-workflow/{Uri.EscapeDataString(Alias)}/{Registry}/{Remote.InstanceId:D}/";
    internal string File => $"{Remote.ConfigDir.TrimEnd('/', '\\')}/environments.toml";

    internal bool SameTarget(RemoteEnvironmentBinding current) =>
        Alias == current.Alias && Registry == current.Registry && Trusted == current.Trusted &&
        !current.Local.RestartedSince(Local) && !current.Remote.RestartedSince(Remote);
}

internal sealed record RemoteEnvironmentDefinition([property: JsonRequired] string Id,
    string? Description, string? Base, string? Distro, string? Cwd,
    [property: JsonRequired] string[] EnvNames, [property: JsonRequired] bool HasPrelude)
{
    internal LocalEnvironmentDefinition VisibleDefinition => new(Id, Description, Base, Distro, Cwd, null,
        new(StringComparer.Ordinal));

    internal bool SameVisibleFields(RemoteEnvironmentDefinition other) =>
        LocalEnvironmentEditorModel.SameDefinition(VisibleDefinition, other.VisibleDefinition) &&
        HasPrelude == other.HasPrelude && EnvNames.ToHashSet(StringComparer.Ordinal).SetEquals(other.EnvNames);
}

internal sealed record RemoteEnvironmentSnapshot([property: JsonRequired] string Revision,
    [property: JsonRequired] RemoteEnvironmentDefinition[] Definitions, string? Diagnostic)
{
    internal RemoteEnvironmentSnapshot Verify()
    {
        // A malformed response cannot become the baseline for editing protected fields.
        if (string.IsNullOrEmpty(Revision) || Definitions == null ||
            Definitions.Any(row => row == null || string.IsNullOrEmpty(row.Id) || row.EnvNames == null ||
                row.EnvNames.Any(string.IsNullOrEmpty) ||
                row.EnvNames.Distinct(StringComparer.Ordinal).Count() != row.EnvNames.Length))
            throw new InvalidDataException("登记服务返回的环境定义无法读取。");
        return this;
    }

    internal LocalEnvironmentSnapshot VisibleSnapshot =>
        new(Revision, Definitions.Select(row => row.VisibleDefinition).ToArray(), Diagnostic);

    internal bool MatchesPreview(string originalRevision, RemoteEnvironmentSnapshot preview) =>
        Revision != originalRevision && Definitions.Length == preview.Definitions.Length &&
        Definitions.Zip(preview.Definitions).All(pair => pair.First.SameVisibleFields(pair.Second));
}

internal sealed record RemoteEnvironmentEdit(LocalEnvironmentEdit Request, string[] RetainEnv, bool RetainPrelude)
{
    internal static RemoteEnvironmentEdit Preserve(LocalEnvironmentEdit edit, RemoteEnvironmentDefinition? original,
        string[] names, bool prelude) => edit.Action == "save" && original != null
        ? new(edit, original.EnvNames.Where(name => names.Contains(name, StringComparer.Ordinal)).ToArray(),
            prelude && original.HasPrelude)
        : new(edit, [], false);

    internal bool SameDraft(LocalEnvironmentDefinition original, RemoteEnvironmentDefinition? protectedFields) =>
        Request.Definition is { } definition && LocalEnvironmentEditorModel.SameDefinition(original, definition) &&
        (protectedFields == null || RetainPrelude == protectedFields.HasPrelude &&
            protectedFields.EnvNames.ToHashSet(StringComparer.Ordinal).SetEquals(RetainEnv));
}
