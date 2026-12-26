using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.System;

namespace Agent2SSHNative;

internal sealed class AdvancedSftpPanel : Grid
{
    internal readonly TextBox Glob = Field("FileAdvancedGlob", "文件名通配符，如 *.txt");
    internal readonly TextBox Mode = Field("FileAdvancedMode", "新权限（八进制）");
    internal readonly Button Search = Action("FileAdvancedSearchRun", "搜索");
    internal readonly Button Refresh = Action("FileAdvancedRefresh", "刷新权限");
    internal readonly Button Preview = Action("FileAdvancedPreview", "预览变更");
    internal readonly Button Confirm = Action("FileAdvancedConfirm", "确认修改权限");
    internal readonly Button CloseButton = Action("FileAdvancedClose", "关闭");
    internal readonly TextBlock Status = Text("FileAdvancedStatus");
    internal readonly StackPanel Results = new() { Spacing = 4 };

    internal AdvancedSftpPanel(string title, string location, bool search, bool stat, Action close)
    {
        AutomationProperties.SetAutomationId(this, "FileAdvancedPanel");
        AutomationProperties.SetName(this, title);
        AutomationProperties.SetLiveSetting(Status, AutomationLiveSetting.Polite);
        var heading = Text("FileAdvancedTitle", $"{title} · {location}");
        heading.FontSize = 16;
        heading.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        heading.VerticalAlignment = VerticalAlignment.Center;
        var header = new Grid { ColumnSpacing = 10 };
        header.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        header.Children.Add(heading);
        SetColumn(CloseButton, 1);
        header.Children.Add(CloseButton);
        CloseButton.Click += (_, _) => close();
        KeyDown += (_, args) =>
        {
            if (args.Key != VirtualKey.Escape) return;
            args.Handled = true;
            close();
        };

        var content = new StackPanel { Spacing = 8 };
        content.Children.Add(header);
        if (search)
        {
            var form = new Grid { ColumnSpacing = 5 };
            form.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
            form.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            form.Children.Add(Glob);
            SetColumn(Search, 1);
            form.Children.Add(Search);
            content.Children.Add(form);
        }
        if (stat)
        {
            var form = new VariableSizedWrapGrid { Orientation = Orientation.Horizontal, Margin = new(0, 0, 0, 2) };
            Mode.Width = 145;
            foreach (var control in new Control[] { Mode, Preview, Confirm, Refresh })
            {
                control.Margin = new(0, 0, 6, 4);
                form.Children.Add(control);
            }
            content.Children.Add(form);
        }
        content.Children.Add(Status);
        content.Children.Add(Results);
        Children.Add(new ScrollViewer { Padding = new(14, 9, 14, 9), Content = content });
    }

    internal void SetStatus(string text)
    {
        Status.Text = text;
        AutomationProperties.SetName(Status, text);
    }

    internal void AddText(string id, string text) => Results.Children.Add(Text(id, text));

    internal void AddResult(int index, string path, bool canLocate, Action locate)
    {
        var button = Action($"FileAdvancedResult-{index}", path);
        button.Content = new TextBlock { Text = path, TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetName(button, path);
        button.IsEnabled = canLocate;
        button.HorizontalAlignment = HorizontalAlignment.Stretch;
        button.HorizontalContentAlignment = HorizontalAlignment.Left;
        button.Click += (_, _) => locate();
        Results.Children.Add(button);
    }

    private static TextBox Field(string id, string name)
    {
        var field = new TextBox { PlaceholderText = name };
        AutomationProperties.SetAutomationId(field, id);
        AutomationProperties.SetName(field, name);
        return field;
    }

    private static Button Action(string id, string text)
    {
        var button = new Button { Content = text };
        AutomationProperties.SetAutomationId(button, id);
        return button;
    }

    private static TextBlock Text(string id, string text = "")
    {
        var label = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        AutomationProperties.SetAutomationId(label, id);
        return label;
    }
}
