using System;
using System.Linq;
using System.Reflection;
using System.Text.Json;

namespace Agent2SSHNative;

internal static class HostFilesTests
{
    internal static void Verify()
    {
        static void Check(bool condition, string detail)
        {
            if (!condition) throw new InvalidOperationException($"Host files: {detail}");
        }

        using var source = FixtureClient(3121);
        using var other = FixtureClient(3122);
        var target = new HostEntry("prod", "127.0.0.1", "fixture", 2221, JumpHost: "jump");
        var jump = new HostEntry("jump", "127.0.0.1", "fixture", 2222, ProxyId: "proxy");
        var peer = new HostEntry("Prod", "127.0.0.1", "fixture", 2223);
        var proxy = new HostProxy("proxy", "Fixture proxy", "socks5", "127.0.0.1", 8080, null);
        HostEntry[] presented = [target, jump, peer];
        var intent = IndependentFileHostTarget.Capture(source, presented, target)!;
        var metadata = target with { Tags = ["changed tag"] };
        var resolved = intent.Resolve(source, [metadata, jump, peer], [metadata, jump, peer], [proxy]);
        Check(resolved != null && resolved.Profiles.SequenceEqual([metadata, jump]) && resolved.Proxies.Single() == proxy,
            "the frozen alias and its entire routed chain must survive harmless metadata changes");
        Check(IndependentFileHostTarget.Capture(source, presented, target with { }) == null,
            "a row left from another snapshot cannot start a request on the current instance");
        Check(IndependentFileHostTarget.Capture(source, [target, target], target) == null,
            "an ambiguous exact alias cannot start a request");
        Check(intent.Resolve(other, presented, presented, [proxy]) == null &&
            intent.Resolve(null, presented, presented, [proxy]) == null,
            "a delayed response from a superseded daemon instance cannot be used");
        Check(intent.Resolve(source, null, presented, [proxy]) == null &&
            intent.Resolve(source, [jump, peer], presented, [proxy]) == null &&
            intent.Resolve(source, presented, [jump, peer], [proxy]) == null,
            "unknown and deleted rows cannot be replaced by a stale or case-variant host");
        Check(intent.Resolve(source, [target with { Port = 3333 }, jump], presented, [proxy]) == null &&
            intent.Resolve(source, presented, [target with { Port = 3333 }, jump], [proxy]) == null &&
            intent.Resolve(source, presented, [target, jump with { User = "other" }], [proxy]) == null,
            "an inventory change from either snapshot or a changed hop must block navigation");
        Check(intent.Resolve(source, presented, [target, jump, jump], [proxy]) == null &&
            intent.Resolve(source, presented, presented, [proxy, proxy]) == null &&
            intent.Resolve(source, presented, presented, []) == null,
            "missing or ambiguous hops and proxies must fail closed");

        var routes = IndependentFileHostTarget.Routes(presented, [proxy]);
        var jumpRoute = routes.Single(route => route.Host == jump);
        var peerRoute = routes.Single(route => route.Host == peer);
        Check(!IndependentFileHostTarget.SameRoute(jumpRoute, resolved!) &&
            !IndependentFileHostTarget.SameRoute(peerRoute, resolved!),
            "a jump or same-spelled case variant cannot receive focus in place of its target");
        Check(!IndependentFileHostTarget.SameRoute(resolved!,
                IndependentFileHostTarget.Routes(presented, [proxy with { Port = 8081 }])
                    .Single(route => route.Host == target)),
            "the same alias with a changed proxy is a different endpoint");

        var saved = new IndependentEditorExitState(false, false, false, "/tmp/same.txt");
        static string? Issue(IndependentEditorExitState? editor = null, bool editorBusy = false, bool transfer = false,
            bool mutationUnknown = false, bool operation = false) =>
            IndependentFileHostTarget.RedirectIssue(editor, editorBusy, transfer, mutationUnknown, operation);
        Check(Issue(saved) == null && Issue() == null, "a settled pane must be replaceable");
        Check(Issue(saved with { Dirty = true })?.Contains("草稿") == true &&
            Issue(saved with { Writing = true })?.Contains("正在保存") == true &&
            Issue(saved with { Unknown = true })?.Contains("结果待确认") == true &&
            Issue(mutationUnknown: true)?.Contains("结果待确认") == true &&
            Issue(transfer: true)?.Contains("传输确认") == true &&
            Issue(editorBusy: true)?.Contains("文件操作") == true &&
            Issue(operation: true)?.Contains("文件操作") == true,
            "a dangerous redirect must name the unsettled editor, transfer or mutation state");
    }

    private static DaemonClient FixtureClient(int pid)
    {
        var endpoint = new Uri("http://127.0.0.1:2220");
        var status = JsonSerializer.SerializeToElement(new { record = new { pid }, config_dir = @"C:\isolated-fixture" });
        return (DaemonClient)Activator.CreateInstance(typeof(DaemonClient), BindingFlags.Instance | BindingFlags.NonPublic,
            binder: null, args: [endpoint, status, "0.6.0"], culture: null)!;
    }
}
