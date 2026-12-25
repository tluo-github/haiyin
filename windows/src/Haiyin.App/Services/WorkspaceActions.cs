using System.ComponentModel;
using System.Diagnostics;
using Haiyin.App.Views;
using Haiyin.Core.Models;
using Haiyin.Core.Sidebar;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;

namespace Haiyin.App.Services;

/// <summary>工作区管理页与左栏共用的工作区操作（W08）。改完由调用方刷新界面。</summary>
internal static class WorkspaceActions
{
    /// <summary>当前展示顺序（与左栏一致：sort_order、名称），只含可见的。</summary>
    public static IReadOnlyList<Workspace> VisibleOrdered() =>
        WorkspaceGroups.Sort(App.Services.Workspaces?.List() ?? []);

    /// <summary>在可见工作区里上移 / 下移；隐藏的排在后面保持原顺序。</summary>
    public static void Move(Workspace workspace, int delta)
    {
        var store = App.Services.Workspaces;
        if (store is null)
        {
            return;
        }
        var all = WorkspaceGroups.Sort(store.List(includeHidden: true));
        var visible = all.Where(w => !w.Hidden).ToList();
        var hidden = all.Where(w => w.Hidden).Select(w => w.Id);
        store.Reorder([.. WorkspaceLook.Move(visible, workspace.Id, delta), .. hidden]);
    }

    public static void SetHidden(Workspace workspace, bool hidden)
    {
        var store = App.Services.Workspaces;
        if (store?.Get(workspace.Id) is { } current)
        {
            store.Upsert(current with { Hidden = hidden });
        }
    }

    /// <summary>新登记一个文件夹；已登记过返回原来那条（<paramref name="existed"/> 为 true）。</summary>
    public static Workspace? Add(string folder, out bool existed)
    {
        existed = false;
        var store = App.Services.Workspaces;
        if (store is null)
        {
            return null;
        }
        var path = System.IO.Path.TrimEndingDirectorySeparator(System.IO.Path.GetFullPath(folder));
        if (store.GetByPath(path) is { } found)
        {
            existed = true;
            return found;
        }
        var all = store.List(includeHidden: true);
        // 有手工顺序时排到最后，否则跟着按名称排
        var sort = all.Any(w => w.SortOrder > 0) ? all.Max(w => w.SortOrder) + 1 : 0;
        return store.Upsert(new Workspace
        {
            Id = Workspace.NewId(),
            Name = WorkspaceLook.NameOrFolder(null, path),
            Path = path,
            SortOrder = sort,
        });
    }

    /// <summary>删除登记前确认：只删海印里的记录，不碰硬盘文件夹，历史会话归到「未归属工作区」。</summary>
    public static async Task<bool> DeleteAsync(XamlRoot root, ElementTheme theme, Workspace workspace)
    {
        var confirm = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = $"删除工作区「{workspace.Name}」的登记？",
            Content = "只删除海印里的登记，不会删除硬盘上的文件夹；这里的历史会话会保留，归到「未归属工作区」。",
            PrimaryButtonText = "删除登记",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close,
        };
        if (await Ui.ShowDialogAsync(confirm) != ContentDialogResult.Primary)
        {
            return false;
        }
        return App.Services.Workspaces?.Delete(workspace.Id) == true;
    }

    /// <summary>在 Windows Terminal 里打开目录；失败返回原因。</summary>
    public static string? OpenTerminal(string path)
    {
        if (!Directory.Exists(path))
        {
            return "文件夹不存在：" + path;
        }
        try
        {
            using var _ = Process.Start(new ProcessStartInfo("wt.exe") { ArgumentList = { "-d", path }, UseShellExecute = false });
            return null;
        }
        catch (Win32Exception ex)
        {
            return "没能打开 Windows Terminal：" + ex.Message;
        }
    }

    /// <summary>编辑弹窗：显示名、备注、图标、色标、默认 AI 工具。保存了返回 true。</summary>
    public static async Task<bool> EditAsync(XamlRoot root, ElementTheme theme, Workspace workspace)
    {
        var folderName = WorkspaceLook.NameOrFolder(null, workspace.Path);
        var nameBox = new TextBox { Header = "显示名", Text = workspace.Name, PlaceholderText = $"留空就用文件夹名「{folderName}」", MaxLength = 40 };
        var noteBox = new TextBox { Header = "备注（一句话，显示在卡片和左栏悬停说明里）", Text = workspace.Note ?? "", MaxLength = 80 };

        var iconBox = new ComboBox { Header = "图标", MinWidth = 160 };
        foreach (var icon in WorkspaceLook.Icons)
        {
            iconBox.Items.Add(Item(icon.Key, Labeled(Ui.Icon(icon.Glyph, size: 14), icon.Label), icon.Label));
        }
        iconBox.SelectedIndex = Math.Max(0, WorkspaceLook.Icons.ToList().FindIndex(i => i.Key == workspace.Icon));

        var colorBox = new ComboBox { Header = "色标", MinWidth = 160 };
        colorBox.Items.Add(Item(null, Labeled(Ui.Icon("\uE91F", "WorkspaceIconDefaultStyle", 12), "默认（跟随主题）"), "默认（跟随主题）"));
        foreach (var color in WorkspaceLook.Colors)
        {
            var swatch = new Ellipse { Width = 12, Height = 12, Fill = WorkspaceBrushes.For(color.Key) };
            colorBox.Items.Add(Item(color.Key, Labeled(swatch, color.Label), color.Label));
        }
        colorBox.SelectedIndex = WorkspaceLook.Colors.ToList().FindIndex(c => c.Key == workspace.Color) + 1;

        var toolBox = new ComboBox { Header = "默认 AI 工具（在这里新建会话时默认选中）", MinWidth = 240 };
        toolBox.Items.Add(new ComboBoxItem { Tag = null, Content = "跟随全局（没设时用上次在这里用的）" });
        toolBox.Items.Add(new ComboBoxItem { Tag = SessionTool.Claude, Content = "Claude Code" });
        toolBox.Items.Add(new ComboBoxItem { Tag = SessionTool.Agy, Content = "agy" });
        toolBox.SelectedIndex = workspace.PreferredTool switch
        {
            SessionTool.Claude => 1,
            SessionTool.Agy => 2,
            _ => 0,
        };

        var looks = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
        looks.Children.Add(iconBox);
        looks.Children.Add(colorBox);
        var panel = new StackPanel { Spacing = 12, MinWidth = 420 };
        panel.Children.Add(nameBox);
        panel.Children.Add(noteBox);
        panel.Children.Add(looks);
        panel.Children.Add(toolBox);
        panel.Children.Add(new TextBlock { Text = workspace.Path, Style = Ui.Style("TertiaryCaptionStyle"), IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap });

        var dialog = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = "编辑工作区",
            Content = panel,
            PrimaryButtonText = "保存",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
        };
        if (await Ui.ShowDialogAsync(dialog) != ContentDialogResult.Primary)
        {
            return false;
        }
        var store = App.Services.Workspaces;
        if (store?.Get(workspace.Id) is not { } current)
        {
            return false;
        }
        var note = noteBox.Text.Trim();
        store.Upsert(current with
        {
            Name = WorkspaceLook.NameOrFolder(nameBox.Text, current.Path),
            Note = note.Length == 0 ? null : note,
            Icon = (iconBox.SelectedItem as ComboBoxItem)?.Tag as string,
            Color = (colorBox.SelectedItem as ComboBoxItem)?.Tag as string,
            PreferredTool = (toolBox.SelectedItem as ComboBoxItem)?.Tag as SessionTool?,
        });
        return true;
    }

    /// <summary>复合内容的下拉项要单独设名字，读屏和 UI 自动化才认得出。</summary>
    private static ComboBoxItem Item(object? tag, object content, string name)
    {
        var item = new ComboBoxItem { Tag = tag, Content = content };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(item, name);
        return item;
    }

    private static StackPanel Labeled(UIElement lead, string text)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        row.Children.Add(lead);
        row.Children.Add(new TextBlock { Text = text, VerticalAlignment = VerticalAlignment.Center });
        return row;
    }
}
