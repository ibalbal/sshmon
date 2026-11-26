using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Media;

namespace SSHMon.App.Controls;

/// <summary>
/// High-performance WPF vector sparkline supporting single or dual series (e.g. TX/RX)
/// with genuine gap preservation (null values break the stroke instead of interpolating to zero).
/// </summary>
public sealed class SparklineChart : FrameworkElement
{
    public static readonly DependencyProperty PrimaryValuesProperty =
        DependencyProperty.Register(nameof(PrimaryValues), typeof(IReadOnlyList<double?>), typeof(SparklineChart),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty SecondaryValuesProperty =
        DependencyProperty.Register(nameof(SecondaryValues), typeof(IReadOnlyList<double?>), typeof(SparklineChart),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty PrimaryBrushProperty =
        DependencyProperty.Register(nameof(PrimaryBrush), typeof(Brush), typeof(SparklineChart),
            new FrameworkPropertyMetadata(new SolidColorBrush(Color.FromRgb(0x7D, 0xE3, 0xAD)), FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty SecondaryBrushProperty =
        DependencyProperty.Register(nameof(SecondaryBrush), typeof(Brush), typeof(SparklineChart),
            new FrameworkPropertyMetadata(new SolidColorBrush(Color.FromRgb(0x75, 0xB5, 0xF0)), FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty FixedMaximumProperty =
        DependencyProperty.Register(nameof(FixedMaximum), typeof(double?), typeof(SparklineChart),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty FillPrimaryProperty =
        DependencyProperty.Register(nameof(FillPrimary), typeof(bool), typeof(SparklineChart),
            new FrameworkPropertyMetadata(true, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty ShowReferenceGridProperty =
        DependencyProperty.Register(nameof(ShowReferenceGrid), typeof(bool), typeof(SparklineChart),
            new FrameworkPropertyMetadata(false, FrameworkPropertyMetadataOptions.AffectsRender));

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

    protected override void OnRender(DrawingContext dc)
    {
        base.OnRender(dc);
        double w = ActualWidth;
        double h = ActualHeight;
        if (w <= 2 || h <= 2) return;

        // Baseline / optional 0/50/100 reference grid
        var gridPen = new Pen(new SolidColorBrush(Color.FromArgb(0x20, 0x9A, 0xA5, 0xB4)), 1)
        {
            DashStyle = DashStyles.Dash
        };
        gridPen.Freeze();

        if (ShowReferenceGrid)
        {
            dc.DrawLine(gridPen, new Point(0, 1), new Point(w, 1));
            dc.DrawLine(gridPen, new Point(0, h / 2), new Point(w, h / 2));
        }
        dc.DrawLine(gridPen, new Point(0, h - 0.5), new Point(w, h - 0.5));

        double maxVal = ComputeScaleMaximum();
        if (PrimaryValues is { Count: > 0 })
        {
            DrawSeries(dc, PrimaryValues, PrimaryBrush, w, h, maxVal, FillPrimary && SecondaryValues == null);
        }
        if (SecondaryValues is { Count: > 0 })
        {
            DrawSeries(dc, SecondaryValues, SecondaryBrush, w, h, maxVal, false);
        }
    }

    private double ComputeScaleMaximum()
    {
        if (FixedMaximum.HasValue && FixedMaximum.Value > 0)
            return FixedMaximum.Value;

        double peak = 0;
        if (PrimaryValues != null)
        {
            foreach (var v in PrimaryValues)
                if (v.HasValue && double.IsFinite(v.Value) && v.Value > peak) peak = v.Value;
        }
        if (SecondaryValues != null)
        {
            foreach (var v in SecondaryValues)
                if (v.HasValue && double.IsFinite(v.Value) && v.Value > peak) peak = v.Value;
        }
        if (peak <= 0) return 1024;
        // Stable power-of-2 ceiling to prevent vertical jitter (matches macOS DESIGN.md)
        double exp = Math.Ceiling(Math.Log2(peak * 1.1));
        return Math.Max(1, Math.Pow(2, exp));
    }

    private static void DrawSeries(DrawingContext dc, IReadOnlyList<double?> values, Brush brush, double w, double h, double maxVal, bool fillArea)
    {
        var pen = new Pen(brush, 1.5)
        {
            LineJoin = PenLineJoin.Round,
            StartLineCap = PenLineCap.Round,
            EndLineCap = PenLineCap.Round
        };
        pen.Freeze();

        int count = values.Count;
        var segment = new List<Point>(count);

        for (int i = 0; i < count; i++)
        {
            var raw = values[i];
            if (!raw.HasValue || !double.IsFinite(raw.Value))
            {
                FlushSegment(dc, segment, pen, brush, h, fillArea);
                segment.Clear();
                continue;
            }
            double x = count == 1 ? w - 2 : (i / (double)(count - 1)) * (w - 2) + 1;
            double clamped = Math.Clamp(raw.Value, 0, maxVal);
            double y = h - 2 - (clamped / maxVal) * (h - 4);
            segment.Add(new Point(x, y));
        }
        FlushSegment(dc, segment, pen, brush, h, fillArea);
    }

    private static void FlushSegment(DrawingContext dc, List<Point> points, Pen pen, Brush brush, double h, bool fillArea)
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

        if (fillArea && brush is SolidColorBrush solid)
        {
            var areaGeo = new StreamGeometry();
            using (var ctx = areaGeo.Open())
            {
                ctx.BeginFigure(new Point(points[0].X, h - 1), true, true);
                for (int i = 0; i < points.Count; i++)
                    ctx.LineTo(points[i], false, false);
                ctx.LineTo(new Point(points[^1].X, h - 1), false, false);
            }
            areaGeo.Freeze();

            var topColor = Color.FromArgb(0x38, solid.Color.R, solid.Color.G, solid.Color.B);
            var botColor = Color.FromArgb(0x00, solid.Color.R, solid.Color.G, solid.Color.B);
            var grad = new LinearGradientBrush(topColor, botColor, 90);
            grad.Freeze();
            dc.DrawGeometry(grad, null, areaGeo);
        }

        dc.DrawGeometry(null, pen, lineGeo);
    }
}
