using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;

namespace PurePaste.Views;

public sealed class HighlightedTextBlock : TextBlock
{
    public static readonly DependencyProperty ValueProperty = DependencyProperty.Register(nameof(Value), typeof(string), typeof(HighlightedTextBlock), new PropertyMetadata(string.Empty, Changed));
    public static readonly DependencyProperty HighlightProperty = DependencyProperty.Register(nameof(Highlight), typeof(string), typeof(HighlightedTextBlock), new PropertyMetadata(string.Empty, Changed));

    public string Value { get => (string)GetValue(ValueProperty); set => SetValue(ValueProperty, value); }
    public string Highlight { get => (string)GetValue(HighlightProperty); set => SetValue(HighlightProperty, value); }

    private static void Changed(DependencyObject dependency, DependencyPropertyChangedEventArgs args) => ((HighlightedTextBlock)dependency).Rebuild();

    private void Rebuild()
    {
        Inlines.Clear();
        var value = Value ?? string.Empty;
        var query = Highlight?.Trim();
        if (string.IsNullOrEmpty(query)) { Inlines.Add(new Run(value)); return; }
        var cursor = 0;
        while (cursor < value.Length)
        {
            var found = value.IndexOf(query, cursor, StringComparison.CurrentCultureIgnoreCase);
            if (found < 0) { Inlines.Add(new Run(value[cursor..])); break; }
            if (found > cursor) Inlines.Add(new Run(value[cursor..found]));
            Inlines.Add(new Run(value.Substring(found, query.Length)) { Background = Brushes.Gold, Foreground = Brushes.Black, FontWeight = FontWeights.SemiBold });
            cursor = found + query.Length;
        }
    }
}
