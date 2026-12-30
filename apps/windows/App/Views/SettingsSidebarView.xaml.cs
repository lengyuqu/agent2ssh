using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Data;
using Microsoft.UI.Xaml.Input;
using VirtualKey = Windows.System.VirtualKey;

namespace Agent2SSHNative.Views;

public sealed partial class SettingsSidebarView : UserControl
{
    private readonly CollectionViewSource groupedPages;
    private readonly Dictionary<string, SettingsPage> pages;
    private readonly DataTemplate pageRowTemplate;
    private readonly DataTemplate targetRowTemplate;
    private IReadOnlyList<SettingsSearchResult> results = [];
    private string visibleQuery = "";
    private SettingsPage? selectedPage;
    private SettingsPage? pendingPageActivation;

    public event Action<string, string?>? Navigated;

    public bool IsSearchComposing { get; private set; }

    public SettingsSidebarView()
    {
        InitializeComponent();
        pageRowTemplate = (DataTemplate)Resources["SettingsPageRowTemplate"];
        targetRowTemplate = (DataTemplate)Resources["SettingsTargetRowTemplate"];
        pages = SettingsNavigation.Groups.SelectMany(group => group.Pages).ToDictionary(page => page.Id, StringComparer.Ordinal);
        groupedPages = new CollectionViewSource
        {
            IsSourceGrouped = true,
            ItemsPath = new PropertyPath(nameof(SettingsGroup.Pages)),
            Source = SettingsNavigation.Groups
        };
        PageList.ItemsSource = groupedPages.View;
        SearchBox.TextCompositionStarted += (_, _) => IsSearchComposing = true;
        SearchBox.TextCompositionEnded += (_, _) => IsSearchComposing = false;
        SearchBox.LostFocus += (_, _) => IsSearchComposing = false;
        SelectPage("lifecycle");
    }

    public void SelectPage(string page)
    {
        // A programmatic page change supersedes a list activation that has not been delivered.
        if (!pages.TryGetValue(page, out var item)) return;
        pendingPageActivation = null;
        selectedPage = item;
        PageList.SelectedItem = item;
        ScrollToPage(item);
    }

    public bool ClearSearch()
    {
        if (SearchBox.Text.Length == 0) return false;
        SearchBox.Text = "";
        UpdateSearch();
        return true;
    }

    public void FocusSearch()
    {
        if (!SearchBox.Focus(FocusState.Programmatic))
            DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () => SearchBox.Focus(FocusState.Programmatic));
    }

    public void FocusSelected()
    {
        if (selectedPage == null || PageList.Visibility != Visibility.Visible) return;
        var item = selectedPage;
        if (TryFocusPage(item)) return;
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            if (ReferenceEquals(selectedPage, item) && PageList.Visibility == Visibility.Visible)
                TryFocusPage(item);
        });
    }

    private void ScrollToPage(SettingsPage item)
    {
        if (PageList.Visibility == Visibility.Visible)
            PageList.ScrollIntoView(item);
    }

    private bool TryFocusPage(SettingsPage item)
    {
        ScrollToPage(item);
        return PageList.ContainerFromItem(item) is Control container && container.Focus(FocusState.Programmatic);
    }

    private void PageSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (PageList.SelectedItem is SettingsPage item && !ReferenceEquals(selectedPage, item))
            QueuePageActivation(item);
    }

    private void PageClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is SettingsPage item) QueuePageActivation(item);
    }

    private void QueuePageActivation(SettingsPage item)
    {
        // A click can also change selection. Dispatch once while allowing a click on an
        // already selected page to return to its default view.
        bool queue = pendingPageActivation == null;
        pendingPageActivation = item;
        if (!queue) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (pendingPageActivation is not { } next) return;
            pendingPageActivation = null;
            SelectPage(next.Id);
            Navigated?.Invoke(next.Id, null);
        });
    }

    // Use the TextBox template part instead of overlaying a second clear button.
    private Button? searchClear;

    private void SearchLoaded(object sender, RoutedEventArgs e)
    {
        SearchBox.ApplyTemplate();
        if (Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(SearchBox) == 0 ||
            Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(SearchBox, 0) is not FrameworkElement template ||
            template.FindName("DeleteButton") is not Button clear) return;
        if (searchClear != null) searchClear.Click -= SearchClearClicked;
        searchClear = clear;
        clear.Click += SearchClearClicked;
        SyncSearchClear();
        AutomationProperties.SetAutomationId(clear, "SettingsSearchClear");
        AutomationProperties.SetName(clear, "清除搜索");
        AutomationProperties.SetAccessibilityView(clear, Microsoft.UI.Xaml.Automation.Peers.AccessibilityView.Content);
        ToolTipService.SetToolTip(clear, "清除搜索 (Esc)");
    }

    private void SearchClearClicked(object sender, RoutedEventArgs e)
    {
        // The native part may clear an unfocused box without restoring focus.
        ClearSearch();
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            if (SearchBox.IsLoaded && SearchBox.Text.Length == 0) FocusSearch();
        });
    }

    private void SyncSearchClear()
    {
        // The template's ButtonVisible overrides this local value while focused.
        // When focus moves to a result, keep the same template part available.
        if (searchClear != null)
            searchClear.Visibility = SearchBox.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void SearchChanged(object sender, TextChangedEventArgs e)
    {
        SyncSearchClear();
        UpdateSearch();
    }

    private void UpdateSearch()
    {
        string query = SearchBox.Text.Trim();
        if (visibleQuery == query) return;
        visibleQuery = query;
        results = SettingsNavigation.Search(query);

        bool searching = query.Length != 0;
        PageList.Visibility = searching ? Visibility.Collapsed : Visibility.Visible;
        ResultList.Visibility = searching && results.Count != 0 ? Visibility.Visible : Visibility.Collapsed;
        EmptySearchPanel.Visibility = searching && results.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        ResultList.ItemsSource = results;
        if (results.Count != 0)
        {
            ResultList.SelectedIndex = 0;
            ResultList.ScrollIntoView(results[0]);
        }
        if (!searching && selectedPage is { } item) ScrollToPage(item);
    }

    private void SearchResultClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is SettingsSearchResult result &&
            visibleQuery == SearchBox.Text.Trim() && results.Contains(result))
            NavigateToResult(result);
    }

    private void NavigateToResult(SettingsSearchResult result)
    {
        ClearSearch();
        SelectPage(result.Page.Id);
        FocusSelected();
        Navigated?.Invoke(result.Page.Id, result.Target);
    }

    private void SidebarPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (IsSearchComposing) return;
        if (e.Key == VirtualKey.Escape && ClearSearch())
        {
            FocusSearch();
            e.Handled = true;
        }
        // Holding Enter after activating a search result must not reopen the selected page.
        if (e.Key == VirtualKey.Enter && e.KeyStatus.WasKeyDown) e.Handled = true;
    }

    private void SearchPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (IsSearchComposing || e.Handled) return;
        if (e.Key == VirtualKey.Enter && SearchBox.Text.Trim().Length != 0)
        {
            UpdateSearch();
            if (results.Count != 0) NavigateToResult(results[0]);
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Down)
        {
            UpdateSearch();
            if (ResultList.SelectedItem is SettingsSearchResult result)
                FocusSearchResult(result);
            else if (PageList.Visibility == Visibility.Visible) FocusSelected();
            e.Handled = true;
        }
    }

    private void FocusSearchResult(SettingsSearchResult result)
    {
        ResultList.ScrollIntoView(result);
        if (ResultList.ContainerFromItem(result) is Control container && container.Focus(FocusState.Keyboard))
            return;
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            if (ReferenceEquals(ResultList.SelectedItem, result) &&
                ResultList.ContainerFromItem(result) is Control realized)
                realized.Focus(FocusState.Keyboard);
        });
    }

    private void ResultPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Handled || e.Key != VirtualKey.Enter) return;
        e.Handled = true;
        if (ResultList.SelectedItem is SettingsSearchResult result && visibleQuery == SearchBox.Text.Trim())
            NavigateToResult(result);
    }

    private void PageContainerChanging(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        if (e.InRecycleQueue || e.Item is not SettingsPage page) return;
        AutomationProperties.SetAutomationId(e.ItemContainer, "SettingsNav_" + page.Id);
        AutomationProperties.SetName(e.ItemContainer, page.Title);
    }

    private void ResultContainerChanging(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        if (e.InRecycleQueue || e.Item is not SettingsSearchResult result) return;
        e.ItemContainer.ContentTemplate = result.Target == null ? pageRowTemplate : targetRowTemplate;
        AutomationProperties.SetAutomationId(e.ItemContainer, "SettingsSearchResult_" + result.Id);
        AutomationProperties.SetName(e.ItemContainer, result.AccessibleName);
    }
}
