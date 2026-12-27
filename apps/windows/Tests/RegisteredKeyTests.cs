using System.Text.Json;
using Agent2SSHNative;

internal static class RegisteredKeyTests
{
    internal static void Verify()
    {
        ReadReportedReferences();
        RevalidateKeyAndHost();
        VerifyLegacyPeerPaths();
        VerifyBoundService();
        Console.WriteLine("PASS registered key references use authoritative evidence, verify visible hosts and bind the selected service");
    }

    private static void ReadReportedReferences()
    {
        const string fields = """
            "name":"id-fixture","private_path":"C:\\temp\\keys\\id-fixture",
            "public_path":"C:\\temp\\keys\\id-fixture.pub","key_type":"ed25519"
            """;
        var legacy = JsonSerializer.Deserialize<ManagedKey>("{" + fields + "}", DaemonClient.ReviewJson)!;
        var empty = JsonSerializer.Deserialize<ManagedKey>("{" + fields + ",\"host_references\":[]}", DaemonClient.ReviewJson)!;
        var reported = JsonSerializer.Deserialize<ManagedKey>("{" + fields + """
            ,"host_references":[{"alias":"peer-a","key_path":"~/.a2s/keys/id-fixture"}]}
            """, DaemonClient.ReviewJson)!;
        var host = new HostEntry("peer-a", "127.0.0.1", KeyPath: "~/.a2s/keys/id-fixture");
        var exact = host with { KeyPath = legacy.PrivatePath };

        Check(legacy.HostReferences == null && empty.HostReferences is { Length: 0 } && legacy != empty,
            "wire distinguishes missing host_references from an explicit empty array");
        Check(reported == (reported with { HostReferences = [.. reported.HostReferences!] }),
            "refreshing unchanged keys preserves local list and selection identity");
        Check(HostReferenceTarget.Matches(legacy, exact), "old local daemon can match confirmed path");
        Check(!HostReferenceTarget.Matches(empty, exact), "explicit local empty result never falls back");
        Check(!HostReferenceTarget.Matches(empty, exact, true), "explicit peer empty result never falls back");
        Check(HostReferenceTarget.Matches(reported, host), "reported local tilde path");
        Check(HostReferenceTarget.Matches(reported, host, true), "reported peer tilde path");
        Check(!HostReferenceTarget.Matches(reported, exact, true), "reported alias with an outdated key path");
        Check(!HostReferenceTarget.Matches(reported, host with { Name = "Peer-A" }, true), "alias case differs");
    }

    private static void RevalidateKeyAndHost()
    {
        var first = new HostEntry("shared", "127.0.0.1", Port: 42001, Tags: ["test"], KeyPath: "/peer/link");
        var second = first with { Name = "other", KeyPath = "/external/id-fixture" };
        var key = new ManagedKey("id-fixture", "/peer/keys/id-fixture", "/peer/keys/id-fixture.pub",
            "fixture public data", "ed25519", DateTimeOffset.UnixEpoch,
            [new(first.Name, first.KeyPath!), new("invisible", "/peer/hidden"), new(second.Name, "/falsely-reported")]);
        var snapshot = new HostReferenceSnapshot(Guid.NewGuid(), [first, second], [], [key], RegisteredService: true);
        var shown = snapshot.References(key).Single();
        Check(shown.Host == first, "only the current visible host and reported configured key path match");

        var readBack = first with { Tags = ["test"] };
        var rereadKey = key with { HostReferences = [new(first.Name, first.KeyPath!)] };
        Check(ReferenceEquals(shown.Resolve(snapshot with { Hosts = [readBack], Keys = [rereadKey] }), readBack),
            "fresh array allocation and a change to another reference do not invalidate the selected host");
        Check(shown.Resolve(snapshot with { RegisteredService = false }) == null, "peer reference cannot resolve locally");
        Check(shown.Resolve(snapshot with { Instance = Guid.NewGuid() }) == null, "peer instance changed");
        Check(shown.Resolve(snapshot with { Hosts = [first with { Port = 42002 }] }) == null, "same alias switched endpoint");
        Check(shown.Resolve(snapshot with { Hosts = [first with { KeyPath = "/peer/changed" }] }) == null, "host path changed");
        Check(shown.Resolve(snapshot with { Hosts = [first, first] }) == null, "ambiguous visible alias");
        Check(shown.Resolve(snapshot with { Hosts = [second] }) == null, "host no longer visible");
        Check(shown.Resolve(snapshot with { Keys = [rereadKey with { HostReferences = [] }] }) == null, "reference removed");
        Check(shown.Resolve(snapshot with { Keys = [rereadKey with { PublicKey = "replacement" }] }) == null,
            "key replaced under the same name and path");
        Check(shown.Resolve(snapshot with { Keys = [rereadKey, rereadKey] }) == null, "ambiguous key");
        Check(snapshot.References(key with { PrivatePath = second.KeyPath! }).Length == 0,
            "different directory with the same key basename");
    }

    private static void VerifyLegacyPeerPaths()
    {
        var key = new ManagedKey("id-fixture", "/keys/id-fixture", "/keys/id-fixture.pub", null, "ed25519", null);
        var host = new HostEntry("legacy", "127.0.0.1", KeyPath: key.PrivatePath);
        Check(HostReferenceTarget.Matches(key, host, true), "exact peer POSIX absolute path");
        Check(!HostReferenceTarget.Matches(key, host with { KeyPath = "/my/keys/id-fixture" }, true), "same basename elsewhere");
        Check(!HostReferenceTarget.Matches(key, host with { KeyPath = "/keys/./id-fixture" }, true), "peer dot segments not interpreted");
        Check(!HostReferenceTarget.Matches(key, host with { KeyPath = "~/keys/id-fixture" }, true), "peer home not guessed");
        Check(!HostReferenceTarget.Matches(key with { PrivatePath = "id-fixture" }, host with { KeyPath = "id-fixture" }, true),
            "relative lookup is not a proven peer path");
        key = key with { PrivatePath = @"D:\temp\id-fixture" };
        Check(HostReferenceTarget.Matches(key, host with { KeyPath = key.PrivatePath }, true), "exact peer Windows absolute path");
        Check(!HostReferenceTarget.Matches(key, host with { KeyPath = "d:/temp/id-fixture" }, true),
            "peer path conventions not guessed from the Windows client");
    }

    private static void VerifyBoundService()
    {
        var local = new MonitorHealth(true, "0.6.0", 1, @"C:\fixture\local",
            Guid.NewGuid(), 2, null, null, null, null);
        var peer = local with { Pid = 2, InstanceId = Guid.NewGuid(), ConfigDir = "/fixture/peer" };
        var original = new RegisteredKeyBinding("fixture", new string('a', 64), local, peer);
        Check(original.SameTarget(original with { Peer = peer with { UptimeSecs = 3 } }), "unchanged service");
        Check(!original.SameTarget(original with { Alias = "other" }), "selected service changed");
        Check(!original.SameTarget(original with { Revision = new string('b', 64) }), "registry revision changed");
        Check(!original.SameTarget(original with { Local = local with { InstanceId = Guid.NewGuid() } }),
            "local broker instance changed");
        Check(!original.SameTarget(original with { Peer = peer with { InstanceId = Guid.NewGuid() } }),
            "registered peer instance changed");
    }

    private static void Check(bool result, string message)
    {
        if (!result) throw new InvalidOperationException($"Registered key references: {message}");
    }
}
