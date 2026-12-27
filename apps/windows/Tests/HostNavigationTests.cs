using Agent2SSHNative;

internal static class HostNavigationTests
{
    internal static void Verify()
    {
        var original = new HostEntry("alpha:node-2", "127.0.0.1", Port: 2201);
        var other = new HostEntry("alpha:node-10", "127.0.0.1", Port: 2202);
        var rows = new[] { original, other }.SelectMany(CommandPaletteModel.HostEntries).ToArray();
        Check(rows.Length == 10 && rows.Select(row => row.Id).Distinct().Count() == 10, "distinct navigation actions");
        foreach (var (query, action) in new[] { ("查看文件", "host-files"), ("查看隧道", "host-tunnels"),
            ("检查连通性", "host-ping"), ("定位主机", "host"), ("打开 SSH 终端", "connect") })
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
        foreach (var (query, id) in new[] { ("密钥引用主机", "nav-key-references"),
            ("代理引用主机", "nav-proxy-references"), ("连通性检测", "open-execution-ping") })
        {
            var match = CommandPaletteModel.Filter(CommandPaletteModel.BuiltIn.Concat(rows), query).First();
            Check(match.Id == id && CommandPaletteModel.NavigableIds.Contains(match.Id), $"catalog route {query}");
        }
        Console.WriteLine("PASS B12 host palette routing and exact aliases");
        Console.WriteLine("PASS B13 host ping and reference navigation routes");
    }

    private static void Check(bool valid, string label)
    {
        if (!valid) throw new InvalidOperationException(label);
    }
}
