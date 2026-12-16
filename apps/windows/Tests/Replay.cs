using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Agent2SSHNative;

internal static class Replay
{
    private sealed record Paint(int X, int Y, VtStyle Style);
    private sealed record Fixture(string Name, ushort Cols, string Input, string[][] Rows, int X, int Y,
        int History = 0, bool PendingWrap = false, bool Visible = true, bool Alternate = false,
        string Title = "", string Reply = "", int[]? Wrap = null, Paint[]? Styles = null)
    {
        internal VtScreen Expected()
        {
            var rows = new VtRow[Rows.Length];
            for (int y = 0; y < Rows.Length; y++)
            {
                var cells = Enumerable.Repeat(new VtCell(""), Cols).ToArray();
                for (int x = 0; x < Rows[y].Length; x++)
                {
                    if (Rows[y][x] == "~")
                    {
                        cells[x - 1] = cells[x - 1] with { Width = CellWidth.Wide };
                        cells[x] = new("", CellWidth.Tail);
                    }
                    else cells[x] = new(Rows[y][x]);
                }
                rows[y] = new(cells, Wrap?.Contains(y) == true, Wrap?.Contains(y - 1) == true);
            }
            foreach (var paint in Styles ?? [])
            {
                ref var cell = ref rows[paint.Y].Cells[paint.X];
                cell = cell with { Style = paint.Style };
            }
            return new(X, Y, PendingWrap, Visible, Alternate, Title, History, rows);
        }
    }

    private sealed record Result(VtScreen Screen, byte[] Reply);

    private static Result Run(Fixture f, byte[] data, int[] ends, int length)
    {
        using var vt = new VtSession(f.Cols, checked((ushort)(f.Rows.Length - f.History)));
        var reply = new List<byte>();
        int start = 0;
        foreach (int end in ends)
        {
            int stop = Math.Min(end, length);
            reply.AddRange(vt.Feed(data.AsSpan(start, stop - start)));
            start = stop;
            if (stop == length) break;
        }
        return new(vt.Snapshot(), reply.ToArray());
    }

    private static IEnumerable<(string Name, int[] Ends)> Chunks(int length)
    {
        yield return ("whole", [length]);
        yield return ("bytewise", Enumerable.Range(1, length).ToArray());
        for (int split = 1; split < length; split++)
            yield return ($"split={split}", [split, length]);
        foreach (int seed in new[] { 17, 1049, 20261217 })
        {
            var random = new Random(seed);
            List<int> ends = [];
            for (int i = 0; i < length;)
                ends.Add(i = Math.Min(length, i + random.Next(1, 8)));
            yield return ($"seed={seed}", ends.ToArray());
        }
    }

    internal static string? ByteDiff(byte[] expected, byte[] actual)
    {
        int i = expected.AsSpan().CommonPrefixLength(actual);
        if (i == expected.Length && i == actual.Length) return null;
        return $"byte offset={i} expected={Convert.ToHexString(expected)} actual={Convert.ToHexString(actual)}";
    }

    private static string? Diff(Result expected, Result actual)
    {
        var a = expected.Screen;
        var b = actual.Screen;
        if (a.Rows.Length != b.Rows.Length)
            return $"rows expected={a.Rows.Length} actual={b.Rows.Length}";
        for (int y = 0; y < a.Rows.Length; y++)
        {
            var left = a.Rows[y];
            var right = b.Rows[y];
            if (left.Cells.Length != right.Cells.Length)
                return $"columns expected={left.Cells.Length} actual={right.Cells.Length}";
            for (int x = 0; x < left.Cells.Length; x++)
            {
                VtCell e = left.Cells[x], v = right.Cells[x];
                if (e != v)
                {
                    var bytes = ByteDiff(Encoding.UTF8.GetBytes(e.Text), Encoding.UTF8.GetBytes(v.Text));
                    return $"cell ({x},{y}) expected={e} actual={v} {bytes}";
                }
            }
            if (left.Wrap != right.Wrap || left.Continuation != right.Continuation)
                return $"row {y} expected={left} actual={right}";
        }
        if (a with { Rows = b.Rows } != b) return $"state expected={a} actual={b}";
        return ByteDiff(expected.Reply, actual.Reply) is string diff ? $"WRITE_PTY {diff}" : null;
    }

    internal static void Verify()
    {
        string path = Path.Combine(AppContext.BaseDirectory, "Fixtures", "vt.json");
        var options = new JsonSerializerOptions
        {
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
            UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
            RespectRequiredConstructorParameters = true
        };
        var fixtures = JsonSerializer.Deserialize<Fixture[]>(File.ReadAllBytes(path), options);
        if (fixtures is not { Length: > 0 }) throw new InvalidDataException(path);
        int count = 0;
        foreach (var f in fixtures)
        {
            byte[] data = Encoding.UTF8.GetBytes(f.Input);
            var expected = new Result(f.Expected(), Encoding.UTF8.GetBytes(f.Reply));
            foreach (var (name, ends) in Chunks(data.Length))
            {
                var actual = Run(f, data, ends, data.Length);
                if (Diff(expected, actual) is string diff)
                {
                    // Only a fragmentation failure has a known-good reference
                    // at every input prefix. Do not guess one for a bad fixture.
                    if (name != "whole")
                        for (int n = 1; n <= data.Length; n++)
                            if (Diff(Run(f, data, [n], n), Run(f, data, ends, n)) is string first)
                                throw new InvalidDataException($"{f.Name} {name} input offset={n - 1}: {first}");
                    throw new InvalidDataException($"{f.Name} {name} length={data.Length}: {diff}");
                }
                count++;
            }
        }
        Console.WriteLine($"PASS {fixtures.Length} fixtures, {count} replays");
    }
}
