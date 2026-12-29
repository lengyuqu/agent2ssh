using System;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Automation;

namespace Agent2SSHNative;

public sealed partial class PlaybooksWindow
{
    private async void EditAdvanced(object sender, RoutedEventArgs e)
    {
        if (busy) return;
        if (yamlMode && HasUnappliedYaml)
        { SetResult("请先应用 YAML，再编辑高级步骤。"); return; }
        JsonObject definition;
        try { definition = CurrentDefinition(); }
        catch (Exception error) { SetResult($"无法编辑高级步骤 · {error.Message}"); return; }
        JsonArray steps;
        try
        {
            steps = definition["advanced_steps"] == null ? new JsonArray() : definition["advanced_steps"]!.AsArray();
            if (steps.Any(step => step is not JsonObject)) throw new InvalidOperationException("高级步骤必须是对象数组。");
        }
        catch (Exception error) { SetResult($"无法编辑高级步骤 · {error.Message}"); return; }
        var panel = new StackPanel { Spacing = 10, MinWidth = 480 };
        void Redraw()
        {
            panel.Children.Clear();
            for (int i = 0; i < steps.Count; i++)
            {
                var step = steps[i]!.AsObject();
                var card = new StackPanel { Spacing = 4 };
                card.Children.Add(new TextBlock { Text = $"步骤 {i + 1}", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
                AddStringField(card, step, "command", "命令模板（支持多行和 {{变量}}）", true);
                AddStringField(card, step, "description", "步骤说明", false);
                AddStringField(card, step, "capture_stdout_as", "捕获输出为运行时变量（供后续步骤使用）", false);
                var removeStep = new Button { Content = "删除此步骤" };
                removeStep.Click += (_, _) => { steps.Remove(step); Redraw(); };
                card.Children.Add(removeStep);
                if (step["params"] is not JsonArray parameters)
                {
                    if (step["params"] != null) throw new InvalidOperationException("params 必须是数组。");
                    parameters = new JsonArray();
                }
                for (int j = 0; j < parameters.Count; j++)
                {
                    if (parameters[j] is not JsonObject param) throw new InvalidOperationException("参数必须是对象。");
                    var box = new StackPanel { Spacing = 3, Margin = new Thickness(16, 0, 0, 0) };
                    box.Children.Add(new TextBlock { Text = $"参数 {j + 1}" });
                    AddStringField(box, param, "name", "参数名", false);
                    AddStringField(box, param, "description", "参数说明", false);
                    bool hasDefault = param["default"] != null;
                    var defaultCheck = new CheckBox { Content = "设置默认值", IsChecked = hasDefault };
                    var defaultBox = new TextBox { Header = "默认值", Text = hasDefault ? param["default"]!.GetValue<string>() : "", IsEnabled = hasDefault };
                    AutomationProperties.SetAutomationId(defaultBox, "PlaybookParam_default");
                    defaultCheck.Checked += (_, _) => { defaultBox.IsEnabled = true; param["default"] = defaultBox.Text; };
                    defaultCheck.Unchecked += (_, _) => { defaultBox.IsEnabled = false; param["default"] = null; };
                    defaultBox.TextChanged += (_, _) => { if (defaultCheck.IsChecked == true && defaultBox.Text != (param["default"]?.GetValue<string>() ?? "")) param["default"] = defaultBox.Text; };
                    box.Children.Add(defaultCheck); box.Children.Add(defaultBox);
                    var required = new CheckBox { Content = "必填", IsChecked = param["required"]?.GetValue<bool>() ?? false };
                    AutomationProperties.SetAutomationId(required, "PlaybookParam_required");
                    required.Checked += (_, _) => param["required"] = true;
                    required.Unchecked += (_, _) => param["required"] = false;
                    box.Children.Add(required);
                    var removeParam = new Button { Content = "删除参数" };
                    removeParam.Click += (_, _) => { parameters.Remove(param); Redraw(); };
                    box.Children.Add(removeParam); card.Children.Add(box);
                }
                var addParam = new Button { Content = "添加参数" };
                addParam.Click += (_, _) => { if (step["params"] == null) step["params"] = parameters; parameters.Add(new JsonObject { ["name"] = "", ["description"] = null, ["default"] = null, ["required"] = false }); Redraw(); };
                card.Children.Add(addParam); panel.Children.Add(card);
            }
            var addStep = new Button { Content = "添加高级步骤" };
            addStep.Click += (_, _) => { if (definition["advanced_steps"] == null) definition["advanced_steps"] = steps; steps.Add(new JsonObject { ["command"] = "", ["description"] = null, ["params"] = new JsonArray() }); Redraw(); };
            panel.Children.Add(addStep);
        }
        try { Redraw(); }
        catch (Exception error) { SetResult($"无法编辑高级步骤 · {error.Message}"); return; }
        var dialog = new ContentDialog {
            XamlRoot = Content.XamlRoot, Title = "高级步骤与参数",
            Content = new ScrollViewer { Content = panel, MaxHeight = 520, VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
            PrimaryButtonText = "应用到草稿", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close
        };
        busy = true; Paint();
        try
        {
            if (await dialog.ShowThemedAsync() != ContentDialogResult.Primary) return;
            using var json = JsonDocument.Parse(definition.ToJsonString());
            FillFields(PlaybookDocument.From(json.RootElement.Clone()));
            EditorChanged();
            SetResult("高级步骤已应用到草稿；保存后才能预演。", editing?.Name);
        }
        catch (Exception error) { SetResult($"高级步骤未应用 · {error.Message}"); }
        finally { busy = false; Paint(); }
    }

    private static void AddStringField(StackPanel panel, JsonObject target, string key, string label, bool multiline)
    {
        string original = target[key]?.GetValue<string>() ?? "";
        var box = new TextBox { Header = label, Text = original, AcceptsReturn = multiline,
            MinHeight = multiline ? 65 : 0, TextWrapping = multiline ? TextWrapping.Wrap : TextWrapping.NoWrap };
        AutomationProperties.SetAutomationId(box, "PlaybookAdvanced_" + key);
        box.TextChanged += (_, _) => {
            string current = target[key]?.GetValue<string>() ?? "";
            if (box.Text != current) target[key] = !multiline && box.Text.Length == 0 ? null : box.Text;
        };
        panel.Children.Add(box);
    }
}
