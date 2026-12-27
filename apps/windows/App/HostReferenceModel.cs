using System;
using System.IO;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record HostReferenceSnapshot(Guid Instance, HostEntry[] Hosts, HostProxy[] Proxies, ManagedKey[] Keys)
{
    internal bool ContainsResource(object resource) => resource switch
    {
        HostProxy proxy => Proxies.Count(current => current.Id == proxy.Id) == 1 && Proxies.Contains(proxy),
        ManagedKey key => Keys.Count(current => current.Name == key.Name) == 1 && Keys.Contains(key),
        _ => false
    };

    internal HostReferenceTarget[] References(object resource) => ContainsResource(resource)
        ? Hosts.GroupBy(host => host.Name, StringComparer.Ordinal)
            .Where(group => group.Count() == 1)
            .Select(group => group.First())
            .Where(host => HostReferenceTarget.Matches(resource, host))
            .OrderBy(host => host.Name, StringComparer.CurrentCultureIgnoreCase)
            .ThenBy(host => host.Name, StringComparer.Ordinal)
            .Select(host => new HostReferenceTarget(Instance, resource, host))
            .ToArray()
        : [];
}

internal sealed record HostReferenceTarget(Guid Instance, object Resource, HostEntry Host)
{
    internal HostEntry? Resolve(HostReferenceSnapshot current)
    {
        if (Instance != current.Instance || !current.ContainsResource(Resource)) return null;
        var candidates = current.Hosts.Where(host => host.Name == Host.Name).Take(2).ToArray();
        if (candidates is not [var candidate] || !Matches(Resource, candidate)) return null;
        // Tags deserialize into a fresh array on every read.
        return Host == (candidate with { Tags = Host.Tags }) &&
            (Host.Tags ?? []).SequenceEqual(candidate.Tags ?? [], StringComparer.Ordinal)
            ? candidate : null;
    }

    internal static bool Matches(object resource, HostEntry host) => resource switch
    {
        HostProxy proxy => host.ProxyId == proxy.Id,
        ManagedKey key => SameKeyPath(host.KeyPath, key.PrivatePath),
        _ => false
    };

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
