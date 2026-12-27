using Agent2SSHNative;

internal static class HostReferenceTests
{
    internal static void Verify()
    {
        VerifyProxies();
        VerifyKeys();
        Console.WriteLine("PASS host references match the resource and revalidate the instance and host definition");
    }

    private static void VerifyProxies()
    {
        var instance = Guid.NewGuid();
        var proxy = new HostProxy("fixture-proxy-a", "Shared display name", "http", "127.0.0.1", 40101, null);
        var different = proxy with { Id = "fixture-proxy-b", Port = 40102 };
        var empty = proxy with { Id = "fixture-proxy-empty", Port = 40103 };
        var alpha = new HostEntry("alpha", "127.0.0.1", "fixture", 2200, ["fixture"],
            ProxyId: proxy.Id, Group: "fixture");
        var beta = alpha with { Name = "beta", Port = 2201 };
        var other = alpha with { Name = "same-name-proxy", ProxyId = different.Id };
        var caseVariant = alpha with { Name = "case-variant-id", ProxyId = proxy.Id.ToUpperInvariant() };
        var snapshot = new HostReferenceSnapshot(instance, [other, beta, caseVariant, alpha],
            [proxy, different, empty], []);

        var rows = snapshot.References(proxy);
        Assert(rows.Select(row => row.Host.Name).SequenceEqual(["alpha", "beta"]), "proxy references bind the unique ID");
        Assert(snapshot.References(different).Single().Host.Name == other.Name, "same display name has its own references");
        Assert(snapshot.ContainsResource(empty) && snapshot.References(empty).Length == 0, "present zero-reference proxy");
        Assert(!snapshot.ContainsResource(proxy with { Name = "renamed" }), "missing definition is distinct from zero references");
        Assert(!snapshot.ContainsResource(proxy with { Id = "missing" }), "missing proxy is distinct from zero references");

        var target = rows[0];
        var readBack = alpha with { Tags = ["fixture"] };
        Assert(ReferenceEquals(target.Resolve(snapshot with { Hosts = [readBack, beta] }), readBack),
            "resolve returns the reloaded exact alias");
        Assert(target.Resolve(snapshot with { Instance = Guid.NewGuid() }) == null, "daemon instance changed");
        Assert(target.Resolve(snapshot with { Hosts = [alpha with { Name = "renamed" }, beta] }) == null,
            "alias renamed");
        Assert(target.Resolve(snapshot with { Hosts = [alpha with { ProxyId = different.Id }, beta] }) == null,
            "proxy assignment changed");
        Assert(target.Resolve(snapshot with { Hosts = [alpha with { Port = 2202 }, beta] }) == null,
            "host endpoint changed");
        Assert(target.Resolve(snapshot with { Hosts = [alpha with { InitCommand = "true" }, beta] }) == null,
            "host definition changed");
        Assert(target.Resolve(snapshot with { Hosts = [alpha with { Tags = ["moved"] }, beta] }) == null,
            "host tags changed");
        Assert(target.Resolve(snapshot with { Proxies = [proxy with { Name = "renamed" }, different] }) == null,
            "proxy definition changed under the same ID");
        Assert(target.Resolve(snapshot with { Proxies = [different] }) == null, "proxy deleted");
        Assert(target.Resolve(snapshot with { Proxies = [proxy, proxy] }) == null, "ambiguous proxy ID");
        Assert(target.Resolve(snapshot with { Hosts = [alpha, alpha] }) == null, "ambiguous alias");
    }

    private static void VerifyKeys()
    {
        const string home = @"C:\b13-fixture";
        const string managedPath = @"C:\b13-fixture\managed\id-fixture";
        var key = new ManagedKey("id-fixture", managedPath, managedPath + ".pub", null, "ed25519", null);
        var empty = key with { Name = "id-fixture-2", PrivatePath = managedPath + "-2" };
        var alpha = new HostEntry("key-alpha", "127.0.0.1", KeyPath: managedPath);
        var beta = alpha with { Name = "key-beta", KeyPath = @"c:/B13-FIXTURE/managed/./id-fixture" };
        var other = alpha with { Name = "external-same-filename", KeyPath = @"C:\b13-fixture\unmanaged\id-fixture" };
        var snapshot = new HostReferenceSnapshot(Guid.NewGuid(), [alpha, beta, other], [], [key, empty]);
        var rows = snapshot.References(key);

        Assert(rows.Select(row => row.Host.Name).SequenceEqual(["key-alpha", "key-beta"]),
            "managed path equality ignores Windows separators and letter case without comparing filenames");
        Assert(snapshot.ContainsResource(empty) && snapshot.References(empty).Length == 0, "present unused managed key");
        Assert(HostReferenceTarget.SameKeyPath("~/managed/id-fixture", managedPath, home), "tilde slash path");
        Assert(HostReferenceTarget.SameKeyPath(@"~\managed\id-fixture", managedPath, home), "tilde backslash path");
        Assert(HostReferenceTarget.SameKeyPath(@"\\?\C:\b13-fixture\managed\id-fixture", managedPath, home),
            "Windows extended path");
        Assert(!HostReferenceTarget.SameKeyPath(@"managed\id-fixture", managedPath, home), "unknown daemon cwd");
        Assert(!HostReferenceTarget.SameKeyPath("C:\0broken", managedPath, home), "malformed key path");
        Assert(!HostReferenceTarget.SameKeyPath("", managedPath, home), "unconfigured key");

        var target = rows[0];
        Assert(target.Resolve(snapshot) == alpha, "unchanged managed key reference");
        Assert(target.Resolve(snapshot with { Keys = [key with { PublicKey = "fixture replacement" }, empty] }) == null,
            "managed key replacement on the same path");
        Assert(target.Resolve(snapshot with { Keys = [key with { CreatedAt = DateTimeOffset.UnixEpoch }, empty] }) == null,
            "key creation changed with identical path and public key");
        Assert(target.Resolve(snapshot with { Keys = [empty] }) == null, "managed key removed");
        Assert(target.Resolve(snapshot with { Hosts = [alpha with { KeyPath = other.KeyPath }, beta] }) == null,
            "host path moved to same filename outside the managed directory");
    }

    private static void Assert(bool result, string description)
    {
        if (!result) throw new InvalidOperationException($"Host references: {description}");
    }
}
