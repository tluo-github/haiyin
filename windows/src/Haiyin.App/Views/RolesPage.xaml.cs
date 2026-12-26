using System.Diagnostics;
using System.Globalization;
using Haiyin.App.Services;
using Haiyin.Core.Models;
using Haiyin.Core.Roles;
using Haiyin.Core.Storage;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Microsoft.UI.Xaml.Shapes;

namespace Haiyin.App.Views;

/// <summary>「设置 → 角色」（W22）：左边列表按项目分组，右边编辑，改完自动保存。</summary>
public sealed partial class RolesPage : Page
{
    private readonly DispatcherTimer _save = new() { Interval = TimeSpan.FromMilliseconds(500) };
    private Role? _role;
    private bool _dirty;

    // 编辑区里会被别处刷新的控件
    private TextBlock _preview = null!;
    private ComboBox _previewTool = null!;
    private StackPanel _rules = null!;

    private static RoleStore? Store => App.Services.Roles;

    public RolesPage()
    {
        InitializeComponent();
        NoticeBar.IsOpen = false;
        _save.Tick += (_, _) => Flush();
        var menu = new MenuFlyout();
        AddNew(menu, "空白角色", new Role { Id = "role", Name = "新角色" });
        menu.Items.Add(new MenuFlyoutSeparator());
        foreach (var template in RoleLook.Templates)
        {
            AddNew(menu, template.Name, template);
            var button = new Button { Content = $"{template.Name}　{template.Summary}", Style = Ui.Style("ChipButtonStyle"), HorizontalContentAlignment = HorizontalAlignment.Left };
            AutomationProperties.SetName(button, "用模板新建：" + template.Name);
            button.Click += (_, _) => Create(template);
            TemplateList.Children.Add(button);
        }
        NewButton.Flyout = menu;
        Select(First());
    }

    protected override void OnNavigatedFrom(NavigationEventArgs e)
    {
        Flush();
        base.OnNavigatedFrom(e);
    }

    private static Role? First() => Store?.List() is [var first, ..] ? first : null;

    // ---------------- 列表 ----------------

    private void AddNew(MenuFlyout menu, string label, Role template)
    {
        var item = new MenuFlyoutItem { Text = label };
        item.Click += (_, _) => Create(template);
        menu.Items.Add(item);
    }

    private void Create(Role template)
    {
        Flush();
        if (Store?.Add(template) is { } role)
        {
            SearchBox.Text = "";
            Select(role);
        }
    }

    private void OnDuplicateClick(object sender, RoutedEventArgs e)
    {
        Flush();
        if (_role is { } role)
        {
            Create(role with { Name = role.Name + " 副本" });
        }
    }

    private void OnSearchChanged(object sender, TextChangedEventArgs e) => RenderList();

    private void Select(Role? role)
    {
        Flush();
        _role = role;
        RenderList();
        RenderEditor();
    }

    private void RenderList()
    {
        var all = Store?.List() ?? [];
        CountText.Text = string.Format(CultureInfo.CurrentCulture, "角色 {0} 个", all.Count);
        var query = SearchBox.Text.Trim();
        var shown = all.Where(r => query.Length == 0 || new[] { r.Name, r.Id, r.Project ?? "" }.Any(t => t.Contains(query, StringComparison.CurrentCultureIgnoreCase)));
        RoleList.Children.Clear();
        // 全局在前，再按项目名
        foreach (var group in shown.GroupBy(r => r.Project, StringComparer.OrdinalIgnoreCase).OrderBy(g => g.Key is null ? 0 : 1).ThenBy(g => g.Key, StringComparer.CurrentCultureIgnoreCase))
        {
            RoleList.Children.Add(new TextBlock
            {
                Text = $"{(group.Key is null ? "全局" : "项目 · " + group.Key)}  {group.Count()}",
                Style = Ui.Style("SectionHeaderTextStyle"),
                Margin = new Thickness(8, 8, 0, 4),
            });
            foreach (var role in group)
            {
                RoleList.Children.Add(Row(role));
            }
        }
    }

    private Button Row(Role role)
    {
        var grid = new Grid { ColumnSpacing = 10 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.Children.Add(new Ellipse { Width = 9, Height = 9, Fill = WorkspaceBrushes.ForRole(role.Color), VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 6, 0, 0) });
        var text = new StackPanel { Spacing = 2 };
        var head = new Grid { ColumnSpacing = 8 };
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var title = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        title.Children.Add(new TextBlock { Text = role.Name, FontWeight = FontWeights.SemiBold, MaxWidth = 130, TextTrimming = TextTrimming.CharacterEllipsis });
        if (role.IsBrain)
        {
            title.Children.Add(Ui.RolePill("大脑", role.Color));
        }
        head.Children.Add(title);
        var id = new TextBlock { Text = role.Enabled ? role.Id : "已停用", Style = Ui.Style("TertiaryCaptionStyle"), MaxWidth = 90, TextTrimming = TextTrimming.CharacterEllipsis, TextWrapping = TextWrapping.NoWrap };
        Grid.SetColumn(id, 1);
        head.Children.Add(id);
        text.Children.Add(head);
        if (role.Summary.Length > 0)
        {
            text.Children.Add(new TextBlock { Text = role.Summary, Style = Ui.Style("SecondaryTextStyle"), FontSize = 12.5, TextWrapping = TextWrapping.Wrap, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis });
        }
        Grid.SetColumn(text, 1);
        grid.Children.Add(text);
        var button = new Button
        {
            Content = grid,
            Style = Ui.Style(role.Id == _role?.Id ? "SettingsNavSelectedStyle" : "SettingsNavStyle"),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Opacity = role.Enabled ? 1 : 0.6,
        };
        AutomationProperties.SetName(button, "角色 " + role.Name);
        button.Click += (_, _) => Select(Store?.Get(role.Id));
        return button;
    }

    // ---------------- 编辑 ----------------

    /// <summary>改一处：先更新内存，停手半秒后写库。</summary>
    private void Edit(Func<Role, Role> change)
    {
        if (_role is null)
        {
            return;
        }
        _role = change(_role);
        _dirty = true;
        _save.Stop();
        _save.Start();
        RenderPreview();
    }

    private void Flush()
    {
        _save.Stop();
        if (!_dirty || _role is not { } role)
        {
            return;
        }
        _dirty = false;
        // 名称清空时先不存空名
        Store?.Upsert(role with { Name = string.IsNullOrWhiteSpace(role.Name) ? role.Id : role.Name.Trim() });
        RenderList();
    }

    private void RenderEditor()
    {
        EditorPanel.Visibility = _role is null ? Visibility.Collapsed : Visibility.Visible;
        EmptyPanel.Visibility = _role is null ? Visibility.Visible : Visibility.Collapsed;
        Editor.Children.Clear();
        if (_role is not { } role)
        {
            return;
        }

        // 头部：颜色块、名称、启用开关、删除
        var head = new Grid { ColumnSpacing = 14 };
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var icon = Ui.Icon("\uE77B", null, 19);
        icon.Foreground = WorkspaceBrushes.White;
        var tile = Ui.IconTile(icon, 40);
        tile.Background = WorkspaceBrushes.ForRole(role.Color);
        head.Children.Add(tile);
        var title = new TextBlock { Text = role.Name, FontSize = 18, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
        Grid.SetColumn(title, 1);
        head.Children.Add(title);
        var tools = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        var enabled = new ToggleSwitch { IsOn = role.Enabled, OnContent = "启用", OffContent = "停用", MinWidth = 0 };
        AutomationProperties.SetName(enabled, "启用角色");
        enabled.Toggled += (_, _) => Edit(r => r with { Enabled = enabled.IsOn });
        tools.Children.Add(enabled);
        var delete = Ui.SubtleButton("\uE74D", null, "删除角色", async (_, _) => await DeleteAsync());
        AutomationProperties.SetName(delete, "删除角色");
        tools.Children.Add(delete);
        Grid.SetColumn(tools, 2);
        head.Children.Add(tools);
        Editor.Children.Add(head);

        // 名称与 ID
        var names = Columns(2, 1);
        var name = new TextBox { Header = "角色名称", Text = role.Name, MaxLength = 40 };
        name.TextChanged += (_, _) =>
        {
            if (name.Text != _role?.Name)
            {
                title.Text = name.Text;
                Edit(r => r with { Name = name.Text });
            }
        };
        names.Children.Add(name);
        var id = new TextBox { Header = "英文 ID", Text = role.Id, MaxLength = 40 };
        id.LostFocus += (_, _) => RenameId(id);
        Grid.SetColumn(id, 1);
        names.Children.Add(id);
        Editor.Children.Add(names);

        Editor.Children.Add(Input("简介", role.Summary, "一句话说明，显示在列表和新建对话里", text => Edit(r => r with { Summary = text })));

        // 项目与颜色
        var looks = Columns(1, 1);
        var project = new ComboBox { Header = "所属项目", HorizontalAlignment = HorizontalAlignment.Stretch };
        project.Items.Add(new ComboBoxItem { Content = "全局（所有工作区可用）" });
        var folders = (App.Services.Workspaces?.List(includeHidden: true) ?? [])
            .Select(w => System.IO.Path.GetFileName(System.IO.Path.TrimEndingDirectorySeparator(w.Path)))
            .Append(role.Project ?? "").Where(n => n.Length > 0).Distinct(StringComparer.OrdinalIgnoreCase).Order(StringComparer.CurrentCultureIgnoreCase).ToList();
        foreach (var folder in folders)
        {
            project.Items.Add(new ComboBoxItem { Content = folder, Tag = folder });
        }
        project.SelectedIndex = role.Project is null ? 0 : folders.FindIndex(f => string.Equals(f, role.Project, StringComparison.OrdinalIgnoreCase)) + 1;
        project.SelectionChanged += (_, _) => Edit(r => r with { Project = (project.SelectedItem as ComboBoxItem)?.Tag as string });
        looks.Children.Add(project);
        var colors = new StackPanel { Spacing = 8 };
        colors.Children.Add(new TextBlock { Text = "头像颜色" });
        var swatches = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        foreach (var color in RoleLook.Colors)
        {
            var dot = new Grid { Width = 26, Height = 26 };
            dot.Children.Add(new Ellipse { Fill = WorkspaceBrushes.ForRole(color.Key) });
            if (RoleLook.ColorOf(role.Color).Key == color.Key)
            {
                var check = Ui.Icon("\uE73E", null, 12);
                check.Foreground = WorkspaceBrushes.White;
                dot.Children.Add(check);
            }
            var button = new Button { Content = dot, Style = Ui.Style("SubtleButtonStyle"), Padding = new Thickness(0), CornerRadius = new CornerRadius(13) };
            ToolTipService.SetToolTip(button, color.Label);
            AutomationProperties.SetName(button, "颜色 " + color.Label);
            button.Click += (_, _) =>
            {
                Edit(r => r with { Color = color.Key });
                Flush();
                RenderEditor();
            };
            swatches.Children.Add(button);
        }
        colors.Children.Add(swatches);
        Grid.SetColumn(colors, 1);
        looks.Children.Add(colors);
        Editor.Children.Add(looks);

        var brain = new CheckBox { Content = "作为调度大脑（在线时在左栏所属工作区里置顶）", IsChecked = role.IsBrain };
        brain.Click += (_, _) =>
        {
            Edit(r => r with { IsBrain = brain.IsChecked == true });
            Flush();
            App.MainWindow?.RefreshSidebar();
        };
        Editor.Children.Add(brain);

        // 守则
        var rules = new StackPanel { Spacing = 8 };
        var rulesHead = new Grid();
        rulesHead.Children.Add(new TextBlock { Text = "附带守则文件（可选）", FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center });
        var rulesActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, HorizontalAlignment = HorizontalAlignment.Right };
        var templateMenu = new MenuFlyout();
        foreach (var tpl in RuleTemplates.All)
        {
            var item = new MenuFlyoutItem { Text = $"{tpl.Title}（{tpl.FileName}）" };
            ToolTipService.SetToolTip(item, tpl.Summary);
            item.Click += (_, _) => ApplyRuleTemplate(tpl);
            templateMenu.Items.Add(item);
        }
        var useTemplate = new Button { Content = "套用内置模板", Style = Ui.Style("ChipButtonStyle"), Flyout = templateMenu };
        rulesActions.Children.Add(useTemplate);
        var addRule = new HyperlinkButton { Content = "+ 添加守则 .md", Padding = new Thickness(0), VerticalAlignment = VerticalAlignment.Center };
        addRule.Click += async (_, _) => await AddRuleAsync();
        rulesActions.Children.Add(addRule);
        rulesHead.Children.Add(rulesActions);
        rules.Children.Add(rulesHead);
        _rules = new StackPanel { Spacing = 6 };
        rules.Children.Add(_rules);
        Editor.Children.Add(rules);
        RenderRules();

        var prompt = Input("开场提示词", role.Prompt, "写下每次新开这个角色时想交代的要求（可留空）", text => Edit(r => r with { Prompt = text }));
        prompt.AcceptsReturn = true;
        prompt.TextWrapping = TextWrapping.Wrap;
        prompt.MinHeight = 120;
        prompt.MaxHeight = 320;
        Editor.Children.Add(prompt);

        // 适用工具
        var supports = new StackPanel { Spacing = 6 };
        supports.Children.Add(new TextBlock { Text = "适用工具", FontWeight = FontWeights.SemiBold });
        var boxes = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 20 };
        foreach (var (tool, label) in new[] { (SessionTool.Claude, "Claude Code"), (SessionTool.Agy, "agy") })
        {
            var box = new CheckBox { Content = label, IsChecked = role.Supports(tool) };
            box.Click += (_, _) => Edit(r => r with
            {
                Tools = box.IsChecked == true ? [.. r.Tools, tool.ToWire()] : r.Tools.Where(t => !string.Equals(t, tool.ToWire(), StringComparison.OrdinalIgnoreCase)).ToList(),
            });
            boxes.Children.Add(box);
        }
        supports.Children.Add(boxes);
        Editor.Children.Add(supports);

        // 预览
        var preview = new StackPanel { Spacing = 8 };
        var previewHead = new Grid();
        previewHead.Children.Add(new TextBlock { Text = "启动内容预览", FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center });
        _previewTool = new ComboBox { HorizontalAlignment = HorizontalAlignment.Right, ItemsSource = new[] { "Claude Code", "agy" }, SelectedIndex = 0 };
        AutomationProperties.SetName(_previewTool, "预览哪个工具");
        _previewTool.SelectionChanged += (_, _) => RenderPreview();
        previewHead.Children.Add(_previewTool);
        preview.Children.Add(previewHead);
        _preview = new TextBlock { TextWrapping = TextWrapping.Wrap, FontFamily = Ui.Mono, FontSize = 12.5, IsTextSelectionEnabled = true };
        preview.Children.Add(new Border { Style = Ui.Style("IconTileStyle"), Padding = new Thickness(14, 12, 14, 12), Child = _preview });
        Editor.Children.Add(preview);
        RenderPreview();
    }

    private void RenderPreview()
    {
        if (_role is { } role && _preview is not null)
        {
            _preview.Text = RolePrompt.Preview(role, _previewTool.SelectedIndex == 1 ? SessionTool.Agy : SessionTool.Claude, App.Services.Paths.Rules, App.Services.UserProfile);
        }
    }

    private void RenderRules()
    {
        _rules.Children.Clear();
        if (_role is not { } role)
        {
            return;
        }
        if (role.RuleFiles.Count == 0)
        {
            _rules.Children.Add(Ui.Text("没有附带守则。守则是写给 AI 的长期规矩，存成 .md 文件，改了下次新建就用新的。", "TertiaryCaptionStyle"));
        }
        // 只写文件名的守则要看落在哪个项目：项目专属角色按它的工作区找
        var directory = App.Services.Workspaces?.List(includeHidden: true).FirstOrDefault(w => role.BelongsTo(w.Path))?.Path;
        foreach (var rule in role.RuleFiles)
        {
            var path = RolePrompt.ResolveRule(rule, directory, App.Services.Paths.Rules, App.Services.UserProfile);
            var grid = Columns(1);
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var text = new StackPanel { Spacing = 2 };
            text.Children.Add(new TextBlock { Text = System.IO.Path.GetFileName(rule), FontWeight = FontWeights.SemiBold });
            text.Children.Add(Ui.Text(path ?? (System.IO.Path.IsPathFullyQualified(rule)
                ? "文件不见了：" + rule
                : $"新建对话时在工作目录的 docs\\rules\\ 或 {App.Services.Paths.Rules} 里找"), "TertiaryCaptionStyle"));
            grid.Children.Add(text);
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
            if (path is not null)
            {
                actions.Children.Add(Chip("打开", () => OpenFile(path)));
            }
            actions.Children.Add(Chip("移除", () =>
            {
                Edit(r => r with { RuleFiles = r.RuleFiles.Where(f => f != rule).ToList() });
                RenderRules();
            }));
            Grid.SetColumn(actions, 1);
            grid.Children.Add(actions);
            _rules.Children.Add(new Border { Style = Ui.Style("IconTileStyle"), Padding = new Thickness(14, 10, 12, 10), Child = grid });
        }
    }

    private void ApplyRuleTemplate(RuleTemplate template)
    {
        try
        {
            var path = RuleTemplates.EnsureFile(App.Services.Paths.Rules, template);
            // 存文件名即可：RolePrompt 会自动到 ~/.haiyin/rules/ 里找到它
            Edit(r => r with { RuleFiles = r.RuleFiles.Append(template.FileName).Distinct(StringComparer.OrdinalIgnoreCase).ToList() });
            RenderRules();
            Notice(InfoBarSeverity.Success, $"已套用「{template.Title}」", path);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Notice(InfoBarSeverity.Error, "没能创建守则模板", ex.Message);
        }
    }

    private async Task AddRuleAsync()
    {
        try
        {
            if (await Pickers.PickFileAsync(".md") is { } path)
            {
                Edit(r => r with { RuleFiles = r.RuleFiles.Append(path).Distinct(StringComparer.OrdinalIgnoreCase).ToList() });
                RenderRules();
            }
        }
        catch (InvalidOperationException ex)
        {
            Notice(InfoBarSeverity.Error, "没打开选择框", ex.Message);
        }
    }

    private void OpenFile(string path)
    {
        try
        {
            using var _ = Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
        }
        catch (System.ComponentModel.Win32Exception ex)
        {
            Notice(InfoBarSeverity.Warning, "没能打开文件", ex.Message);
        }
    }

    private void RenameId(TextBox box)
    {
        var id = box.Text.Trim();
        if (_role is not { } role || id == role.Id)
        {
            return;
        }
        Flush();
        if (!RoleLook.IsValidId(id) || Store?.Get(id) is not null)
        {
            Notice(InfoBarSeverity.Warning, "英文 ID 没改", RoleLook.IsValidId(id) ? $"「{id}」已经被别的角色用了。" : "只能用小写字母、数字、_ 和 -。");
            box.Text = role.Id;
            return;
        }
        Store?.Rename(role.Id, id);
        _role = role with { Id = id };
        RenderList();
    }

    private async Task DeleteAsync()
    {
        if (_role is not { } role)
        {
            return;
        }
        var confirm = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = $"删除角色「{role.Name}」？",
            Content = new TextBlock { Text = "只删除海印里的角色，守则文件和用过它的会话都不受影响。", TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = "删除",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close,
        };
        if (await Ui.ShowDialogAsync(confirm) == ContentDialogResult.Primary)
        {
            _dirty = false;
            Store?.Delete(role.Id);
            Select(First());
        }
    }

    private async void OnImportClick(object sender, RoutedEventArgs e)
    {
        try
        {
            if (await Pickers.PickFileAsync(".json") is not { } path || Store is not { } store)
            {
                return;
            }
            var added = RoleImport.Parse(await File.ReadAllTextAsync(path)).Select(store.Add).ToList();
            Select(added[0]);
            Notice(InfoBarSeverity.Success, $"已导入 {added.Count} 个角色", "ID 重复的自动加了序号；守则路径如果是 Mac 上的，请重新添加。");
        }
        catch (Exception ex) when (ex is InvalidOperationException or InvalidDataException or IOException or UnauthorizedAccessException)
        {
            Notice(InfoBarSeverity.Error, "导入失败", ex.Message);
        }
    }

    // ---------------- 小工具 ----------------

    private static Grid Columns(params double[] stars)
    {
        var grid = new Grid { ColumnSpacing = 16 };
        foreach (var star in stars)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(star, GridUnitType.Star) });
        }
        return grid;
    }

    private static TextBox Input(string header, string text, string placeholder, Action<string> onChange)
    {
        // AcceptsReturn 之前赋多行文字会被截成一行，先当多行控件建
        var box = new TextBox { Header = header, AcceptsReturn = true, PlaceholderText = placeholder };
        box.Text = text;
        var last = box.Text;
        box.TextChanged += (_, _) =>
        {
            if (box.Text != last)
            {
                last = box.Text;
                onChange(box.Text.ReplaceLineEndings("\n"));
            }
        };
        return box;
    }

    private static Button Chip(string text, Action onClick)
    {
        var button = new Button { Content = text, Style = Ui.Style("ChipButtonStyle") };
        button.Click += (_, _) => onClick();
        return button;
    }

    private void Notice(InfoBarSeverity severity, string title, string message)
    {
        NoticeBar.Severity = severity;
        NoticeBar.Title = title;
        NoticeBar.Message = message;
        NoticeBar.IsOpen = true;
    }
}
