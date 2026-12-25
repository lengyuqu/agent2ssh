using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using YamlDotNet.Core;
using YamlDotNet.Core.Events;
using YamlDotNet.RepresentationModel;

namespace Agent2SSHNative;

/// <summary>Lossless JSON-tree conversion. YAML features without a JSON equivalent are refused.</summary>
internal static class PlaybookYaml
{
    internal static string Render(JsonNode document) => document.ToJsonString(new JsonSerializerOptions { WriteIndented = true });

    internal static JsonObject Parse(string text)
    {
        try
        {
            // Inspect tokens before composing: aliases can otherwise be expanded invisibly.
            var parser = new Parser(new StringReader(text));
            while (parser.MoveNext())
            {
                if (parser.Current is AnchorAlias alias)
                    throw new InvalidOperationException($"第 {alias.Start.Line} 行第 {alias.Start.Column} 列：不支持 YAML 别名。");
                if (parser.Current is NodeEvent node && !node.Anchor.IsEmpty)
                    throw new InvalidOperationException($"第 {node.Start.Line} 行第 {node.Start.Column} 列：不支持 YAML 锚点。");
                if (parser.Current is NodeEvent tagged && !tagged.Tag.IsEmpty)
                    throw new InvalidOperationException($"第 {tagged.Start.Line} 行第 {tagged.Start.Column} 列：不支持显式 YAML 标签。");
            }
            var stream = new YamlStream();
            stream.Load(new StringReader(text));
            if (stream.Documents.Count != 1) throw new InvalidOperationException("必须包含且仅包含一个 YAML 文档。");
            return ConvertNode(stream.Documents[0].RootNode) as JsonObject
                ?? throw new InvalidOperationException("顶层必须是映射。");
        }
        catch (YamlException error)
        {
            throw new InvalidOperationException($"YAML 第 {error.Start.Line} 行第 {error.Start.Column} 列：{error.Message}", error);
        }
    }

    private static JsonNode? ConvertNode(YamlNode node)
    {
        if (node is YamlMappingNode mapping)
        {
            var result = new JsonObject();
            var keys = new HashSet<string>(StringComparer.Ordinal);
            foreach (var pair in mapping.Children)
            {
                if (pair.Key is not YamlScalarNode key || key.Value == null ||
                    ConvertNode(pair.Key) is not JsonValue keyNode || keyNode.GetValueKind() != JsonValueKind.String)
                    throw new InvalidOperationException($"第 {pair.Key.Start.Line} 行：映射键必须是字符串。");
                if (key.Style == ScalarStyle.Plain && key.Value == "<<")
                    throw new InvalidOperationException($"第 {key.Start.Line} 行：不支持 YAML 合并键，请先展开。");
                if (!keys.Add(key.Value)) throw new InvalidOperationException($"第 {key.Start.Line} 行：重复键 {key.Value}。");
                result.Add(key.Value, ConvertNode(pair.Value));
            }
            return result;
        }
        if (node is YamlSequenceNode sequence)
        {
            var result = new JsonArray();
            foreach (var item in sequence.Children) result.Add(ConvertNode(item));
            return result;
        }
        if (node is not YamlScalarNode scalar) throw new InvalidOperationException("不支持该 YAML 结构。");
        string value = scalar.Value ?? "";
        if (scalar.Style != ScalarStyle.Plain) return JsonValue.Create(value);
        if (value is "" or "~" or "null" or "Null" or "NULL") return null;
        if (bool.TryParse(value, out var boolean)) return JsonValue.Create(boolean);
        if (Regex.IsMatch(value, @"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"))
        {
            try { return JsonNode.Parse(value); }
            catch (JsonException) { throw new InvalidOperationException($"第 {scalar.Start.Line} 行：数字无法表示。"); }
        }
        if (Regex.IsMatch(value, @"^(?:[-+]?\d|[-+]?\.(?:inf|nan)$|yes$|no$|on$|off$)", RegexOptions.IgnoreCase))
            throw new InvalidOperationException($"第 {scalar.Start.Line} 行：有歧义的标量请加引号：{value}");
        return JsonValue.Create(value);
    }
}
