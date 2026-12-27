using System;
using System.IO;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record HostReferenceSnapshot(Guid Instance, HostEntry[] Hosts, HostProxy[] Proxies, ManagedKey[] Keys,
    bool RegisteredService = false)
{
    internal object? FindResource(object resource) => resource switch
    {
        HostProxy proxy when Proxies.Count(current => current.Id == proxy.Id) == 1 && Proxies.Contains(proxy) => proxy,
        ManagedKey key when Keys.Where(current => current.Name == key.Name).Take(2).ToArray() is [var current] &&
            key.SameInventoryEntry(current) => current,
        _ => null
    };

    internal bool ContainsResource(object resource) => FindResource(resource) != null;

    internal HostReferenceTarget[] References(object resource) => FindResource(resource) is { } present
        ? Hosts.GroupBy(host => host.Name, StringComparer.Ordinal)
            .Where(group => group.Count() == 1)
            .Select(group => group.First())
            .Where(host => HostReferenceTarget.Matches(present, host, RegisteredService))
            .OrderBy(host => host.Name, StringComparer.CurrentCultureIgnoreCase)
            .ThenBy(host => host.Name, StringComparer.Ordinal)
            .Select(host => new HostReferenceTarget(Instance, present, host, RegisteredService))
            .ToArray()
        : [];
}

internal sealed record HostReferenceTarget(Guid Instance, object Resource, HostEntry Host, bool RegisteredService = false)
{
    internal HostEntry? Resolve(HostReferenceSnapshot current)
    {
        if (Instance != current.Instance || RegisteredService != current.RegisteredService ||
            current.FindResource(Resource) is not { } resource) return null;
        var candidates = current.Hosts.Where(host => host.Name == Host.Name).Take(2).ToArray();
        if (candidates is not [var candidate] || !Matches(resource, candidate, RegisteredService)) return null;
        // Tags deserialize into a fresh array on every read.
        return Host == (candidate with { Tags = Host.Tags }) &&
            (Host.Tags ?? []).SequenceEqual(candidate.Tags ?? [], StringComparer.Ordinal)
            ? candidate : null;
    }

    internal static bool Matches(object resource, HostEntry host, bool registeredService = false) => resource switch
    {
        HostProxy proxy => host.ProxyId == proxy.Id,
        ManagedKey key when string.IsNullOrWhiteSpace(host.KeyPath) => false,
        ManagedKey { HostReferences: { } reported } => reported.Any(reference =>
            reference != null && reference.Alias == host.Name && reference.KeyPath == host.KeyPath),
        ManagedKey key when registeredService => key.PrivatePath == host.KeyPath && IsAbsolutePeerPath(key.PrivatePath),
        ManagedKey key => SameKeyPath(host.KeyPath, key.PrivatePath),
        _ => false
    };

    // A legacy peer may be running on a different OS. Compare only identical absolute paths
    // without asking the Windows filesystem to interpret peer separators, case or home.
    private static bool IsAbsolutePeerPath(string path) => !path.Contains('\0') &&
        (path.StartsWith('/') || path.StartsWith(@"\\", StringComparison.Ordinal) ||
         (path.Length >= 3 && char.IsAsciiLetter(path[0]) && path[1] == ':' && path[2] is '\\' or '/'));

    internal static bool SameKeyPath(string? configuredPath, string managedPath, string? home = null)
    {
        if (string.IsNullOrWhiteSpace(configuredPath)) return false;
        try
        {
            if (configuredPath.StartsWith("~/", StringComparison.Ordinal) ||
                configuredPath.StartsWith(@"~\", StringComparison.Ordinal))
            {
                home ??= Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                if (home.Length == 0) return false;
                configuredPath = Path.Join(home, configuredPath[2..]);
            }
            // The app and daemon can have different working directories. Compare complete paths
            // and never infer a managed path from the host's filename or from the app's directory.
            return Path.IsPathFullyQualified(configuredPath) && Path.IsPathFullyQualified(managedPath) &&
                StringComparer.OrdinalIgnoreCase.Equals(NormalizeKeyPath(configuredPath), NormalizeKeyPath(managedPath));
        }
        catch (ArgumentException) { return false; }
        catch (NotSupportedException) { return false; }
    }

    private static string NormalizeKeyPath(string path)
    {
        if (path.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase)) path = @"\\" + path[8..];
        else if (path.StartsWith(@"\\?\", StringComparison.Ordinal)) path = path[4..];
        return Path.GetFullPath(path);
    }
}
