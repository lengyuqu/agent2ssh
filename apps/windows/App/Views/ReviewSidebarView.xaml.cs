using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Agent2SSHNative.Views;

public sealed partial class ReviewSidebarView : UserControl
{
    private MainWindow? owner;

    public ReviewSidebarView() => InitializeComponent();

    internal void Bind(MainWindow main) => owner = main;

    private void JumpToApprovalMode(object sender, RoutedEventArgs e)
    {
        Control target = ApprovalModeRow.Visibility == Visibility.Visible && ApprovalModePicker.IsEnabled
            ? ApprovalModePicker : ApprovalPoliciesButton;
        target.Focus(FocusState.Programmatic);
        target.StartBringIntoView(new BringIntoViewOptions { VerticalAlignmentRatio = 0, AnimationDesired = false });
    }

    private void ApprovalFilterChanged(object sender, TextChangedEventArgs e) => owner?.ApprovalFilterChanged(sender, e);
    private void ApprovalKeyboardClick(object sender, RoutedEventArgs e) => owner?.ApprovalKeyboardClick(sender, e);
    private void ApprovalKeyboardFocused(object sender, RoutedEventArgs e) => owner?.ApprovalKeyboardFocused(sender, e);
    private void ApprovalKeyboardKeyDown(object sender, KeyRoutedEventArgs e) => owner?.ApprovalKeyboardKeyDown(sender, e);
    private void ApprovalModeChanged(object sender, SelectionChangedEventArgs e) => owner?.ApprovalModeChanged(sender, e);
    private void ChangeApprovalHistory(object sender, RoutedEventArgs e) => owner?.ChangeApprovalHistory(sender, e);
    private void ChangeGate(object sender, RoutedEventArgs e) => owner?.ChangeGate(sender, e);
    private void CloseReview(object sender, RoutedEventArgs e) => owner?.CloseReview(sender, e);
    private void LocateTypedApproval(object sender, RoutedEventArgs e) => owner?.LocateTypedApproval(sender, e);
    private void OpenApprovalEvents(object sender, RoutedEventArgs e) => owner?.OpenApprovalEvents(sender, e);
    private void RejectVisibleApprovals(object sender, RoutedEventArgs e) => owner?.RejectVisibleApprovals(sender, e);
    private void ShowApprovalPolicies(object sender, RoutedEventArgs e) => owner?.ShowApprovalPolicies(sender, e);
    private void ToggleApprovalNotifications(object sender, RoutedEventArgs e) => owner?.ToggleApprovalNotifications(sender, e);
}
