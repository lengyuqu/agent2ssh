using System.Text.Json;

namespace Agent2SSHNative;

/// <summary>
/// W00 state tests: the three default columns, mode round-trips, independent reset,
/// damaged or read-only storage and size clamping. No window is created.
/// </summary>
internal static class LayoutTests
{
    private static void Check(bool condition, string name)
    {
        if (!condition) throw new InvalidDataException(name);
    }

    private static void Equal<T>(string name, T expected, T actual)
    {
        if (!Equals(expected, actual))
            throw new InvalidDataException($"{name} expected=[{expected}] actual=[{actual}]");
    }

    /// <summary>All seventeen switches have a default for every mode.</summary>
    private static void DefaultMatrix()
    {
        var standard = LayoutModePreferences.Defaults(LayoutMode.Standard);
        var compact = LayoutModePreferences.Defaults(LayoutMode.Compact);
        var focus = LayoutModePreferences.Defaults(LayoutMode.Focus);

        Equal("seventeen switches", 17, LayoutRegionInfo.All.Length);
        foreach (var region in LayoutRegionInfo.All)
        {
            var expectedStandard = region is LayoutRegion.Files or LayoutRegion.Review ? RegionState.Off : RegionState.On;
            var expectedCompact = region is LayoutRegion.Tabs or LayoutRegion.Headers or LayoutRegion.Local or LayoutRegion.Remote
                ? RegionState.Compact
                : RegionState.Off;
            Equal($"standard {region}", expectedStandard, standard[region]);
            Equal($"compact {region}", expectedCompact, compact[region]);
            Equal($"focus {region}", RegionState.Off, focus[region]);

            focus[region] = RegionState.On;
            Check(focus.Shows(region), $"can expand {region}");
            focus[region] = RegionState.Off;
            Check(!focus.Shows(region), $"can collapse {region}");
        }
        Check(WorkspaceLayout.TitleHeight(LayoutMode.Focus) < WorkspaceLayout.TitleHeight(LayoutMode.Compact),
            "focus reclaims title space even with no open session");

        // Sizes follow the Windows table, not the shared one.
        Equal("standard sidebar", 250d, standard.SidebarWidth);
        Equal("compact sidebar", 210d, compact.SidebarWidth);
        Equal("focus sidebar", 250d, focus.SidebarWidth);
        Equal("standard file height", .40d, standard.FileHeight);
        Equal("compact file height", .36d, compact.FileHeight);
        Equal("focus file height", .40d, focus.FileHeight);
        Check(standard.EdgePeek && compact.EdgePeek && focus.EdgePeek, "edge preview defaults on");
    }

    /// <summary>A mode round trip returns to the source mode with its own customisations.</summary>
    private static void ModeRoundTrip()
    {
        var layout = LayoutPreferences.Defaults();
        layout.For(LayoutMode.Standard)[LayoutRegion.Headers] = RegionState.Off;
        layout.For(LayoutMode.Compact)[LayoutRegion.Queue] = RegionState.On;
        layout.For(LayoutMode.Compact).SidebarWidth = 288;

        layout.Switch(LayoutMode.Compact);
        Equal("entered compact", LayoutMode.Compact, layout.LastMode);
        layout.Switch(LayoutMode.Focus);
        Equal("focus source", LayoutMode.Compact, layout.FocusSource);
        // A second visit to focus must not overwrite the remembered source.
        layout.EnterFocus();
        Equal("focus source kept", LayoutMode.Compact, layout.FocusSource);
        Equal("exit focus", LayoutMode.Compact, layout.ExitFocus());
        Equal("exit restores compact", LayoutMode.Compact, layout.LastMode);

        // The three customisations stayed independent.
        Equal("standard headers kept", RegionState.Off, layout.Standard[LayoutRegion.Headers]);
        Equal("compact queue kept", RegionState.On, layout.Compact[LayoutRegion.Queue]);
        Equal("compact width kept", 288d, layout.Compact.SidebarWidth);
        Equal("focus headers untouched", RegionState.Off, layout.Focus[LayoutRegion.Headers]);
        Equal("focus tabs untouched", RegionState.Off, layout.Focus[LayoutRegion.Tabs]);

        // Focus with no recorded source falls back to standard.
        var fresh = LayoutPreferences.Defaults();
        fresh.Switch(LayoutMode.Focus);
        Equal("fresh focus source", LayoutMode.Standard, fresh.FocusSource);
        Equal("fresh exit", LayoutMode.Standard, fresh.ExitFocus());
    }

    /// <summary>Reset touches one mode only.</summary>
    private static void ResetIsScoped()
    {
        var layout = LayoutPreferences.Defaults();
        layout.For(LayoutMode.Standard)[LayoutRegion.Side] = RegionState.Off;
        layout.For(LayoutMode.Standard).SidebarWidth = 310;
        layout.For(LayoutMode.Compact)[LayoutRegion.Queue] = RegionState.On;
        layout.For(LayoutMode.Focus)[LayoutRegion.Files] = RegionState.On;

        layout.ResetMode(LayoutMode.Compact);
        Equal("reset compact queue", RegionState.Off, layout.Compact[LayoutRegion.Queue]);
        Equal("reset compact width", 210d, layout.Compact.SidebarWidth);
        Equal("standard survives", RegionState.Off, layout.Standard[LayoutRegion.Side]);
        Equal("standard width survives", 310d, layout.Standard.SidebarWidth);
        Equal("focus survives", RegionState.On, layout.Focus[LayoutRegion.Files]);
    }

    /// <summary>Parent visibility leaves each child preference intact.</summary>
    private static void ParentChildIndependent()
    {
        var set = LayoutModePreferences.Defaults(LayoutMode.Standard);
        set[LayoutRegion.Files] = RegionState.Off;
        set[LayoutRegion.Local] = RegionState.Off;
        Check(set.Shows(LayoutRegion.Remote), "remote toolbar has its separate choice");
        Check(set.Shows(LayoutRegion.Queue), "workspace transfer queue is independent of panel");
        set[LayoutRegion.Files] = RegionState.On;
        Equal("local toolbar stays off", RegionState.Off, set[LayoutRegion.Local]);
        Equal("local toolbar parent", LayoutRegion.Files, LayoutRegionInfo.Parent(LayoutRegion.Local));
        Equal("hosts parent", LayoutRegion.Side, LayoutRegionInfo.Parent(LayoutRegion.Hosts));
        Equal("gate parent", LayoutRegion.Review, LayoutRegionInfo.Parent(LayoutRegion.Gate));
        Equal("queue root", null, LayoutRegionInfo.Parent(LayoutRegion.Queue));
        Equal("activity root", null, LayoutRegionInfo.Parent(LayoutRegion.Activity));
        Equal("audit root", null, LayoutRegionInfo.Parent(LayoutRegion.Audit));
    }

    /// <summary>Sizes clamp, unknown ids are dropped and missing entries are filled.</summary>
    private static void NormalizeAndClamp()
    {
        var set = LayoutModePreferences.Defaults(LayoutMode.Standard);
        set.SidebarWidth = 5000;
        set.FileHeight = -3;
        set.Clamp(LayoutMode.Standard);
        Equal("sidebar clamped high", LayoutModePreferences.MaximumSidebar, set.SidebarWidth);
        Equal("file height clamped low", LayoutModePreferences.MinimumFileHeight, set.FileHeight);
        set.SidebarWidth = 1;
        set.FileHeight = 9;
        set.Clamp(LayoutMode.Standard);
        Equal("sidebar clamped low", LayoutModePreferences.MinimumSidebar, set.SidebarWidth);
        Equal("file height clamped high", LayoutModePreferences.MaximumFileHeight, set.FileHeight);

        var layout = LayoutPreferences.Defaults();
        layout.Standard.Regions.Clear();
        layout.Normalize();
        Equal("missing nav filled", RegionState.On, layout.Standard[LayoutRegion.Nav]);
        Equal("seventeen entries", 17, layout.Standard.Regions.Count);
    }

    /// <summary>A damaged file falls back to standard; a good file round-trips through disk.</summary>
    private static void Storage(string root)
    {
        string dir = Path.Combine(root, "layout-" + Guid.NewGuid().ToString("N"));
        var store = new LayoutStore(dir);

        // Nothing stored yet reads as the defaults.
        var first = store.Load();
        Equal("empty load mode", LayoutMode.Standard, first.LastMode);

        var layout = LayoutPreferences.Defaults();
        layout.Switch(LayoutMode.Compact);
        layout.Compact[LayoutRegion.Queue] = RegionState.On;
        layout.Compact.SidebarWidth = 236;
        layout.Compact.FileHeight = .52;
        layout.Compact.CollapsedGroups["g1"] = true;
        Check(store.Save(layout), "save succeeds");

        var reloaded = store.Load();
        Equal("reload mode", LayoutMode.Compact, reloaded.LastMode);
        Equal("reload queue", RegionState.On, reloaded.Compact[LayoutRegion.Queue]);
        Equal("reload width", 236d, reloaded.Compact.SidebarWidth);
        Equal("reload height", .52d, reloaded.Compact.FileHeight);
        Check(reloaded.Compact.CollapsedGroups.TryGetValue("g1", out var folded) && folded, "group folding kept");

        // A damaged file returns to standard with a notice instead of throwing.
        File.WriteAllText(store.Path, "{ not json");
        var damaged = store.Load();
        Equal("damaged mode", LayoutMode.Standard, damaged.LastMode);
        Check(damaged.Recovered && damaged.Notice != null, "damaged notice");

        // A file from a newer version is not guessed at.
        File.WriteAllText(store.Path, "{\"Version\": 99, \"LastMode\": \"Focus\"}");
        var newer = store.Load();
        Equal("newer mode", LayoutMode.Standard, newer.LastMode);
        Check(newer.Recovered, "newer recovered");

        // Missing fields are filled from the Windows matrix rather than left unset.
        File.WriteAllText(store.Path, "{\"Version\": 1, \"LastMode\": \"Compact\"}");
        var sparse = store.Load();
        Equal("sparse mode", LayoutMode.Compact, sparse.LastMode);
        Equal("sparse entries", 17, sparse.Compact.Regions.Count);
        Equal("sparse width default", 210d, sparse.Compact.SidebarWidth);

        // Old explicit choices survive, while entries missing from a partial mode use its own matrix.
        File.WriteAllText(store.Path, """
            {
              "Version": 1, "LastMode": "Focus", "FocusSource": "Compact",
              "Standard": { "SidebarWidth": 900, "FileHeight": 0.01,
                "Regions": { "Tabs": "Off", "Tools": "Off", "Nav": "Off", "Queue": "On", "999": 1 } },
              "Compact": { "Regions": { "Foot": "On", "Tabs": "Off", "Side": 99 } },
              "Focus": { "Regions": { "Review": "On", "Tools": "Off" } }
            }
            """);
        var legacy = store.Load();
        Equal("clamped width", 320d, legacy.Standard.SidebarWidth);
        Equal("clamped height", .26d, legacy.Standard.FileHeight);
        Equal("legacy tabs preserved", RegionState.Off, legacy.Standard[LayoutRegion.Tabs]);
        Equal("legacy tools preserved", RegionState.Off, legacy.Standard[LayoutRegion.Tools]);
        Equal("legacy nav preserved", RegionState.Off, legacy.Standard[LayoutRegion.Nav]);
        Equal("legacy queue preserved", RegionState.On, legacy.Standard[LayoutRegion.Queue]);
        Equal("unknown region removed", 17, legacy.Standard.Regions.Count);
        Equal("partial mode width", 210d, legacy.Compact.SidebarWidth);
        Equal("partial mode height", .36d, legacy.Compact.FileHeight);
        Equal("missing compact headers", RegionState.Compact, legacy.Compact[LayoutRegion.Headers]);
        Equal("invalid compact side replaced from matrix", RegionState.Off, legacy.Compact[LayoutRegion.Side]);
        Equal("missing focus nav", RegionState.Off, legacy.Focus[LayoutRegion.Nav]);
        Equal("legacy focus review preserved", RegionState.On, legacy.Focus[LayoutRegion.Review]);
        Equal("legacy focus tools preserved", RegionState.Off, legacy.Focus[LayoutRegion.Tools]);
        Check(store.Save(legacy), "legacy choices save");
        var upgraded = store.Load();
        Equal("legacy tabs stay off on next start", RegionState.Off, upgraded.Standard[LayoutRegion.Tabs]);
        Equal("legacy focus returns to compact", LayoutMode.Compact, upgraded.ExitFocus());
        Equal("legacy compact foot restored after exit", RegionState.On, upgraded.Compact[LayoutRegion.Foot]);

        // An unwritable location keeps the in-memory layout and reports it.
        string blocked = Path.Combine(root, "blocked-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(blocked);
        var file = Path.Combine(blocked, "layout.json");
        Directory.CreateDirectory(file); // a directory where the file should be
        var unwritable = new LayoutStore(blocked);
        var memory = LayoutPreferences.Defaults();
        memory.Switch(LayoutMode.Focus);
        Check(!unwritable.Save(memory), "save fails on unwritable path");
        Equal("focus kept in memory", LayoutMode.Focus, memory.LastMode);
        Check(memory.Notice != null && memory.Notice.Contains("仅本次有效"), "unwritable notice");
    }

    /// <summary>The stored document holds layout only, never hosts, paths or credentials.</summary>
    private static void StoresLayoutOnly(string root)
    {
        string dir = Path.Combine(root, "layout-" + Guid.NewGuid().ToString("N"));
        var store = new LayoutStore(dir);
        var layout = LayoutPreferences.Defaults();
        Check(store.Save(layout), "save");
        string text = File.ReadAllText(store.Path);
        using var document = JsonDocument.Parse(text);
        var keys = document.RootElement.EnumerateObject().Select(property => property.Name).ToArray();
        foreach (var forbidden in new[] { "Host", "Address", "Path", "Command", "Password", "Approval", "Transfer", "Session" })
            Check(!keys.Contains(forbidden), $"stored layout must not contain {forbidden}");
        Check(keys.Contains("Standard") && keys.Contains("Compact") && keys.Contains("Focus"), "three mode sets stored");
    }

    internal static void Verify()
    {
        DefaultMatrix();
        ModeRoundTrip();
        ResetIsScoped();
        ParentChildIndependent();
        NormalizeAndClamp();
        string root = Path.Combine(Path.GetTempPath(), "Agent2SSH-Layout-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            Storage(root);
            StoresLayoutOnly(root);
        }
        finally
        {
            try { Directory.Delete(root, recursive: true); } catch (IOException) { }
        }
        Console.WriteLine("PASS WUX-16 all seventeen layout regions, mode memory, scoped reset and legacy storage");
    }
}
