using System;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Windows;
using SSHMon.App.ViewModels;
using Drawing = System.Drawing;
using Drawing2D = System.Drawing.Drawing2D;
using WinForms = System.Windows.Forms;

namespace SSHMon.App.Shell;

/// <summary>
/// Manages the Windows system tray icon (NotifyIcon), dynamic vector status badge rendering,
/// native Windows context menu, and balloon toast notifications.
/// </summary>
public sealed class TrayIconManager : IDisposable
{
    private readonly IAppShellBridge _bridge;
    private readonly WinForms.NotifyIcon _notifyIcon;
    private readonly WinForms.ContextMenuStrip _menu;
    private readonly Drawing.Font _boldMenuFont;
    private readonly WinForms.Timer _singleClickTimer;
    private readonly WinForms.ToolStripMenuItem _taskbarCompanionItem;
    private readonly WinForms.ToolStripMenuItem _edgeDrawerItem;
    private readonly WinForms.ToolStripMenuItem _collectDetachedItem;
    private readonly WinForms.ToolStripMenuItem _launchAtStartupItem;

    private Drawing.Icon? _currentIcon;
    private IntPtr _currentIconHandle;
    private int _lastRenderedAlertCount = -1;
    private long _lastDoubleClickTick;
    private bool _disposed;

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool DestroyIcon(IntPtr hIcon);

    public TrayIconManager(IAppShellBridge bridge)
    {
        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));

        _menu = new WinForms.ContextMenuStrip();
        _boldMenuFont = new Drawing.Font(_menu.Font, Drawing.FontStyle.Bold);

        _singleClickTimer = new WinForms.Timer
        {
            Interval = Math.Clamp(WinForms.SystemInformation.DoubleClickTime / 2, 180, 280)
        };
        _singleClickTimer.Tick += OnSingleClickTimerTick;

        var openWorkspaceItem = new WinForms.ToolStripMenuItem("打开主工作台")
        {
            Font = _boldMenuFont
        };
        openWorkspaceItem.Click += (_, _) => Dispatch(() => _bridge.OpenWorkspace());

        var toggleFlyoutItem = new WinForms.ToolStripMenuItem("显示 / 隐藏飞出中心");
        toggleFlyoutItem.Click += (_, _) => Dispatch(() => _bridge.ToggleFlyoutCenter());

        _taskbarCompanionItem = new WinForms.ToolStripMenuItem("显示右下角悬浮微条")
        {
            CheckOnClick = true,
            Checked = _bridge.TaskbarCompanionEnabled
        };
        _taskbarCompanionItem.Click += (_, _) =>
        {
            bool target = _taskbarCompanionItem.Checked;
            Dispatch(() => _bridge.TaskbarCompanionEnabled = target);
        };

        _edgeDrawerItem = new WinForms.ToolStripMenuItem(GetEdgeDrawerMenuLabel())
        {
            CheckOnClick = true,
            Checked = _bridge.EdgeDrawerEnabled
        };
        _edgeDrawerItem.Click += (_, _) =>
        {
            bool target = _edgeDrawerItem.Checked;
            Dispatch(() => _bridge.EdgeDrawerEnabled = target);
        };

        _collectDetachedItem = new WinForms.ToolStripMenuItem("收纳全部独立浮窗");
        _collectDetachedItem.Click += (_, _) => Dispatch(() => _bridge.CollectAllDetachedWidgets());

        var restoreClickThroughItem = new WinForms.ToolStripMenuItem("恢复全部鼠标穿透交互");
        restoreClickThroughItem.Click += (_, _) => Dispatch(() => _bridge.RestoreAllClickThrough());

        var resetPositionsItem = new WinForms.ToolStripMenuItem("重置全部窗口位置");
        resetPositionsItem.Click += (_, _) => Dispatch(() => _bridge.ResetAllWindowPositions());

        _launchAtStartupItem = new WinForms.ToolStripMenuItem("随 Windows 启动")
        {
            CheckOnClick = true,
            Checked = _bridge.LaunchAtStartup
        };
        _launchAtStartupItem.Click += (_, _) =>
        {
            bool target = _launchAtStartupItem.Checked;
            Dispatch(() => _bridge.LaunchAtStartup = target);
        };

        var exportItem = new WinForms.ToolStripMenuItem("导出配置...");
        exportItem.Click += (_, _) => Dispatch(() => _bridge.ExportConfigurationInteractive());

        var importItem = new WinForms.ToolStripMenuItem("导入配置...");
        importItem.Click += (_, _) => Dispatch(() => _bridge.ImportConfigurationInteractive());

        var exitItem = new WinForms.ToolStripMenuItem("退出 SSH Mon");
        exitItem.Click += (_, _) => Dispatch(() => _bridge.RequestExitApplication());

        _menu.Items.Add(openWorkspaceItem);
        _menu.Items.Add(toggleFlyoutItem);
        _menu.Items.Add(new WinForms.ToolStripSeparator());
        _menu.Items.Add(_taskbarCompanionItem);
        _menu.Items.Add(_edgeDrawerItem);
        _menu.Items.Add(_collectDetachedItem);
        _menu.Items.Add(restoreClickThroughItem);
        _menu.Items.Add(resetPositionsItem);
        _menu.Items.Add(new WinForms.ToolStripSeparator());
        _menu.Items.Add(_launchAtStartupItem);
        _menu.Items.Add(exportItem);
        _menu.Items.Add(importItem);
        _menu.Items.Add(new WinForms.ToolStripSeparator());
        _menu.Items.Add(exitItem);

        _menu.Opening += (_, _) => SyncMenuStates();

        _notifyIcon = new WinForms.NotifyIcon
        {
            ContextMenuStrip = _menu,
            Visible = true
        };

        _notifyIcon.MouseClick += OnTrayMouseClick;
        _notifyIcon.MouseDoubleClick += OnTrayMouseDoubleClick;
        _notifyIcon.BalloonTipClicked += OnBalloonTipClicked;

        _bridge.PropertyChanged += OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged += OnHostsCollectionChanged;

        RefreshIconAndTooltip();
    }

    public void ShowAlertToast(string title, string message, bool isWarning = true)
    {
        if (_disposed)
        {
            return;
        }

        string safeTitle = string.IsNullOrWhiteSpace(title) ? "SSH Mon" : title.Trim();
        string safeMessage = string.IsNullOrWhiteSpace(message) ? "监控状态更新" : message.Trim();

        _notifyIcon.ShowBalloonTip(
            4500,
            safeTitle,
            safeMessage,
            isWarning ? WinForms.ToolTipIcon.Warning : WinForms.ToolTipIcon.Info);
    }

    public void RefreshIconAndTooltip()
    {
        if (_disposed)
        {
            return;
        }

        int alertCount = _bridge.AlertCount;
        int onlineCount = _bridge.OnlineCount;
        int totalCount = _bridge.Hosts.Count;

        if (_lastRenderedAlertCount != alertCount)
        {
            _lastRenderedAlertCount = alertCount;
            UpdateDynamicIcon(alertCount);
        }

        string tip = alertCount > 0
            ? $"SSH Mon · {onlineCount}/{totalCount} 在线 · {alertCount} 告警"
            : $"SSH Mon · {onlineCount}/{totalCount} 在线";

        // Win32 NOTIFYICONDATA tooltip max length is 63 chars.
        if (tip.Length > 63)
        {
            tip = tip[..63];
        }

        _notifyIcon.Text = tip;
        SyncMenuStates();
    }

    private string GetEdgeDrawerMenuLabel() =>
        string.Equals(_bridge.EdgeDrawerDockMode, "OuterLeft", StringComparison.OrdinalIgnoreCase)
            ? "显示左侧边缘抽屉"
            : "显示右侧边缘抽屉";

    private void SyncMenuStates()
    {
        if (_disposed) return;

        _taskbarCompanionItem.Checked = _bridge.TaskbarCompanionEnabled;
        _edgeDrawerItem.Text = GetEdgeDrawerMenuLabel();
        _edgeDrawerItem.Checked = _bridge.EdgeDrawerEnabled;
        _launchAtStartupItem.Checked = _bridge.LaunchAtStartup;
        _collectDetachedItem.Text = _bridge.DetachedCount > 0
            ? $"收纳全部独立浮窗 ({_bridge.DetachedCount})"
            : "收纳全部独立浮窗";
        _collectDetachedItem.Enabled = _bridge.DetachedCount > 0;
    }

    private void UpdateDynamicIcon(int alertCount)
    {
        const int size = 32;
        using var bmp = new Drawing.Bitmap(size, size, Drawing.Imaging.PixelFormat.Format32bppArgb);
        using (var g = Drawing.Graphics.FromImage(bmp))
        {
            g.SmoothingMode = Drawing2D.SmoothingMode.AntiAlias;
            g.TextRenderingHint = Drawing.Text.TextRenderingHint.AntiAliasGridFit;
            g.Clear(Drawing.Color.Transparent);

            // Graphite rounded square base
            using (var bgPath = CreateRoundedRect(new Drawing.RectangleF(1.5f, 1.5f, 29f, 29f), 7f))
            using (var bgBrush = new Drawing.SolidBrush(Drawing.Color.FromArgb(255, 0x1E, 0x22, 0x28)))
            using (var borderPen = new Drawing.Pen(Drawing.Color.FromArgb(140, 0x7D, 0xE3, 0xAD), 1.4f))
            {
                g.FillPath(bgBrush, bgPath);
                g.DrawPath(borderPen, bgPath);
            }

            // Crisp Mint terminal chevron ">_"
            using (var mintPen = new Drawing.Pen(Drawing.Color.FromArgb(255, 0x7D, 0xE3, 0xAD), 2.5f)
            {
                StartCap = Drawing2D.LineCap.Round,
                EndCap = Drawing2D.LineCap.Round,
                LineJoin = Drawing2D.LineJoin.Round
            })
            {
                g.DrawLines(mintPen, new[]
                {
                    new Drawing.PointF(7.5f, 11f),
                    new Drawing.PointF(13.5f, 16f),
                    new Drawing.PointF(7.5f, 21f)
                });
                g.DrawLine(mintPen, new Drawing.PointF(15.5f, 21f), new Drawing.PointF(23f, 21f));
            }

            // Small Mint status pulse dot at top-right when healthy
            if (alertCount <= 0)
            {
                using var dotBrush = new Drawing.SolidBrush(Drawing.Color.FromArgb(255, 0x7D, 0xE3, 0xAD));
                g.FillEllipse(dotBrush, 21.5f, 6.5f, 4.5f, 4.5f);
            }
            else
            {
                // High-contrast Copper/Orange alert badge in upper-right corner (11px Bold on 32x32)
                var badgeRect = new Drawing.RectangleF(14.0f, 0.5f, 17.0f, 17.0f);
                using var badgeBrush = new Drawing.SolidBrush(Drawing.Color.FromArgb(255, 0xE8, 0x7A, 0x30));
                using var badgeRing = new Drawing.Pen(Drawing.Color.FromArgb(255, 0x14, 0x16, 0x1A), 1.6f);
                g.FillEllipse(badgeBrush, badgeRect);
                g.DrawEllipse(badgeRing, badgeRect);

                string badgeText = alertCount > 9 ? "!" : alertCount.ToString();
                using var font = new Drawing.Font("Segoe UI", 11f, Drawing.FontStyle.Bold, Drawing.GraphicsUnit.Pixel);
                using var textBrush = new Drawing.SolidBrush(Drawing.Color.White);
                using var sf = new Drawing.StringFormat(Drawing.StringFormatFlags.NoWrap | Drawing.StringFormatFlags.NoClip)
                {
                    Alignment = Drawing.StringAlignment.Center,
                    LineAlignment = Drawing.StringAlignment.Center
                };
                var textRect = new Drawing.RectangleF(badgeRect.X + 0.2f, badgeRect.Y + 0.4f, badgeRect.Width, badgeRect.Height);
                g.DrawString(badgeText, font, textBrush, textRect, sf);
            }
        }

        IntPtr hIcon = bmp.GetHicon();
        var newIcon = Drawing.Icon.FromHandle(hIcon);

        var oldIcon = _currentIcon;
        var oldHandle = _currentIconHandle;

        _currentIcon = newIcon;
        _currentIconHandle = hIcon;
        _notifyIcon.Icon = newIcon;

        oldIcon?.Dispose();
        if (oldHandle != IntPtr.Zero)
        {
            _ = DestroyIcon(oldHandle);
        }
    }

    private static Drawing2D.GraphicsPath CreateRoundedRect(Drawing.RectangleF rect, float radius)
    {
        float d = radius * 2f;
        var path = new Drawing2D.GraphicsPath();
        path.AddArc(rect.X, rect.Y, d, d, 180, 90);
        path.AddArc(rect.Right - d, rect.Y, d, d, 270, 90);
        path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0, 90);
        path.AddArc(rect.X, rect.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    private void OnSingleClickTimerTick(object? sender, EventArgs e)
    {
        _singleClickTimer.Stop();
        if (_disposed) return;
        Dispatch(() => _bridge.ToggleFlyoutCenter());
    }

    private void OnTrayMouseClick(object? sender, WinForms.MouseEventArgs e)
    {
        if (_disposed || e.Button != WinForms.MouseButtons.Left) return;

        // Ignore trailing click event immediately following a double-click.
        if (Environment.TickCount64 - _lastDoubleClickTick < 350)
        {
            return;
        }

        _singleClickTimer.Stop();
        _singleClickTimer.Start();
    }

    private void OnTrayMouseDoubleClick(object? sender, WinForms.MouseEventArgs e)
    {
        if (_disposed || e.Button != WinForms.MouseButtons.Left) return;

        _singleClickTimer.Stop();
        _lastDoubleClickTick = Environment.TickCount64;
        Dispatch(() => _bridge.OpenWorkspace());
    }

    private void OnBalloonTipClicked(object? sender, EventArgs e)
    {
        if (_disposed) return;
        Dispatch(() => _bridge.OpenAdminSection("alerts"));
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(IAppShellBridge.AlertCount)
            or nameof(IAppShellBridge.OnlineCount)
            or nameof(IAppShellBridge.DetachedCount)
            or nameof(IAppShellBridge.LaunchAtStartup)
            or nameof(IAppShellBridge.TaskbarCompanionEnabled)
            or nameof(IAppShellBridge.EdgeDrawerEnabled)
            or nameof(IAppShellBridge.EdgeDrawerDockMode)
            or "")
        {
            Dispatch(RefreshIconAndTooltip);
        }
    }

    private void OnHostsCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        Dispatch(RefreshIconAndTooltip);
    }

    private void Dispatch(Action action)
    {
        if (_disposed) return;

        var app = Application.Current;
        if (app is null) return;

        var dispatcher = app.Dispatcher;
        if (dispatcher.HasShutdownStarted || dispatcher.HasShutdownFinished) return;

        if (dispatcher.CheckAccess())
        {
            if (!_disposed) action();
        }
        else
        {
            _ = dispatcher.BeginInvoke(() =>
            {
                if (!_disposed) action();
            });
        }
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        _singleClickTimer.Stop();
        _singleClickTimer.Tick -= OnSingleClickTimerTick;
        _singleClickTimer.Dispose();

        _bridge.PropertyChanged -= OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged -= OnHostsCollectionChanged;
        _notifyIcon.MouseClick -= OnTrayMouseClick;
        _notifyIcon.MouseDoubleClick -= OnTrayMouseDoubleClick;
        _notifyIcon.BalloonTipClicked -= OnBalloonTipClicked;

        _notifyIcon.Visible = false;
        _notifyIcon.Dispose();
        _menu.Dispose();
        _boldMenuFont.Dispose();

        _currentIcon?.Dispose();
        _currentIcon = null;
        if (_currentIconHandle != IntPtr.Zero)
        {
            _ = DestroyIcon(_currentIconHandle);
            _currentIconHandle = IntPtr.Zero;
        }
    }
}
