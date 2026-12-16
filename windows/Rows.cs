// Row views — GroupHeaderView, SessionRowView and ChildRowView in main.swift.
// A manual visual tree updated in place each tick, not bindings: the work per
// row is a few strings and one brush, and the pulse is per-tick imperative.
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;

namespace CcGlance;

internal static class RowText
{
    public static string Elapsed(double? start, double now)
    {
        if (start is not double s) return "";
        var sec = Math.Max(0, (int)(now - s));
        return sec >= 60 ? $"{sec / 60}m {sec % 60}s" : $"{sec}s";
    }

    public static string Title(SessionState s, double now)
    {
        if (s.HasTitle) return s.Title!;
        if (s.CreatedAt is double created && now - created < 30) return "New session…";
        // The thread's opening message names the row once the hook has seen it
        if (s.ProjectThread != null) return "Project thread";
        return "Session " + s.SessionId[..Math.Min(8, s.SessionId.Length)];
    }

    public static TextBlock Label(FontFamily family, double size, FontWeight weight, Brush color)
    {
        var block = new TextBlock
        {
            FontFamily = family,
            FontSize = size,
            FontWeight = weight,
            Foreground = color,
            VerticalAlignment = VerticalAlignment.Center,
            Focusable = false,
        };
        TextOptions.SetTextFormattingMode(block, TextFormattingMode.Display);
        return block;
    }

    public static TextBlock Glyph(Brush color)
    {
        var block = Label(Theme.MonoFont, 13, FontWeights.Normal, color);
        block.Width = 16;
        block.TextAlignment = TextAlignment.Center;
        return block;
    }

    public static TextBlock TimeLabel(Brush color)
    {
        var block = Label(Theme.UiFont, 11, FontWeights.Medium, color);
        block.TextAlignment = TextAlignment.Right;
        // Mirrors monospacedDigitSystemFont so the counter doesn't jitter
        block.SetValue(System.Windows.Documents.Typography.NumeralAlignmentProperty, FontNumeralAlignment.Tabular);
        return block;
    }

    // Scheduled prompts count down to the fire instead of up from the start
    public static string Countdown(double fireAt, double now)
    {
        // Clamped: a corrupt fireAt must not overflow the int conversion
        var rem = (int)Math.Min(Math.Max(fireAt - now, -1), 1e9);
        if (rem <= 0) return "due";
        if (rem >= 86400) return $"in {rem / 86400}d {rem % 86400 / 3600}h";
        if (rem >= 3600) return $"in {rem / 3600}h {rem % 3600 / 60}m";
        if (rem >= 60) return $"in {rem / 60}m {rem % 60}s";
        return $"in {rem}s";
    }

    public static Rectangle Separator()
    {
        return new Rectangle
        {
            Height = 1,
            Fill = Theme.Separator,
            VerticalAlignment = VerticalAlignment.Bottom,
            Margin = new Thickness(4, 0, 4, 0),
            IsHitTestVisible = false,
        };
    }
}

internal sealed class GroupHeaderRow : Grid
{
    public const double RowHeight = 24;
    private readonly TextBlock _label;

    public GroupHeaderRow(string name)
    {
        Height = RowHeight;
        _label = RowText.Label(Theme.UiFont, 10, FontWeights.SemiBold, Theme.SecondaryLabel);
        _label.TextTrimming = TextTrimming.CharacterEllipsis;
        // Bottom-aligned so the space above doubles as the inter-group gap
        _label.VerticalAlignment = VerticalAlignment.Bottom;
        _label.Margin = new Thickness(10, 0, 10, 4);
        _label.Text = name;
        Children.Add(_label);
    }
}

internal sealed class SessionRow : Grid
{
    public const double RowHeight = 28;
    // Horizontal step per nesting level; matches ChildRow's tree glyph + spark
    // offset so the columns line up
    public const double IndentStep = 20;
    public const int MaxDepth = 3;

    private readonly TextBlock _tree;
    private int _depth;
    private readonly Rectangle _highlight;
    private readonly SolidColorBrush _pulse = new(Colors.Transparent);
    private readonly TextBlock _glyph;
    private readonly TextBlock _title;
    private readonly TextBlock _planBadge;
    private readonly TextBlock _modeBadge;
    private readonly TextBlock _right;
    private readonly Rectangle _separator;

    private string? _modeRaw;
    private bool _planShown;
    private bool _glyphIsFa;

    public SessionRow()
    {
        Height = RowHeight;
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        _highlight = new Rectangle { RadiusX = 4, RadiusY = 4, Fill = _pulse, IsHitTestVisible = false };
        SetColumnSpan(_highlight, 5);
        Children.Add(_highlight);

        // Shown on sub-session rows only; sits in the indent left of the glyph
        _tree = RowText.Glyph(Theme.TertiaryLabel);
        _tree.Text = "└";
        _tree.HorizontalAlignment = HorizontalAlignment.Left;
        _tree.Margin = new Thickness(8, 0, 0, 0);
        _tree.Visibility = Visibility.Collapsed;
        SetColumn(_tree, 0);
        Children.Add(_tree);

        _glyph = RowText.Glyph(Theme.Idle);
        _glyph.HorizontalAlignment = HorizontalAlignment.Left;
        _glyph.Margin = new Thickness(8, 0, 0, 0);
        SetColumn(_glyph, 0);
        Children.Add(_glyph);

        _title = RowText.Label(Theme.UiFont, 12, FontWeights.SemiBold, Theme.Label);
        _title.TextTrimming = TextTrimming.CharacterEllipsis;
        _title.Margin = new Thickness(8, 0, 8, 0);
        SetColumn(_title, 1);
        Children.Add(_title);

        _planBadge = RowText.Label(Theme.FaFont, 11, FontWeights.Bold, Theme.PrOpen);
        _planBadge.Visibility = Visibility.Collapsed;
        SetColumn(_planBadge, 2);
        Children.Add(_planBadge);

        _modeBadge = RowText.Label(Theme.UiFont, 9, FontWeights.Bold, Theme.Idle);
        _modeBadge.Visibility = Visibility.Collapsed;
        SetColumn(_modeBadge, 3);
        Children.Add(_modeBadge);

        _right = RowText.TimeLabel(Theme.Label);
        _right.MinWidth = 54;
        _right.Margin = new Thickness(0, 0, 12, 0);
        SetColumn(_right, 4);
        Children.Add(_right);

        _separator = RowText.Separator();
        SetColumnSpan(_separator, 5);
        Children.Add(_separator);
    }

    public bool ShowSeparator
    {
        set => _separator.Visibility = value ? Visibility.Visible : Visibility.Collapsed;
    }

    // 0 for a top-level session, 1+ for one started from the session above
    // it in Claude Desktop
    public int Depth
    {
        set
        {
            var level = Math.Clamp(value, 0, MaxDepth);
            if (level == _depth) return;
            _depth = level;
            _glyph.Margin = new Thickness(8 + level * IndentStep, 0, 0, 0);
            _tree.Margin = new Thickness(8 + Math.Max(level - 1, 0) * IndentStep, 0, 0, 0);
            _tree.Visibility = level == 0 ? Visibility.Collapsed : Visibility.Visible;
        }
    }

    public void Update(SessionState s, int sparkIndex, double now)
    {
        var prefs = Settings.Current;
        var title = RowText.Title(s, now);
        if (_title.Text != title) _title.Text = title;

        // Mode badge
        var (modeText, modeColor) = ModeBadge(prefs.HideModeBadge ? null : s.PermissionMode);
        if (s.PermissionMode != _modeRaw || (modeText.Length > 0) != (_modeBadge.Visibility == Visibility.Visible))
        {
            _modeRaw = s.PermissionMode;
            _modeBadge.Text = modeText;
            _modeBadge.Foreground = modeColor;
            _modeBadge.ToolTip = modeText.Length > 0 ? $"Permission mode: {s.PermissionMode}" : null;
            _modeBadge.Visibility = modeText.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            _modeBadge.Margin = new Thickness(0, 0, modeText.Length > 0 ? 6 : 0, 0);
        }

        // Plan-approved check
        var showPlan = s.PlanApprovedAt != null && !prefs.HidePlanBadge;
        if (showPlan != _planShown)
        {
            _planShown = showPlan;
            _planBadge.Text = Theme.FaCheck;
            _planBadge.ToolTip = "Plan approved";
            _planBadge.Visibility = showPlan ? Visibility.Visible : Visibility.Collapsed;
            _planBadge.Margin = new Thickness(0, 0, showPlan ? 6 : 0, 0);
        }

        switch (s.Status)
        {
            case "thinking":
            case "tool":
                SetGlyph(Theme.SparkFrames[sparkIndex % Theme.SparkFrames.Length], Theme.Orange, false, null);
                var elapsed = prefs.HideElapsedTime ? "" : RowText.Elapsed(s.TurnStartedAt, now);
                _right.Text = elapsed.Length > 0
                    ? elapsed
                    : (s.Status == "thinking" ? "Thinking…" : s.Tool ?? "Using tool");
                _right.Foreground = Theme.Label;
                _pulse.Color = Colors.Transparent;
                break;

            case "permission":
                SetGlyph(Theme.FaHand, Theme.Yellow, true, "Waiting for permission");
                _right.Text = prefs.HideElapsedTime
                    ? ""
                    : RowText.Elapsed(s.WaitStartedAt ?? s.TurnStartedAt, now);
                _right.Foreground = Theme.Label;
                var alpha = 0.10 + 0.10 * (0.5 + 0.5 * Math.Sin(now * 4));
                var c = Theme.Yellow.Color;
                _pulse.Color = Color.FromArgb((byte)Math.Round(alpha * 255), c.R, c.G, c.B);
                break;

            default:
                var pr = PrGlyph(s);
                if (pr is var (glyph, color, tooltip) && glyph != null)
                    SetGlyph(glyph, color!, true, tooltip);
                else
                    SetGlyph("●", Theme.Idle, false, null);
                _right.Text = "Idle";
                _right.Foreground = Theme.TertiaryLabel;
                _pulse.Color = Colors.Transparent;
                break;
        }
    }

    private void SetGlyph(string text, Brush color, bool fa, string? tooltip)
    {
        if (fa != _glyphIsFa)
        {
            _glyphIsFa = fa;
            _glyph.FontFamily = fa ? Theme.FaFont : Theme.MonoFont;
            _glyph.FontSize = fa ? 11 : 13;
        }
        if (_glyph.Text != text) _glyph.Text = text;
        if (!ReferenceEquals(_glyph.Foreground, color)) _glyph.Foreground = color;
        if (!Equals(_glyph.ToolTip, tooltip)) _glyph.ToolTip = tooltip;
    }

    private static (string, Brush) ModeBadge(string? mode) => mode switch
    {
        null or "default" => ("", Brushes.Transparent),
        "plan" => ("PLAN", Theme.ModePlan),
        "acceptEdits" => ("ACCEPT", Theme.PrOpen),
        "auto" => ("AUTO", Theme.Yellow),
        "dontAsk" => ("NO ASK", Theme.Orange),
        "bypassPermissions" => ("BYPASS", Theme.PrClosed),
        _ => (mode.ToUpperInvariant()[..Math.Min(8, mode.Length)], Theme.Idle),
    };

    // PR indicator for idle rows; null glyph means plain dot
    private static (string? glyph, Brush? color, string? tooltip) PrGlyph(SessionState s)
    {
        var pr = s.Pr;
        if (pr?.State == null) return (null, null, null);
        if (pr.Url != null && s.PrDismissed != null && s.PrDismissed.Contains(pr.Url)) return (null, null, null);
        (string glyph, Brush color, string label) = pr.State switch
        {
            "OPEN" when pr.Mergeable == "CONFLICTING" => (Theme.FaPullRequest, Theme.Orange, "conflict"),
            "OPEN" when pr.IsDraft == true => (Theme.FaPullRequest, Theme.PrDraft, "draft"),
            "OPEN" => (Theme.FaPullRequest, Theme.PrOpen, "open"),
            "MERGED" => (Theme.FaMerge, Theme.PrMerged, "merged"),
            "CLOSED" => (Theme.FaPullRequest, Theme.PrClosed, "closed"),
            _ => ("", Theme.Idle, ""),
        };
        if (glyph.Length == 0) return (null, null, null);
        var tooltip = pr.Number is int n ? $"PR #{n} · {label}" : $"PR · {label}";
        return (glyph, color, tooltip);
    }
}

// FireAt is set for scheduled prompts (cron rows) only
internal readonly record struct ChildItem(string Label, double? StartedAt, double? FireAt = null, bool Recurring = false)
{
    private static string Name(string? text, string fallback) => string.IsNullOrEmpty(text) ? fallback : text;

    public static int Count(SessionState s) =>
        Settings.Current.HideBackgroundTasks ? 0 : (s.Agents?.Count ?? 0) + (s.Tasks?.Count ?? 0);

    // Agents first, then background commands, as the hook orders them
    public static List<ChildItem> All(SessionState s)
    {
        var items = new List<ChildItem>();
        if (Settings.Current.HideBackgroundTasks) return items;
        if (s.Agents != null)
            foreach (var a in s.Agents)
                items.Add(new ChildItem(Name(a.Description, Name(a.Type, "agent")), a.StartedAt));
        if (s.Tasks != null)
            foreach (var t in s.Tasks)
            {
                var cron = t.Kind == "cron";
                var fallback = t.Kind == "monitor" ? "monitor" : cron ? "scheduled" : "command";
                items.Add(new ChildItem(Name(t.Description, fallback), t.StartedAt,
                    cron ? t.FireAt : null, cron && t.Recurring == true));
            }
        return items;
    }
}

internal sealed class ChildRow : Grid
{
    public const double RowHeight = 24;

    private readonly TextBlock _tree;
    private int _depth;
    private readonly TextBlock _spark;
    private readonly TextBlock _desc;
    private readonly TextBlock _time;
    private readonly Rectangle _separator;

    public ChildRow()
    {
        Height = RowHeight;
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        _tree = RowText.Glyph(Theme.TertiaryLabel);
        _tree.Text = "└";
        _tree.Margin = new Thickness(8, 0, 0, 0);
        SetColumn(_tree, 0);
        Children.Add(_tree);

        _spark = RowText.Glyph(Theme.Orange);
        _spark.Margin = new Thickness(4, 0, 0, 0);
        SetColumn(_spark, 1);
        Children.Add(_spark);

        _desc = RowText.Label(Theme.UiFont, 12, FontWeights.Normal, Theme.SecondaryLabel);
        _desc.TextTrimming = TextTrimming.CharacterEllipsis;
        _desc.Margin = new Thickness(5, 0, 8, 0);
        SetColumn(_desc, 2);
        Children.Add(_desc);

        _time = RowText.TimeLabel(Theme.SecondaryLabel);
        _time.Margin = new Thickness(0, 0, 12, 0);
        SetColumn(_time, 3);
        Children.Add(_time);

        _separator = RowText.Separator();
        _separator.Visibility = Visibility.Collapsed;
        SetColumnSpan(_separator, 4);
        Children.Add(_separator);
    }

    public bool ShowSeparator
    {
        set => _separator.Visibility = value ? Visibility.Visible : Visibility.Collapsed;
    }

    // Nesting level of the owning session row (SessionRow.Depth)
    public int Depth
    {
        set
        {
            var level = Math.Clamp(value, 0, SessionRow.MaxDepth);
            if (level == _depth) return;
            _depth = level;
            _tree.Margin = new Thickness(8 + level * SessionRow.IndentStep, 0, 0, 0);
        }
    }

    public void Update(ChildItem item, int sparkIndex, double now)
    {
        // A scheduled prompt is waiting, not working: a still glyph instead of
        // the spinner, and a countdown that stays visible with elapsed time hidden
        var spark = item.FireAt != null
            ? (item.Recurring ? "↻" : "◷")
            : Theme.SparkFrames[sparkIndex % Theme.SparkFrames.Length];
        if (_spark.Text != spark) _spark.Text = spark;
        if (_desc.Text != item.Label) _desc.Text = item.Label;
        var time = item.FireAt is double fire ? RowText.Countdown(fire, now)
            : Settings.Current.HideElapsedTime ? "" : RowText.Elapsed(item.StartedAt, now);
        if (_time.Text != time) _time.Text = time;
    }
}

// Sub-sessions nested under the session that started them — SessionTree in main.swift
internal readonly record struct SessionEntry(SessionState Session, int Depth);

internal static class SessionTree
{
    // Project groups in display order. A session started from another one in
    // Claude Desktop follows its parent (and joins the parent's group even when
    // its worktree resolves to another project); one whose parent isn't on the
    // panel stays a top-level row. `sessions` keeps its order among siblings.
    public static List<(string Name, List<SessionEntry> Entries)> Groups(List<SessionState> sessions)
    {
        var ids = sessions.Select(s => s.SessionId).ToHashSet();
        var children = new Dictionary<string, List<SessionState>>();
        var roots = new List<SessionState>();
        foreach (var s in sessions)
        {
            if (s.ParentSessionId is string parent && parent != s.SessionId && ids.Contains(parent))
            {
                if (!children.TryGetValue(parent, out var list)) children[parent] = list = new List<SessionState>();
                list.Add(s);
            }
            else
            {
                roots.Add(s);
            }
        }
        var visited = new HashSet<string>();
        void Flatten(SessionState s, int depth, List<SessionEntry> into)
        {
            if (!visited.Add(s.SessionId)) return;
            into.Add(new SessionEntry(s, depth));
            if (children.TryGetValue(s.SessionId, out var list))
                foreach (var child in list) Flatten(child, depth + 1, into);
        }
        var trees = new List<(SessionState Root, List<SessionEntry> Entries)>();
        foreach (var root in roots)
        {
            var entries = new List<SessionEntry>();
            Flatten(root, 0, entries);
            trees.Add((root, entries));
        }
        // A parent cycle has no root to reach it from: start a tree at its
        // first member rather than dropping them
        foreach (var s in sessions)
        {
            if (visited.Contains(s.SessionId)) continue;
            var entries = new List<SessionEntry>();
            Flatten(s, 0, entries);
            trees.Add((s, entries));
        }
        return trees
            .GroupBy(t => t.Root.Project ?? "—")
            .Select(g => (Name: g.Key, Entries: g.SelectMany(t => t.Entries).ToList()))
            .OrderBy(g => g.Name.ToLowerInvariant(), StringComparer.Ordinal)
            .ToList();
    }
}
