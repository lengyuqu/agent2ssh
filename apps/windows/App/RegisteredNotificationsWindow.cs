using System;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed class RegisteredNotificationsWindow : Window
{
    private readonly MainWindow owner;
    private readonly Grid root = Id(new Grid { Padding = new Thickness(16), RowSpacing = 9 }, "Root");
    private readonly ListView list = Id(new ListView { SelectionMode = ListViewSelectionMode.Single }, "List");
    private readonly TextBlock caption = Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, "Caption");
    private readonly TextBlock delivery = Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, "Delivery");
    private readonly TextBlock status = Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, "Status");
    private readonly Button locate = Id(new Button { Content = "定位通知" }, "Locate");
    private readonly Button review = Id(new Button { Content = "复核审批" }, "Review");
    private readonly Button reconcile = Id(new Button { Content = "只读核对结果" }, "Reconcile");
    private RegisteredNotification? locatedApproval;
    private bool restoring, locating, reviewing, closed, exiting;

    internal bool Busy => reviewing;

    internal RegisteredNotificationsWindow(MainWindow owner, RegisteredNotification[] rows, string message)
    {
        this.owner = owner;
        Title = "登记服务通知中心 · Agent2SSH";
        AppWindow.ResizeClient(new SizeInt32(620, 480));
        var close = Id(new Button { Content = "关闭" }, "Close");
        var bar = new ActionRow();
        foreach (var button in new[] { locate, review, reconcile, close }) bar.Children.Add(button);
        AddRow(caption);
        AddRow(list, fill: true);
        AddRow(delivery);
        AddRow(status);
        AddRow(bar);
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [locate]);
        UiTheme.ToolStatus(status, caption);
        UiTheme.ToolLists(list);

        AutomationProperties.SetName(list, "登记服务通知");
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        list.ContainerContentChanging += (_, args) =>
        {
            if (args.InRecycleQueue || args.Item is not RegisteredNotification item) return;
            AutomationProperties.SetAutomationId(args.ItemContainer, "RegisteredNotificationItem-" + item.Activation.ToString("N"));
            AutomationProperties.SetName(args.ItemContainer, item.ToString());
        };
        list.SelectionChanged += (_, _) =>
        {
            if (restoring) return;
            locatedApproval = null;
            status.Text = "";
            PaintActions();
        };
        locate.Click += async (_, _) =>
        {
            if (list.SelectedItem is RegisteredNotification item) await owner.LocateRegisteredNotification(this, item);
        };
        review.Click += async (_, _) => await Review();
        reconcile.Click += async (_, _) => await Reconcile();
        close.Click += (_, _) => { if (!reviewing) Close(); };
        AppWindow.Closing += (_, args) => { if (!exiting && reviewing) args.Cancel = true; };
        Closed += (_, _) => closed = true;
        status.Text = message;
        SetRows(rows);
    }

    internal void ForceClose()
    {
        if (closed) return;
        exiting = true;
        Close();
    }

    internal void SetRows(RegisteredNotification[] rows)
    {
        if (closed) return;
        var selected = list.SelectedItem as RegisteredNotification;
        restoring = true;
        list.ItemsSource = rows;
        list.SelectedItem = rows.FirstOrDefault(item => item.Activation == selected?.Activation);
        restoring = false;
        caption.Text = rows.Length == 0 ? "在实时活动中选择登记服务后，待审批和异常活动将显示在这里。"
            : $"登记服务通知 · {rows.Length} 条";
        PaintActions();
    }

    internal void BeginLocation(RegisteredNotification item)
    {
        locating = true;
        list.SelectedItem = item;
        list.ScrollIntoView(item);
        locatedApproval = null;
        status.Text = "正在核对通知所属的登记服务和记录…";
        PaintActions();
    }

    internal void LocatedApproval(RegisteredNotification item, bool capability)
    {
        if (closed) return;
        locatedApproval = capability ? item : null;
        EndLocation(capability ? "已定位待审批请求。请在应用内复核后决定。" : "已定位待审批请求。此服务版本无法确认审批决定。");
        if (review.IsEnabled) review.Focus(FocusState.Programmatic);
    }

    internal void EndLocation(string message)
    {
        if (closed) return;
        locating = false;
        status.Text = message;
        PaintActions();
    }

    internal void ReportNotificationRefusal(string message)
    {
        if (closed) return;
        status.Text = message;
    }

    private async Task Review()
    {
        if (closed || locating || reviewing || locatedApproval is not { } item || !ReferenceEquals(list.SelectedItem, item)) return;
        reviewing = true;
        PaintActions();
        try
        {
            var request = await owner.ReadRegisteredNotificationReview(this, item);
            var summary = new TextBlock
            {
                Text = $"登记服务「{item.Key.Source.Alias}」\n主机 {request.Host} · 风险 {request.RiskLevel}\n" +
                    $"有效期至 {request.ExpiresAt.ToLocalTime():HH:mm:ss}\n\n{request.Command}",
                TextWrapping = TextWrapping.Wrap,
                IsTextSelectionEnabled = true,
                FontFamily = new FontFamily("Consolas")
            };
            var answer = await new ContentDialog
            {
                XamlRoot = root.XamlRoot,
                Title = "复核登记服务审批",
                Content = new ScrollViewer { MaxHeight = 350, Content = summary },
                PrimaryButtonText = "继续批准",
                SecondaryButtonText = "继续拒绝",
                CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Close
            }.ShowThemedAsync();
            if (answer == ContentDialogResult.None || closed) return;
            RegisteredNotificationSession.RequireUnlocked();
            bool approve = answer == ContentDialogResult.Primary;
            string action = approve ? "批准" : "拒绝";
            var confirmed = await new ContentDialog
            {
                XamlRoot = root.XamlRoot,
                Title = $"确认{action}审批？",
                Content = $"此决定将提交到登记服务「{item.Key.Source.Alias}」。",
                PrimaryButtonText = $"确认{action}",
                CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Close
            }.ShowThemedAsync();
            if (confirmed != ContentDialogResult.Primary || closed) return;
            locatedApproval = null;
            status.Text = "正在重新核对审批并等待登记服务回执…";
            status.Text = await owner.SubmitRegisteredNotificationDecision(this, item, request, approve);
        }
        catch (Exception error)
        {
            locatedApproval = null;
            if (!closed) status.Text = RegisteredNotificationException.Explain(error);
        }
        finally
        {
            reviewing = false;
            if (!closed) PaintActions();
        }
    }

    private async Task Reconcile()
    {
        if (closed || locating || reviewing || list.SelectedItem is not RegisteredNotification item || !owner.RegisteredDecisionUnknown(item)) return;
        reviewing = true;
        PaintActions();
        try { status.Text = await owner.ReconcileRegisteredNotification(this, item); }
        catch (Exception error) { if (!closed) status.Text = RegisteredNotificationException.Explain(error); }
        finally
        {
            reviewing = false;
            if (!closed) PaintActions();
        }
    }

    private void PaintActions()
    {
        var selected = list.SelectedItem as RegisteredNotification;
        bool available = !locating && !reviewing && selected != null;
        bool unknown = selected != null && owner.RegisteredDecisionUnknown(selected);
        delivery.Text = selected == null ? "" : owner.RegisteredNotificationDelivery(selected.Activation);
        list.IsEnabled = !locating && !reviewing;
        locate.IsEnabled = available && !unknown;
        review.IsEnabled = available && locatedApproval != null && ReferenceEquals(selected, locatedApproval) && !unknown;
        reconcile.IsEnabled = available && unknown;
    }

    private void AddRow(FrameworkElement item, bool fill = false)
    {
        Grid.SetRow(item, root.RowDefinitions.Count);
        root.RowDefinitions.Add(new RowDefinition { Height = fill ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        root.Children.Add(item);
    }

    private static T Id<T>(T element, string name) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, "RegisteredNotifications" + name);
        return element;
    }
}
