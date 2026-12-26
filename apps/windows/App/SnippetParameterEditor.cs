using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative;

/// <summary>A text field that retains the daemon's exact multiline value until the displayed text changes.</summary>
internal sealed class SnippetTextField
{
    private readonly string? original;
    private readonly string initialDisplay;

    internal SnippetTextField(string header, string? value, bool multiline = false)
    {
        original = value;
        Input = new TextBox
        {
            Header = header,
            AcceptsReturn = multiline,
            TextWrapping = multiline ? TextWrapping.Wrap : TextWrapping.NoWrap,
            MinHeight = multiline ? 54 : 0,
            Text = value ?? ""
        };
        initialDisplay = Input.Text;
    }

    internal TextBox Input { get; }
    internal string? Value => SnippetModel.EditedText(original, initialDisplay, Input.Text);
}

internal sealed class SnippetParameterEditor : StackPanel
{
    private readonly StackPanel rowsPanel = new() { Spacing = 8 };
    private readonly List<Row> rows = [];

    internal SnippetParameterEditor(SnippetParameter[]? parameters)
    {
        Spacing = 8;
        AutomationProperties.SetAutomationId(this, "SnippetParams");
        var add = new Button { Content = "添加参数" };
        AutomationProperties.SetAutomationId(add, "SnippetParamAdd");
        add.Click += (_, _) =>
        {
            var row = Add(new SnippetParameter(""));
            RefreshRows();
            row.Name.Input.Focus(FocusState.Programmatic);
        };
        Children.Add(new TextBlock { Text = "参数", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        Children.Add(rowsPanel);
        Children.Add(add);
        foreach (var parameter in parameters ?? []) Add(parameter);
        RefreshRows();
    }

    internal SnippetParameter[] Read() => rows.Select(row => row.Value).ToArray();

    internal string? ValidateRows()
    {
        var errors = SnippetModel.ParameterErrors(Read());
        for (int i = 0; i < errors.Length; i++)
        {
            rows[i].Error.Text = errors[i] ?? "";
            AutomationProperties.SetHelpText(rows[i].Error, rows[i].Error.Text);
            rows[i].Error.Visibility = errors[i] == null ? Visibility.Collapsed : Visibility.Visible;
        }
        int first = Array.FindIndex(errors, error => error != null);
        return first < 0 ? null : $"第 {first + 1} 个参数：{errors[first]}";
    }

    private Row Add(SnippetParameter value)
    {
        var row = new Row(value);
        rows.Add(row);
        rowsPanel.Children.Add(row.Container);
        row.Name.Input.TextChanged += (_, _) => ValidateRows();
        row.Up.Click += (_, _) => Move(row, -1);
        row.Down.Click += (_, _) => Move(row, 1);
        row.Remove.Click += (_, _) =>
        {
            rows.Remove(row);
            rowsPanel.Children.Remove(row.Container);
            RefreshRows();
        };
        return row;
    }

    private void Move(Row row, int offset)
    {
        int from = rows.IndexOf(row);
        int to = from + offset;
        if (from < 0 || to < 0 || to >= rows.Count) return;
        rows.RemoveAt(from);
        rows.Insert(to, row);
        rowsPanel.Children.RemoveAt(from);
        rowsPanel.Children.Insert(to, row.Container);
        RefreshRows();
        Control focus = offset < 0 && row.Up.IsEnabled ? row.Up : offset > 0 && row.Down.IsEnabled ? row.Down : row.Name.Input;
        focus.Focus(FocusState.Programmatic);
    }

    private void RefreshRows()
    {
        for (int i = 0; i < rows.Count; i++) rows[i].SetPosition(i, rows.Count);
        ValidateRows();
    }

    private sealed class Row
    {
        private readonly SnippetTextField description, defaultValue;
        private readonly CheckBox required = new() { Content = "必填" };
        private readonly CheckBox hasDefault = new() { Content = "有默认值" };

        internal Row(SnippetParameter parameter)
        {
            Name = new("名称", parameter.Name);
            description = new("说明", parameter.Description, multiline: true);
            defaultValue = new("默认值", parameter.Default, multiline: true);
            defaultValue.Input.PlaceholderText = "留空表示空字符串";
            required.IsChecked = parameter.Required;
            hasDefault.IsChecked = parameter.Default != null;
            defaultValue.Input.IsEnabled = hasDefault.IsChecked == true;
            hasDefault.Checked += (_, _) => defaultValue.Input.IsEnabled = true;
            hasDefault.Unchecked += (_, _) => defaultValue.Input.IsEnabled = false;

            var checkboxes = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
            checkboxes.Children.Add(required);
            checkboxes.Children.Add(hasDefault);
            var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            buttons.Children.Add(Up);
            buttons.Children.Add(Down);
            buttons.Children.Add(Remove);
            var textFields = new Grid { ColumnSpacing = 10 };
            textFields.ColumnDefinitions.Add(new ColumnDefinition());
            textFields.ColumnDefinitions.Add(new ColumnDefinition());
            textFields.Children.Add(defaultValue.Input);
            Grid.SetColumn(description.Input, 1);
            textFields.Children.Add(description.Input);

            var fields = new StackPanel { Spacing = 6 };
            fields.Children.Add(Name.Input);
            fields.Children.Add(checkboxes);
            fields.Children.Add(textFields);
            fields.Children.Add(Error);
            fields.Children.Add(buttons);
            Container = new Border
            {
                BorderBrush = new SolidColorBrush(Windows.UI.Color.FromArgb(255, 68, 78, 94)),
                BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(6),
                Padding = new Thickness(10), Child = fields
            };
        }

        internal Border Container { get; }
        internal SnippetTextField Name { get; }
        internal Button Up { get; } = new() { Content = "上移" };
        internal Button Down { get; } = new() { Content = "下移" };
        internal Button Remove { get; } = new() { Content = "删除参数" };
        internal TextBlock Error { get; } = new()
        {
            TextWrapping = TextWrapping.Wrap,
            Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(255, 255, 162, 144))
        };

        internal SnippetParameter Value => new(Name.Value ?? "", description.Value,
            hasDefault.IsChecked == true ? defaultValue.Value ?? "" : null, required.IsChecked == true);

        internal void SetPosition(int i, int count)
        {
            Up.IsEnabled = i > 0;
            Down.IsEnabled = i < count - 1;
            void Identify(DependencyObject control, string id, string label)
            {
                AutomationProperties.SetAutomationId(control, $"SnippetParam{id}-{i}");
                if (label.Length > 0) AutomationProperties.SetName(control, $"第 {i + 1} 个参数 · {label}");
            }
            Identify(Container, "Row", "");
            Identify(Name.Input, "Name", "名称");
            Identify(required, "Required", "必填");
            Identify(hasDefault, "HasDefault", "有默认值");
            Identify(defaultValue.Input, "Default", "默认值");
            Identify(description.Input, "Description", "说明");
            Identify(Up, "Up", "上移");
            Identify(Down, "Down", "下移");
            Identify(Remove, "Remove", "删除");
            Identify(Error, "Error", "");
        }
    }
}
