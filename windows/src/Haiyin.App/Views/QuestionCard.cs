using Haiyin.Core.Transcripts;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>
/// 「AI 询问」卡片（对齐 Mac 端 T211 方案 B）：待答态逐题点选 / 勾选 + 补充说明 + 提交；
/// 已答态柔和显示结果。提交失败在卡片底部红字提示并保留输入。
/// </summary>
internal sealed class QuestionCard : UserControl
{
    private readonly AgentQuestionPrompt _prompt;
    private readonly Func<string, Task>? _submit;
    private readonly Dictionary<int, HashSet<int>> _selections = [];
    private readonly Dictionary<int, string> _customTexts = [];
    private readonly Button? _submitButton;
    private readonly ProgressRing? _ring;
    private readonly TextBlock? _error;

    /// <param name="submit">提交回调（抛异常即失败，消息显示在卡片上）；为 null 表示当前不能在海印里作答。</param>
    /// <param name="unavailableNote">不能作答时显示的说明。</param>
    public QuestionCard(AgentQuestionPrompt prompt, Func<string, Task>? submit, Action? openTerminal, string? unavailableNote)
    {
        _prompt = prompt;
        _submit = submit;
        var resolved = prompt.IsResolved;
        var body = new StackPanel { Spacing = 12 };

        // 顶栏
        var header = new Grid { ColumnSpacing = 8 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.Children.Add(resolved ? Ui.Icon("\uE73E", "SuccessIconStyle", 14) : Ui.Icon("\uE9CE", "CautionIconStyle"));
        var title = Ui.Text(resolved ? "已回答" : $"AI 在询问，等你回答（共 {prompt.Questions.Count} 题）");
        title.FontWeight = FontWeights.SemiBold;
        Grid.SetColumn(title, 1);
        header.Children.Add(title);
        if (!resolved && openTerminal is not null)
        {
            var terminal = Ui.SubtleButton("\uE756", "在终端打开", "在 Windows Terminal 里接上这个会话直接作答", (_, _) => openTerminal());
            Grid.SetColumn(terminal, 2);
            header.Children.Add(terminal);
        }
        body.Children.Add(header);

        for (var q = 0; q < prompt.Questions.Count; q++)
        {
            body.Children.Add(resolved ? ResolvedQuestion(q) : PendingQuestion(q));
        }

        if (resolved)
        {
            body.Children.Add(Ui.Text($"结果：{prompt.AnswerSummary ?? "已完成作答"}", "SecondaryTextStyle"));
        }
        else
        {
            var footer = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
            _submitButton = new Button { Content = "提交回答", Style = Ui.Style("AccentButtonStyle"), IsEnabled = false };
            _submitButton.Click += async (_, _) => await SubmitAsync();
            _ring = new ProgressRing { IsActive = false, Width = 18, Height = 18 };
            footer.Children.Add(_submitButton);
            footer.Children.Add(_ring);
            if (submit is null && unavailableNote is not null)
            {
                footer.Children.Add(new TextBlock { Text = unavailableNote, Style = Ui.Style("TertiaryCaptionStyle"), VerticalAlignment = VerticalAlignment.Center, TextWrapping = TextWrapping.Wrap });
            }
            body.Children.Add(footer);
            _error = new TextBlock { Style = Ui.Style("CriticalTextStyle"), Visibility = Visibility.Collapsed };
            body.Children.Add(_error);
        }

        Content = new Border
        {
            Style = Ui.Style(resolved ? "QuestionResolvedCardStyle" : "QuestionCardStyle"),
            Child = body,
        };
    }

    private StackPanel PendingQuestion(int index)
    {
        var item = _prompt.Questions[index];
        var panel = new StackPanel { Spacing = 6 };
        var head = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var question = Ui.Text($"{index + 1}. {item.Question}");
        question.FontWeight = FontWeights.SemiBold;
        head.Children.Add(question);
        head.Children.Add(new TextBlock { Text = item.IsMultiSelect ? "多选" : "单选", Style = Ui.Style("TertiaryCaptionStyle"), VerticalAlignment = VerticalAlignment.Center });
        panel.Children.Add(head);

        var group = $"q-{Guid.NewGuid():N}";
        for (var o = 0; o < item.Options.Count; o++)
        {
            var option = o;
            var content = new StackPanel { Spacing = 1 };
            var line = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            line.Children.Add(new TextBlock { Text = item.Options[o], TextWrapping = TextWrapping.Wrap });
            if (item.RecommendedIndex == o)
            {
                line.Children.Add(new Border
                {
                    Style = Ui.Style("RecommendedPillStyle"),
                    Child = new TextBlock { Text = "推荐", Style = Ui.Style("RecommendedPillTextStyle") },
                });
            }
            content.Children.Add(line);
            if (item.DescriptionAt(o) is { } description)
            {
                content.Children.Add(Ui.Text(description, "TertiaryCaptionStyle"));
            }

            if (item.IsMultiSelect)
            {
                var check = new CheckBox { Content = content };
                check.Checked += (_, _) => Toggle(index, option, true, multi: true);
                check.Unchecked += (_, _) => Toggle(index, option, false, multi: true);
                panel.Children.Add(check);
            }
            else
            {
                var radio = new RadioButton { Content = content, GroupName = group };
                radio.Checked += (_, _) => Toggle(index, option, true, multi: false);
                panel.Children.Add(radio);
            }
        }

        var custom = new TextBox { PlaceholderText = "自定义 / 补充说明…（可不填）", Margin = new Thickness(0, 2, 0, 0) };
        custom.TextChanged += (_, _) =>
        {
            _customTexts[index] = custom.Text;
            UpdateSubmit();
        };
        panel.Children.Add(custom);
        return panel;
    }

    private StackPanel ResolvedQuestion(int index)
    {
        var item = _prompt.Questions[index];
        var panel = new StackPanel { Spacing = 2 };
        panel.Children.Add(Ui.Text($"{index + 1}. {item.Question}"));
        if (item.Options.Count > 0)
        {
            panel.Children.Add(Ui.Text("选项：" + string.Join(" / ", item.Options), "TertiaryCaptionStyle"));
        }
        return panel;
    }

    private void Toggle(int question, int option, bool on, bool multi)
    {
        if (!_selections.TryGetValue(question, out var set))
        {
            _selections[question] = set = [];
        }
        if (!multi)
        {
            set.Clear();
        }
        if (on)
        {
            set.Add(option);
        }
        else
        {
            set.Remove(option);
        }
        UpdateSubmit();
    }

    private string FormattedReply => AgentQuestionFormatter.Format(
        _prompt,
        _selections.ToDictionary(p => p.Key, p => (IReadOnlySet<int>)p.Value),
        _customTexts);

    private void UpdateSubmit()
    {
        if (_submitButton is not null)
        {
            _submitButton.IsEnabled = _submit is not null && FormattedReply.Length > 0 && _ring?.IsActive != true;
        }
    }

    private async Task SubmitAsync()
    {
        if (_submit is null || _submitButton is null || _ring is null || _error is null)
        {
            return;
        }
        var reply = FormattedReply;
        if (reply.Length == 0)
        {
            return;
        }
        _ring.IsActive = true;
        _submitButton.IsEnabled = false;
        _error.Visibility = Visibility.Collapsed;
        try
        {
            await _submit(reply);
            _submitButton.Content = "已提交";
        }
#pragma warning disable CA1031 // 提交失败只在卡片上提示，保留用户输入
        catch (Exception ex)
#pragma warning restore CA1031
        {
            _error.Text = ex.Message;
            _error.Visibility = Visibility.Visible;
            _submitButton.IsEnabled = true;
        }
        finally
        {
            _ring.IsActive = false;
        }
    }
}
