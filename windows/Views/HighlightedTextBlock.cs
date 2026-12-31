using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;

namespace PurePaste.Views;

/// <summary>支持多词不区分大小写柔和黄底高亮与按住 Ctrl 链接态着色的文本控件（对齐 macOS SearchHighlightedText）。</summary>
public sealed class HighlightedTextBlock : TextBlock
{
    private static readonly Brush SoftHighlightBg = UiHelpers.FrozenBrush(Color.FromArgb(0x6B, 0xFF, 0xE1, 0x35));
    private static readonly Brush ActiveLinkBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x00, 0x7A, 0xFF));

    public static readonly DependencyProperty ValueProperty =
        DependencyProperty.Register(nameof(Value), typeof(string), typeof(HighlightedTextBlock), new PropertyMetadata(string.Empty, Changed));

    public static readonly DependencyProperty HighlightProperty =
        DependencyProperty.Register(nameof(Highlight), typeof(string), typeof(HighlightedTextBlock), new PropertyMetadata(string.Empty, Changed));

    public static readonly DependencyProperty IsLinkActiveProperty =
        DependencyProperty.Register(nameof(IsLinkActive), typeof(bool), typeof(HighlightedTextBlock), new PropertyMetadata(false, Changed));

    public string Value { get => (string)GetValue(ValueProperty); set => SetValue(ValueProperty, value); }
    public string Highlight { get => (string)GetValue(HighlightProperty); set => SetValue(HighlightProperty, value); }
    public bool IsLinkActive { get => (bool)GetValue(IsLinkActiveProperty); set => SetValue(IsLinkActiveProperty, value); }

    private bool _usingInlines;

    private static void Changed(DependencyObject dependency, DependencyPropertyChangedEventArgs args) =>
        ((HighlightedTextBlock)dependency).Rebuild();

    private void Rebuild()
    {
        var value = Value ?? string.Empty;
        var linkActive = IsLinkActive;
        var hasHighlight = !string.IsNullOrWhiteSpace(Highlight);

        // 常规无搜索且非链接态直走 WPF TextBlock 快速文本路径，避免构造 Inlines 与 Run
        if (!hasHighlight && !linkActive)
        {
            if (_usingInlines)
            {
                Inlines.Clear();
                _usingInlines = false;
            }
            if (!string.Equals(Text, value, StringComparison.Ordinal))
                Text = value;
            return;
        }

        _usingInlines = true;
        Inlines.Clear();
        if (value.Length == 0) return;

        var tokens = hasHighlight
            ? Highlight.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            : [];

        if (tokens.Length == 0)
        {
            Inlines.Add(CreateRun(value, highlighted: false, linkActive: linkActive));
            return;
        }

        // 标记所有命中的字符区间，合并重叠片段后一次性构建 Run，避免多关键词互相覆盖
        var marks = new bool[value.Length];
        foreach (var token in tokens)
        {
            var cursor = 0;
            while (cursor < value.Length)
            {
                var found = value.IndexOf(token, cursor, StringComparison.CurrentCultureIgnoreCase);
                if (found < 0) break;
                var end = Math.Min(value.Length, found + token.Length);
                for (var i = found; i < end; i++) marks[i] = true;
                cursor = found + token.Length;
            }
        }

        var pos = 0;
        while (pos < value.Length)
        {
            var flag = marks[pos];
            var next = pos + 1;
            while (next < value.Length && marks[next] == flag) next++;
            Inlines.Add(CreateRun(value[pos..next], highlighted: flag, linkActive: linkActive));
            pos = next;
        }
    }

    private static Run CreateRun(string text, bool highlighted, bool linkActive)
    {
        var run = new Run(text);
        if (highlighted) run.Background = SoftHighlightBg;
        if (linkActive)
        {
            run.Foreground = ActiveLinkBrush;
            run.TextDecorations = System.Windows.TextDecorations.Underline;
        }
        return run;
    }
}
