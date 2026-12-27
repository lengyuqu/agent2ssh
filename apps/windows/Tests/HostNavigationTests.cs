using Agent2SSHNative;

internal static class HostNavigationTests
{
    internal static void Verify()
    {
        var original = new HostEntry("alpha:node-2", "127.0.0.1", Port: 2201);
        var other = new HostEntry("alpha:node-10", "127.0.0.1", Port: 2202);
        var rows = new[] { original, other }.SelectMany(CommandPaletteModel.HostEntries).ToArray();
        Check(rows.Length == 8 && rows.Select(row => row.Id).Distinct().Count() == 8, "distinct navigation actions");
        foreach (var (query, action) in new[] { ("查看文件", "host-files"), ("查看隧道", "host-tunnels"),
            ("定位主机", "host"), ("打开 SSH 终端", "connect") })
        {
            var row = CommandPaletteModel.Filter(rows, query + " " + original.Name).Single();
            Check(CommandPaletteModel.HostTarget(row.Id) == (action, original.Name), $"exact target for {query}");
            Check(row.Detail.Contains("2201") && !row.Detail.Contains("2202"), "wrong host address");
        }
        Check(CommandPaletteModel.Filter(rows, "> files").Count == 0, "host action in MCP-only mode");
        Check(CommandPaletteModel.HostTarget("host-files:") == null &&
              CommandPaletteModel.HostTarget("snippet:host-files:alpha") == null, "wrong route prefix");
        Check(original.ChangesConnection(original with { Port = 2202 }) &&
              original.ChangesConnection(original with { Name = "ALPHA:node-2" }), "changed target");
        Console.WriteLine("PASS B12 host palette routing and exact aliases");
    }

    private static void Check(bool valid, string label)
    {
        if (!valid) throw new InvalidOperationException(label);
    }
}
