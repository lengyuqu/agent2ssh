using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Agent2SSHNative;

/// <summary>Three density modes. The numeric values are persisted.</summary>
internal enum LayoutMode { Standard = 0, Compact = 1, Focus = 2 }

/// <summary>Off hides the region, On shows it at full density, Compact shows it condensed.</summary>
internal enum RegionState { Off = 0, On = 1, Compact = 2 }

/// <summary>
/// The seventeen independently collapsible regions of the WinUI shell. Order and names
/// follow 01 section 3.1 and the Windows matrix in 04 (W00).
/// </summary>
internal enum LayoutRegion
{
    Nav, Foot, Side, Hosts, Tabs, Tools, Headers, Files, FileBar, Local, Remote, Queue,
    Review, Gate, Activity, Audit, Creds
}

internal static class LayoutRegionInfo
{
    internal static readonly LayoutRegion[] All = Enum.GetValues<LayoutRegion>();

    /// <summary>Only large panels/bars stay collapsible; toolbars, navigation, tabs and status stay visible.</summary>
    internal static bool IsCollapsible(LayoutRegion region) => region is
        LayoutRegion.Side or LayoutRegion.Headers or LayoutRegion.Files or LayoutRegion.Queue or LayoutRegion.Review;

    internal static readonly LayoutRegion[] Collapsible = All.Where(IsCollapsible).ToArray();

    internal static string Title(LayoutRegion region) => region switch
    {
        LayoutRegion.Nav => "功能导航",
        LayoutRegion.Foot => "状态栏",
        LayoutRegion.Side => "主机面板",
        LayoutRegion.Hosts => "主机工具栏",
        LayoutRegion.Tabs => "会话标签",
        LayoutRegion.Tools => "终端工具栏",
        LayoutRegion.Headers => "分屏标题栏",
        LayoutRegion.Files => "文件面板",
        LayoutRegion.FileBar => "文件总工具栏",
        LayoutRegion.Local => "本机工具栏",
        LayoutRegion.Remote => "远端工具栏",
        LayoutRegion.Queue => "传输进度条",
        LayoutRegion.Review => "审批侧栏",
        LayoutRegion.Gate => "审批工具栏",
        LayoutRegion.Activity => "活动工具栏",
        LayoutRegion.Audit => "审计筛选栏",
        LayoutRegion.Creds => "凭据工具栏",
        _ => region.ToString()
    };

    /// <summary>The parent region a child depends on for a place to appear. Root regions return null.</summary>
    internal static LayoutRegion? Parent(LayoutRegion region) => region switch
    {
        LayoutRegion.Hosts => LayoutRegion.Side,
        LayoutRegion.FileBar or LayoutRegion.Local or LayoutRegion.Remote or LayoutRegion.Queue => LayoutRegion.Files,
        LayoutRegion.Gate => LayoutRegion.Review,
        LayoutRegion.Activity or LayoutRegion.Audit => LayoutRegion.Review,
        _ => null
    };
}

/// <summary>Persisted layout for one mode: seventeen switches, panel sizes, group folding and peek.</summary>
internal sealed class LayoutModePreferences
{
    internal const double MinimumSidebar = 200;
    internal const double MaximumSidebar = 320;
    internal const double MinimumFileHeight = .26;
    internal const double MaximumFileHeight = .60;

    // System.Text.Json serializes public members only; these types stay internal to the app.
    public Dictionary<LayoutRegion, RegionState> Regions { get; set; } = new();
    public double SidebarWidth { get; set; }
    public double FileHeight { get; set; }
    public bool EdgePeek { get; set; } = true;
    public Dictionary<string, bool> CollapsedGroups { get; set; } = new(StringComparer.Ordinal);

    internal RegionState this[LayoutRegion region]
    {
        get => Regions.TryGetValue(region, out var state)
            ? (!LayoutRegionInfo.IsCollapsible(region) && state == RegionState.Off ? RegionState.On : state)
            : (LayoutRegionInfo.IsCollapsible(region) ? RegionState.Off : RegionState.On);
        set => Regions[region] = !LayoutRegionInfo.IsCollapsible(region) && value == RegionState.Off
            ? RegionState.On
            : value;
    }

    internal bool Shows(LayoutRegion region) =>
        !LayoutRegionInfo.IsCollapsible(region) || this[region] != RegionState.Off;
    internal bool Condensed(LayoutRegion region) => this[region] == RegionState.Compact;

    internal static LayoutModePreferences Defaults(LayoutMode mode)
    {
        var set = new LayoutModePreferences
        {
            SidebarWidth = mode == LayoutMode.Compact ? 210 : 250,
            FileHeight = mode == LayoutMode.Compact ? .36 : .40
        };
        foreach (var region in LayoutRegionInfo.All) set[region] = Default(mode, region);
        return set;
    }

    /// <summary>
    /// Toolbars, navigation, tabs and status stay visible in every mode; only the five large
    /// panels/bars (Side, Headers, Files, Queue, Review) collapse.
    /// "简" is <see cref="RegionState.Compact"/>.
    /// </summary>
    internal static RegionState Default(LayoutMode mode, LayoutRegion region)
    {
        if (!LayoutRegionInfo.IsCollapsible(region))
        {
            if (mode == LayoutMode.Compact && region is LayoutRegion.Tabs or LayoutRegion.Local or LayoutRegion.Remote)
                return RegionState.Compact;
            return RegionState.On;
        }
        if (mode == LayoutMode.Focus) return RegionState.Off;
        if (mode == LayoutMode.Compact)
        {
            return region == LayoutRegion.Headers ? RegionState.Compact : RegionState.Off;
        }
        return region is LayoutRegion.Files or LayoutRegion.Review ? RegionState.Off : RegionState.On;
    }

    internal void Clamp()
    {
        SidebarWidth = double.IsFinite(SidebarWidth) ? Math.Clamp(SidebarWidth, MinimumSidebar, MaximumSidebar) : 250;
        FileHeight = double.IsFinite(FileHeight) ? Math.Clamp(FileHeight, MinimumFileHeight, MaximumFileHeight) : .40;
        CollapsedGroups ??= new(StringComparer.Ordinal);
        foreach (var key in CollapsedGroups.Keys.ToArray())
            if (string.IsNullOrWhiteSpace(key)) CollapsedGroups.Remove(key);
        Regions ??= new();
        foreach (var region in LayoutRegionInfo.All)
            if (!Regions.ContainsKey(region)) Regions[region] = Default(LayoutMode.Standard, region);
        foreach (var region in Regions.Keys.ToArray())
            if (!Enum.IsDefined(region)) Regions.Remove(region);
        foreach (var region in Regions.Keys.ToArray())
        {
            if (!Enum.IsDefined(Regions[region]))
                Regions[region] = LayoutRegionInfo.IsCollapsible(region) ? RegionState.Off : RegionState.On;
            else if (!LayoutRegionInfo.IsCollapsible(region) && Regions[region] == RegionState.Off)
                Regions[region] = RegionState.On;
        }
    }
}

/// <summary>
/// Per-user layout memory: last mode, the mode focus returns to, and one preference set per mode.
/// Contains layout only — never hosts, paths, credentials, sessions, approvals or transfers.
/// </summary>
internal sealed class LayoutPreferences
{
    internal const int CurrentVersion = 1;

    public int Version { get; set; } = CurrentVersion;
    public LayoutMode LastMode { get; set; } = LayoutMode.Standard;
    public LayoutMode FocusSource { get; set; } = LayoutMode.Standard;
    public LayoutModePreferences Standard { get; set; } = LayoutModePreferences.Defaults(LayoutMode.Standard);
    public LayoutModePreferences Compact { get; set; } = LayoutModePreferences.Defaults(LayoutMode.Compact);
    public LayoutModePreferences Focus { get; set; } = LayoutModePreferences.Defaults(LayoutMode.Focus);

    public HashSet<HostAttribute> HostDisplayFields { get; set; } = new();

    [JsonConverter(typeof(HostSortOrderConverter))]
    public HostSortOrder HostSidebarSortOrder { get; set; }

    [JsonIgnore] internal bool Recovered { get; set; }
    [JsonIgnore] internal string? Notice { get; set; }

    internal LayoutModePreferences For(LayoutMode mode) => mode switch
    {
        LayoutMode.Compact => Compact,
        LayoutMode.Focus => Focus,
        _ => Standard
    };

    internal static LayoutPreferences Defaults() => new();

    /// <summary>Restores one mode's switches, sizes, folding and peek. Other modes are untouched.</summary>
    internal void ResetMode(LayoutMode mode)
    {
        switch (mode)
        {
            case LayoutMode.Compact: Compact = LayoutModePreferences.Defaults(mode); break;
            case LayoutMode.Focus: Focus = LayoutModePreferences.Defaults(mode); break;
            default: Standard = LayoutModePreferences.Defaults(mode); break;
        }
    }

    /// <summary>Records the mode the user is leaving focus for; focus never becomes its own source.</summary>
    internal void EnterFocus()
    {
        if (LastMode != LayoutMode.Focus) FocusSource = LastMode;
        LastMode = LayoutMode.Focus;
    }

    internal LayoutMode ExitFocus()
    {
        LastMode = FocusSource is LayoutMode.Focus ? LayoutMode.Standard : FocusSource;
        return LastMode;
    }

    internal void Switch(LayoutMode mode)
    {
        if (mode == LayoutMode.Focus) EnterFocus();
        else
        {
            LastMode = mode;
            FocusSource = mode;
        }
    }

    internal void Normalize()
    {
        if (!Enum.IsDefined(LastMode)) LastMode = LayoutMode.Standard;
        if (FocusSource is not (LayoutMode.Standard or LayoutMode.Compact)) FocusSource = LayoutMode.Standard;
        if (LastMode == LayoutMode.Focus && FocusSource == LayoutMode.Focus) FocusSource = LayoutMode.Standard;
        Standard ??= LayoutModePreferences.Defaults(LayoutMode.Standard);
        Compact ??= LayoutModePreferences.Defaults(LayoutMode.Compact);
        Focus ??= LayoutModePreferences.Defaults(LayoutMode.Focus);
        HostDisplayFields ??= new();
        HostDisplayFields.RemoveWhere(field => !Enum.IsDefined(field));
        Standard.Clamp();
        Compact.Clamp();
        Focus.Clamp();
    }
}

internal sealed class HostSortOrderConverter : JsonConverter<HostSortOrder>
{
    public override HostSortOrder Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.String && reader.GetString() is { } name &&
            Enum.TryParse<HostSortOrder>(name, out var order) && Enum.IsDefined(order) && name == order.ToString())
            return order;
        reader.Skip();
        return HostSortOrder.Default;
    }

    public override void Write(Utf8JsonWriter writer, HostSortOrder value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value.ToString());
}

/// <summary>
/// Reads and writes the layout file. The app is unpackaged, so this uses a per-user file under
/// LocalAppData. A damaged file falls back to the standard mode; an unwritable location keeps the
/// in-memory layout and reports that it only applies to this session.
/// </summary>
internal sealed class LayoutStore
{
    private static readonly JsonSerializerOptions Options = new()
    {
        WriteIndented = true,
        Converters = { new JsonStringEnumConverter() }
    };

    internal LayoutStore(string? directory = null)
    {
        Directory = directory
            ?? Environment.GetEnvironmentVariable("AGENT2SSH_LAYOUT_DIR")
            ?? System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Agent2SSH");
        Path = System.IO.Path.Combine(Directory, "layout.json");
    }

    internal string Directory { get; }
    internal string Path { get; }

    internal LayoutPreferences Load()
    {
        LayoutPreferences preferences;
        try
        {
            if (!File.Exists(Path)) return LayoutPreferences.Defaults();
            string text = File.ReadAllText(Path);
            if (string.IsNullOrWhiteSpace(text)) throw new JsonException("empty layout file");
            preferences = JsonSerializer.Deserialize<LayoutPreferences>(text, Options)
                ?? throw new JsonException("null layout file");
        }
        catch (Exception)
        {
            // A damaged or unreadable file returns to standard and says so; it never blocks startup.
            preferences = LayoutPreferences.Defaults();
            preferences.Recovered = true;
            preferences.Notice = "布局文件不可读，已回到标准布局";
            return preferences;
        }

        if (preferences.Version > LayoutPreferences.CurrentVersion)
        {
            var recovered = LayoutPreferences.Defaults();
            recovered.Recovered = true;
            recovered.Notice = "布局文件来自更新的版本，已回到标准布局";
            return recovered;
        }
        // Version 0 had no stored layout; every missing switch is filled from the Windows matrix.
        preferences.Normalize();
        return preferences;
    }

    /// <summary>Writes through a sibling temporary file so an interrupted write leaves the previous copy.</summary>
    internal bool Save(LayoutPreferences preferences)
    {
        try
        {
            preferences.Normalize();
            System.IO.Directory.CreateDirectory(Directory);
            string temporary = Path + ".tmp";
            File.WriteAllText(temporary, JsonSerializer.Serialize(preferences, Options));
            File.Move(temporary, Path, overwrite: true);
            preferences.Notice = null;
            return true;
        }
        catch (Exception)
        {
            preferences.Notice = "仅本次有效：布局未能写入磁盘";
            return false;
        }
    }
}