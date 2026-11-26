using System;
using System.Collections.Generic;
using System.Globalization;
using System.Windows;
using System.Windows.Media;

namespace SSHMon.App.Controls;

/// <summary>
/// A timestamped metric sample used by <see cref="SparklineChart"/> to plot true time-proportional
/// history graphs with accurate disconnect gaps.
/// </summary>
public readonly record struct TimedMetricPoint(DateTimeOffset Timestamp, double? Value);

/// <summary>
/// High-performance WPF vector sparkline supporting single or dual series (e.g. TX/RX or CPU/Memory)
/// in either fixed-slot mode (60s live ring) or timestamped history mode with genuine gap preservation
/// (null values or timestamp gaps break the stroke instead of interpolating to zero).
/// </summary>
public sealed class SparklineChart : FrameworkElement
{
    private static readonly SolidColorBrush DefaultPrimaryBrush = CreateFrozenBrush(Color.FromRgb(0x7D, 0xE3, 0xAD));
    private static readonly SolidColorBrush DefaultSecondaryBrush = CreateFrozenBrush(Color.FromRgb(0x75, 0xB5, 0xF0));
    private static readonly SolidColorBrush DefaultGridBrush = CreateFrozenBrush(Color.FromArgb(0x22, 0x9A, 0xA5, 0xB4));
    private static readonly SolidColorBrush DefaultAxisTextBrush = CreateFrozenBrush(Color.FromRgb(0x6E, 0x7B, 0x8B));
    private static readonly Typeface AxisTypeface = new(new FontFamily("Segoe UI Variable Text, Segoe UI"), FontStyles.Normal, FontWeights.Normal, FontStretches.Normal);

    public static readonly DependencyProperty PrimaryValuesProperty =
        DependencyProperty.Register(nameof(PrimaryValues), typeof(IReadOnlyList<double?>), typeof(SparklineChart),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty SecondaryValuesProperty =
        DependencyProperty.Register(nameof(SecondaryValues), typeof(IReadOnlyList<double?>), typeof(SparklineChart),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty PrimaryTimedValuesProperty =
        DependencyProperty.Register(nameof(PrimaryTimedValues), typeof(IReadOnlyList<TimedMetricPoint>), typeof(SparklineChart),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty SecondaryTimedValuesProperty =
        DependencyProperty.Register(nameof(SecondaryTimedValues), typeof(IReadOnlyList<TimedMetricPoint>), typeof(SparklineChart),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty WindowStartProperty =
        DependencyProperty.Register(nameof(WindowStart), typeof(DateTimeOffset?), typeof(SparklineChart),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty WindowEndProperty =
        DependencyProperty.Register(nameof(WindowEnd), typeof(DateTimeOffset?), typeof(SparklineChart),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty PrimaryBrushProperty =
        DependencyProperty.Register(nameof(PrimaryBrush), typeof(Brush), typeof(SparklineChart),
            new FrameworkPropertyMetadata(DefaultPrimaryBrush, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty SecondaryBrushProperty =
        DependencyProperty.Register(nameof(SecondaryBrush), typeof(Brush), typeof(SparklineChart),
            new FrameworkPropertyMetadata(DefaultSecondaryBrush, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty GridBrushProperty =
        DependencyProperty.Register(nameof(GridBrush), typeof(Brush), typeof(SparklineChart),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty FixedMaximumProperty =
        DependencyProperty.Register(nameof(FixedMaximum), typeof(double?), typeof(SparklineChart),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty FillPrimaryProperty =
        DependencyProperty.Register(nameof(FillPrimary), typeof(bool), typeof(SparklineChart),
            new FrameworkPropertyMetadata(true, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty ShowReferenceGridProperty =
        DependencyProperty.Register(nameof(ShowReferenceGrid), typeof(bool), typeof(SparklineChart),
            new FrameworkPropertyMetadata(false, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty ShowAxisLabelsProperty =
        DependencyProperty.Register(nameof(ShowAxisLabels), typeof(bool), typeof(SparklineChart),
            new FrameworkPropertyMetadata(false, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty GapThresholdSecondsProperty =
        DependencyProperty.Register(nameof(GapThresholdSeconds), typeof(double), typeof(SparklineChart),
            new FrameworkPropertyMetadata(45.0, FrameworkPropertyMetadataOptions.AffectsRender));

    private readonly List<Point> _segmentScratch = new(64);

    private Brush? _cachedGridBrush;
    private Color? _cachedGridColor;
    private Pen? _cachedGridPen;

    private Brush? _cachedPrimaryBrush;
    private Color? _cachedPrimaryColor;
    private Pen? _cachedPrimaryPen;
    private LinearGradientBrush? _cachedPrimaryFill;

    private Brush? _cachedSecondaryBrush;
    private Color? _cachedSecondaryColor;
    private Pen? _cachedSecondaryPen;

    public IReadOnlyList<double?>? PrimaryValues
    {
        get => (IReadOnlyList<double?>?)GetValue(PrimaryValuesProperty);
        set => SetValue(PrimaryValuesProperty, value);
    }

    public IReadOnlyList<double?>? SecondaryValues
    {
        get => (IReadOnlyList<double?>?)GetValue(SecondaryValuesProperty);
        set => SetValue(SecondaryValuesProperty, value);
    }

    public IReadOnlyList<TimedMetricPoint>? PrimaryTimedValues
    {
        get => (IReadOnlyList<TimedMetricPoint>?)GetValue(PrimaryTimedValuesProperty);
        set => SetValue(PrimaryTimedValuesProperty, value);
    }

    public IReadOnlyList<TimedMetricPoint>? SecondaryTimedValues
    {
        get => (IReadOnlyList<TimedMetricPoint>?)GetValue(SecondaryTimedValuesProperty);
        set => SetValue(SecondaryTimedValuesProperty, value);
    }

    public DateTimeOffset? WindowStart
    {
        get => (DateTimeOffset?)GetValue(WindowStartProperty);
        set => SetValue(WindowStartProperty, value);
    }

    public DateTimeOffset? WindowEnd
    {
        get => (DateTimeOffset?)GetValue(WindowEndProperty);
        set => SetValue(WindowEndProperty, value);
    }

    public Brush PrimaryBrush
    {
        get => (Brush)GetValue(PrimaryBrushProperty);
        set => SetValue(PrimaryBrushProperty, value);
    }

    public Brush SecondaryBrush
    {
        get => (Brush)GetValue(SecondaryBrushProperty);
        set => SetValue(SecondaryBrushProperty, value);
    }

    public Brush? GridBrush
    {
        get => (Brush?)GetValue(GridBrushProperty);
        set => SetValue(GridBrushProperty, value);
    }

    public double? FixedMaximum
    {
        get => (double?)GetValue(FixedMaximumProperty);
        set => SetValue(FixedMaximumProperty, value);
    }

    public bool FillPrimary
    {
        get => (bool)GetValue(FillPrimaryProperty);
        set => SetValue(FillPrimaryProperty, value);
    }

    public bool ShowReferenceGrid
    {
        get => (bool)GetValue(ShowReferenceGridProperty);
        set => SetValue(ShowReferenceGridProperty, value);
    }

    public bool ShowAxisLabels
    {
        get => (bool)GetValue(ShowAxisLabelsProperty);
        set => SetValue(ShowAxisLabelsProperty, value);
    }

    public double GapThresholdSeconds
    {
        get => (double)GetValue(GapThresholdSecondsProperty);
        set => SetValue(GapThresholdSecondsProperty, value);
    }

    protected override void OnRender(DrawingContext dc)
    {
        base.OnRender(dc);
        double w = ActualWidth;
        double h = ActualHeight;
        if (w <= 2 || h <= 2) return;

        bool hasTimedPrimary = PrimaryTimedValues is { Count: > 0 };
        bool hasTimedSecondary = SecondaryTimedValues is { Count: > 0 };
        bool useTimed = hasTimedPrimary || hasTimedSecondary;

        bool hasTimeWindow = TryResolveTimeWindow(useTimed, out var winStart, out var winEnd);
        bool drawBottomTimeAxis = ShowAxisLabels && hasTimeWindow && h >= 44;

        double plotLeft = 1.0;
        double plotRight = Math.Max(plotLeft + 1.0, w - 1.0);
        double plotTop = 2.0;
        double plotBottom = drawBottomTimeAxis ? h - 13.0 : h - 2.0;
        if (plotBottom <= plotTop + 1.0)
        {
            plotBottom = h - 1.0;
        }

        double plotHeight = Math.Max(1.0, plotBottom - plotTop);

        // Pixel-snapped reference gridlines (0% / 50% / 100%)
        var gridPen = GetOrCreateGridPen();
        if (ShowReferenceGrid)
        {
            double topY = Math.Floor(plotTop) + 0.5;
            double midY = Math.Floor(plotTop + plotHeight / 2.0) + 0.5;
            dc.DrawLine(gridPen, new Point(0, topY), new Point(w, topY));
            dc.DrawLine(gridPen, new Point(0, midY), new Point(w, midY));
        }

        double baseY = Math.Floor(plotBottom) + 0.5;
        dc.DrawLine(gridPen, new Point(0, baseY), new Point(w, baseY));

        double maxVal = ComputeScaleMaximum(useTimed);

        if (useTimed)
        {
            if (hasTimedPrimary && PrimaryTimedValues is not null)
            {
                var primaryBrush = PrimaryBrush ?? DefaultPrimaryBrush;
                var pen = GetOrCreatePrimaryPen(primaryBrush, out var fillBrush);
                bool fill = FillPrimary && !hasTimedSecondary;
                DrawTimedSeries(dc, PrimaryTimedValues, winStart, winEnd, primaryBrush, pen, fill ? fillBrush : null,
                    plotLeft, plotRight, plotTop, plotBottom, maxVal);
            }

            if (hasTimedSecondary && SecondaryTimedValues is not null)
            {
                var secondaryBrush = SecondaryBrush ?? DefaultSecondaryBrush;
                var pen = GetOrCreateSecondaryPen(secondaryBrush);
                DrawTimedSeries(dc, SecondaryTimedValues, winStart, winEnd, secondaryBrush, pen, null,
                    plotLeft, plotRight, plotTop, plotBottom, maxVal);
            }
        }
        else
        {
            bool hasSecondary = SecondaryValues is { Count: > 0 };
            if (PrimaryValues is { Count: > 0 })
            {
                var primaryBrush = PrimaryBrush ?? DefaultPrimaryBrush;
                var pen = GetOrCreatePrimaryPen(primaryBrush, out var fillBrush);
                bool fill = FillPrimary && !hasSecondary;
                DrawSlotSeries(dc, PrimaryValues, primaryBrush, pen, fill ? fillBrush : null,
                    plotLeft, plotRight, plotTop, plotBottom, maxVal);
            }

            if (hasSecondary && SecondaryValues is not null)
            {
                var secondaryBrush = SecondaryBrush ?? DefaultSecondaryBrush;
                var pen = GetOrCreateSecondaryPen(secondaryBrush);
                DrawSlotSeries(dc, SecondaryValues, secondaryBrush, pen, null,
                    plotLeft, plotRight, plotTop, plotBottom, maxVal);
            }
        }

        if (ShowAxisLabels)
        {
            DrawAxisLabelsOverlay(dc, w, h, plotTop, plotBottom, maxVal, drawBottomTimeAxis, winStart, winEnd);
        }
    }

    private bool TryResolveTimeWindow(bool useTimed, out DateTimeOffset start, out DateTimeOffset end)
    {
        if (WindowStart.HasValue && WindowEnd.HasValue && WindowEnd.Value > WindowStart.Value)
        {
            start = WindowStart.Value;
            end = WindowEnd.Value;
            return true;
        }

        if (!useTimed)
        {
            start = default;
            end = default;
            return false;
        }

        DateTimeOffset? minTs = null;
        DateTimeOffset? maxTs = null;

        ScanTimeBounds(PrimaryTimedValues, ref minTs, ref maxTs);
        ScanTimeBounds(SecondaryTimedValues, ref minTs, ref maxTs);

        if (minTs.HasValue && maxTs.HasValue)
        {
            start = minTs.Value;
            end = maxTs.Value > minTs.Value ? maxTs.Value : minTs.Value.AddSeconds(1);
            return true;
        }

        start = default;
        end = default;
        return false;
    }

    private static void ScanTimeBounds(IReadOnlyList<TimedMetricPoint>? points, ref DateTimeOffset? minTs, ref DateTimeOffset? maxTs)
    {
        if (points is null) return;
        for (int i = 0; i < points.Count; i++)
        {
            var ts = points[i].Timestamp;
            if (!minTs.HasValue || ts < minTs.Value) minTs = ts;
            if (!maxTs.HasValue || ts > maxTs.Value) maxTs = ts;
        }
    }

    private double ComputeScaleMaximum(bool useTimed)
    {
        if (FixedMaximum.HasValue && FixedMaximum.Value > 0)
            return FixedMaximum.Value;

        double peak = 0;
        if (useTimed)
        {
            if (PrimaryTimedValues is not null)
            {
                for (int i = 0; i < PrimaryTimedValues.Count; i++)
                {
                    var v = PrimaryTimedValues[i].Value;
                    if (v.HasValue && double.IsFinite(v.Value) && v.Value > peak) peak = v.Value;
                }
            }

            if (SecondaryTimedValues is not null)
            {
                for (int i = 0; i < SecondaryTimedValues.Count; i++)
                {
                    var v = SecondaryTimedValues[i].Value;
                    if (v.HasValue && double.IsFinite(v.Value) && v.Value > peak) peak = v.Value;
                }
            }
        }
        else
        {
            if (PrimaryValues is not null)
            {
                for (int i = 0; i < PrimaryValues.Count; i++)
                {
                    var v = PrimaryValues[i];
                    if (v.HasValue && double.IsFinite(v.Value) && v.Value > peak) peak = v.Value;
                }
            }

            if (SecondaryValues is not null)
            {
                for (int i = 0; i < SecondaryValues.Count; i++)
                {
                    var v = SecondaryValues[i];
                    if (v.HasValue && double.IsFinite(v.Value) && v.Value > peak) peak = v.Value;
                }
            }
        }

        if (peak <= 0) return 1024;
        // Stable power-of-2 ceiling to prevent vertical jitter (matches macOS DESIGN.md)
        double exp = Math.Ceiling(Math.Log2(peak * 1.1));
        return Math.Max(1, Math.Pow(2, exp));
    }

    private void DrawSlotSeries(
        DrawingContext dc,
        IReadOnlyList<double?> values,
        Brush brush,
        Pen pen,
        LinearGradientBrush? areaFill,
        double plotLeft,
        double plotRight,
        double plotTop,
        double plotBottom,
        double maxVal)
    {
        int count = values.Count;
        double plotWidth = Math.Max(1.0, plotRight - plotLeft);
        double plotHeight = Math.Max(1.0, plotBottom - plotTop);

        _segmentScratch.Clear();
        for (int i = 0; i < count; i++)
        {
            var raw = values[i];
            if (!raw.HasValue || !double.IsFinite(raw.Value))
            {
                FlushSegment(dc, _segmentScratch, pen, brush, areaFill, plotBottom);
                _segmentScratch.Clear();
                continue;
            }

            double x = count == 1 ? plotRight - 1.0 : plotLeft + (i / (double)(count - 1)) * plotWidth;
            double clamped = Math.Clamp(raw.Value, 0, maxVal);
            double y = plotBottom - (clamped / maxVal) * plotHeight;
            _segmentScratch.Add(new Point(x, y));
        }

        FlushSegment(dc, _segmentScratch, pen, brush, areaFill, plotBottom);
        _segmentScratch.Clear();
    }

    private void DrawTimedSeries(
        DrawingContext dc,
        IReadOnlyList<TimedMetricPoint> points,
        DateTimeOffset winStart,
        DateTimeOffset winEnd,
        Brush brush,
        Pen pen,
        LinearGradientBrush? areaFill,
        double plotLeft,
        double plotRight,
        double plotTop,
        double plotBottom,
        double maxVal)
    {
        double spanSeconds = Math.Max(0.001, (winEnd - winStart).TotalSeconds);
        double gapThreshold = GapThresholdSeconds > 0 ? GapThresholdSeconds : 45.0;
        double plotWidth = Math.Max(1.0, plotRight - plotLeft);
        double plotHeight = Math.Max(1.0, plotBottom - plotTop);

        _segmentScratch.Clear();
        DateTimeOffset? prevTs = null;

        for (int i = 0; i < points.Count; i++)
        {
            var pt = points[i];
            if (!pt.Value.HasValue || !double.IsFinite(pt.Value.Value))
            {
                FlushSegment(dc, _segmentScratch, pen, brush, areaFill, plotBottom);
                _segmentScratch.Clear();
                prevTs = null;
                continue;
            }

            if (pt.Timestamp < winStart || pt.Timestamp > winEnd)
            {
                FlushSegment(dc, _segmentScratch, pen, brush, areaFill, plotBottom);
                _segmentScratch.Clear();
                prevTs = null;
                continue;
            }

            if (prevTs.HasValue)
            {
                double deltaSeconds = (pt.Timestamp - prevTs.Value).TotalSeconds;
                if (deltaSeconds > gapThreshold || deltaSeconds < 0)
                {
                    FlushSegment(dc, _segmentScratch, pen, brush, areaFill, plotBottom);
                    _segmentScratch.Clear();
                }
            }

            double ratio = Math.Clamp((pt.Timestamp - winStart).TotalSeconds / spanSeconds, 0.0, 1.0);
            double x = plotLeft + ratio * plotWidth;
            double clamped = Math.Clamp(pt.Value.Value, 0, maxVal);
            double y = plotBottom - (clamped / maxVal) * plotHeight;
            _segmentScratch.Add(new Point(x, y));
            prevTs = pt.Timestamp;
        }

        FlushSegment(dc, _segmentScratch, pen, brush, areaFill, plotBottom);
        _segmentScratch.Clear();
    }

    private static void FlushSegment(
        DrawingContext dc,
        List<Point> points,
        Pen pen,
        Brush brush,
        LinearGradientBrush? areaFill,
        double plotBottom)
    {
        if (points.Count == 0) return;
        if (points.Count == 1)
        {
            dc.DrawEllipse(brush, null, points[0], 1.8, 1.8);
            return;
        }

        var lineGeo = new StreamGeometry();
        using (var ctx = lineGeo.Open())
        {
            ctx.BeginFigure(points[0], false, false);
            for (int i = 1; i < points.Count; i++)
                ctx.LineTo(points[i], true, false);
        }
        lineGeo.Freeze();

        if (areaFill is not null)
        {
            double fillBaseY = plotBottom + 0.5;
            var areaGeo = new StreamGeometry();
            using (var ctx = areaGeo.Open())
            {
                ctx.BeginFigure(new Point(points[0].X, fillBaseY), true, true);
                for (int i = 0; i < points.Count; i++)
                    ctx.LineTo(points[i], false, false);
                ctx.LineTo(new Point(points[^1].X, fillBaseY), false, false);
            }
            areaGeo.Freeze();
            dc.DrawGeometry(areaFill, null, areaGeo);
        }

        dc.DrawGeometry(null, pen, lineGeo);
    }

    private void DrawAxisLabelsOverlay(
        DrawingContext dc,
        double w,
        double h,
        double plotTop,
        double plotBottom,
        double maxVal,
        bool drawBottomTimeAxis,
        DateTimeOffset winStart,
        DateTimeOffset winEnd)
    {
        if (h < 28 || w < 48) return;

        var labelBrush = (TryFindResource("TextMutedBrush") as Brush) ?? DefaultAxisTextBrush;
        double pixelsPerDip = VisualTreeHelper.GetDpi(this).PixelsPerDip;
        bool isPercent = FixedMaximum.HasValue && Math.Abs(FixedMaximum.Value - 100.0) < 0.01;

        string topText = isPercent ? "100%" : FormatAxisValue(maxVal);
        string midText = isPercent ? "50%" : FormatAxisValue(maxVal * 0.5);
        string botText = isPercent ? "0%" : "0";

        var topFt = CreateAxisFormattedText(topText, labelBrush, pixelsPerDip);
        dc.DrawText(topFt, new Point(2, Math.Max(0, plotTop - 1)));

        double plotHeight = Math.Max(1.0, plotBottom - plotTop);
        if (plotHeight >= 36)
        {
            var midFt = CreateAxisFormattedText(midText, labelBrush, pixelsPerDip);
            dc.DrawText(midFt, new Point(2, Math.Max(0, plotTop + plotHeight / 2.0 - midFt.Height / 2.0)));
        }

        var botFt = CreateAxisFormattedText(botText, labelBrush, pixelsPerDip);
        dc.DrawText(botFt, new Point(2, Math.Max(0, plotBottom - botFt.Height)));

        if (drawBottomTimeAxis)
        {
            string startLabel = winStart.ToLocalTime().ToString("HH:mm", CultureInfo.InvariantCulture);
            string endLabel = winEnd.ToLocalTime().ToString("HH:mm", CultureInfo.InvariantCulture);

            var startFt = CreateAxisFormattedText(startLabel, labelBrush, pixelsPerDip);
            var endFt = CreateAxisFormattedText(endLabel, labelBrush, pixelsPerDip);
            double labelY = Math.Max(plotBottom + 1.0, h - startFt.Height);

            dc.DrawText(startFt, new Point(2, labelY));
            dc.DrawText(endFt, new Point(Math.Max(2, w - endFt.Width - 2), labelY));
        }
    }

    private static FormattedText CreateAxisFormattedText(string text, Brush brush, double pixelsPerDip) =>
        new(text, CultureInfo.InvariantCulture, FlowDirection.LeftToRight, AxisTypeface, 8.5, brush, pixelsPerDip);

    private static string FormatAxisValue(double value) =>
        value >= 100 ? value.ToString("0", CultureInfo.InvariantCulture) : value.ToString("0.#", CultureInfo.InvariantCulture);

    private Pen GetOrCreateGridPen()
    {
        var brush = GridBrush ?? (TryFindResource("GridLineBrush") as Brush) ?? DefaultGridBrush;
        Color? currentColor = (brush as SolidColorBrush)?.Color;
        if (_cachedGridPen is not null && ReferenceEquals(_cachedGridBrush, brush) && _cachedGridColor == currentColor)
        {
            return _cachedGridPen;
        }

        var safeBrush = FreezeIfPossible(brush);
        var pen = new Pen(safeBrush, 1.0)
        {
            DashStyle = DashStyles.Dash
        };
        if (pen.CanFreeze) pen.Freeze();

        _cachedGridBrush = brush;
        _cachedGridColor = currentColor;
        _cachedGridPen = pen;
        return pen;
    }

    private Pen GetOrCreatePrimaryPen(Brush brush, out LinearGradientBrush? fillBrush)
    {
        Color? currentColor = (brush as SolidColorBrush)?.Color;
        if (_cachedPrimaryPen is not null && ReferenceEquals(_cachedPrimaryBrush, brush) && _cachedPrimaryColor == currentColor)
        {
            fillBrush = _cachedPrimaryFill;
            return _cachedPrimaryPen;
        }

        var safeBrush = FreezeIfPossible(brush);
        var pen = CreateSeriesPen(safeBrush);

        LinearGradientBrush? grad = null;
        if (currentColor.HasValue)
        {
            var c = currentColor.Value;
            var topColor = Color.FromArgb(0x38, c.R, c.G, c.B);
            var botColor = Color.FromArgb(0x00, c.R, c.G, c.B);
            grad = new LinearGradientBrush(topColor, botColor, 90);
            if (grad.CanFreeze) grad.Freeze();
        }

        _cachedPrimaryBrush = brush;
        _cachedPrimaryColor = currentColor;
        _cachedPrimaryPen = pen;
        _cachedPrimaryFill = grad;
        fillBrush = grad;
        return pen;
    }

    private Pen GetOrCreateSecondaryPen(Brush brush)
    {
        Color? currentColor = (brush as SolidColorBrush)?.Color;
        if (_cachedSecondaryPen is not null && ReferenceEquals(_cachedSecondaryBrush, brush) && _cachedSecondaryColor == currentColor)
        {
            return _cachedSecondaryPen;
        }

        var safeBrush = FreezeIfPossible(brush);
        var pen = CreateSeriesPen(safeBrush);

        _cachedSecondaryBrush = brush;
        _cachedSecondaryColor = currentColor;
        _cachedSecondaryPen = pen;
        return pen;
    }

    private static Pen CreateSeriesPen(Brush brush)
    {
        var pen = new Pen(brush, 1.5)
        {
            LineJoin = PenLineJoin.Round,
            StartLineCap = PenLineCap.Round,
            EndLineCap = PenLineCap.Round
        };
        if (pen.CanFreeze) pen.Freeze();
        return pen;
    }

    private static Brush FreezeIfPossible(Brush brush)
    {
        if (brush.IsFrozen) return brush;
        if (brush is SolidColorBrush scb)
        {
            return CreateFrozenBrush(scb.Color);
        }
        return brush;
    }

    private static SolidColorBrush CreateFrozenBrush(Color color)
    {
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        return brush;
    }
}
