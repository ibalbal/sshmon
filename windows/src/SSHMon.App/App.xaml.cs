using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;
using SSHMon.App.Views;
using SSHMon.App.Windows;
using SSHMon.Core.Models;

namespace SSHMon.App;

public partial class App : Application
{
    private AppViewModel? _viewModel;
    private readonly List<WorkspaceWindow> _workspaceWindows = [];
    private WorkspaceWindow? _primaryWorkspace;
    private TaskbarCompanionWindow? _taskbarCompanion;
    private TrayCommandFlyoutWindow? _trayFlyout;
    private EdgeDrawerWindow? _edgeDrawer;
    private readonly Dictionary<Guid, DetachedWidgetWindow> _detachedWidgets = [];
    private TrayIconManager? _trayIcon;
    private GlobalHotKeyService? _hotKeyService;
    private bool _isShuttingDown;

    protected override async void OnStartup(StartupEventArgs e)
    {
        AppLog.Info($"Startup begin. args=[{string.Join(' ', e.Args)}] log={AppLog.LogPath}");
        DispatcherUnhandledException += (_, ex) =>
        {
            AppLog.Error("DispatcherUnhandledException", ex.Exception);
            ShowFatal(ex.Exception);
            ex.Handled = true;
        };
        AppDomain.CurrentDomain.UnhandledException += (_, ex) => AppLog.Error("AppDomain.UnhandledException", ex.ExceptionObject as Exception);
        TaskScheduler.UnobservedTaskException += (_, ex) => { AppLog.Error("UnobservedTaskException", ex.Exception); ex.SetObserved(); };

        try
        {
            base.OnStartup(e);
            await StartupCoreAsync(e);
            AppLog.Info("Startup complete.");
        }
        catch (Exception ex)
        {
            AppLog.Error("Startup failed", ex);
            ShowFatal(ex);
            Shutdown(1);
        }
    }

    private static void ShowFatal(Exception ex)
    {
        try
        {
            MessageBox.Show(
                $"SSH Mon 启动失败：\n\n{ex.GetType().Name}: {ex.Message}\n\n详细日志：{AppLog.LogPath}",
                "SSH Mon", MessageBoxButton.OK, MessageBoxImage.Error);
        }
        catch { /* ignore */ }
    }

    private async Task StartupCoreAsync(StartupEventArgs e)
    {
        bool forceDemo = e.Args.Any(a => string.Equals(a, "--demo", StringComparison.OrdinalIgnoreCase));
        bool startMinimized = e.Args.Any(a => string.Equals(a, "--minimized", StringComparison.OrdinalIgnoreCase));
        string? deepLink = e.Args.FirstOrDefault(a => a.StartsWith("sshmon://", StringComparison.OrdinalIgnoreCase));

        AppLog.Info("Creating AppViewModel");
        _viewModel = new AppViewModel();
        WireShellEvents(_viewModel);

        // Apply saved theme before showing windows
        ApplyThemeResources(_viewModel.IsDarkTheme);

        AppLog.Info("Creating WorkspaceWindow");
        _primaryWorkspace = CreateWorkspaceWindow(_viewModel, isPrimary: true);

        AppLog.Info("Creating desktop residency windows + tray");
        _trayFlyout = new TrayCommandFlyoutWindow(_viewModel);
        _taskbarCompanion = new TaskbarCompanionWindow(_viewModel);
        _edgeDrawer = new EdgeDrawerWindow(_viewModel);
        _trayIcon = new TrayIconManager(_viewModel);
        _hotKeyService = new GlobalHotKeyService();
        _hotKeyService.Triggered += () => Dispatcher.BeginInvoke(ToggleDesktopResidencyAndFlyout);

        if (!startMinimized)
        {
            AppLog.Info("Showing WorkspaceWindow");
            _primaryWorkspace.Show();
            _primaryWorkspace.Activate();
        }
        else
        {
            // Ensure HWND exists for global hotkey registration even when starting minimized
            _ = new System.Windows.Interop.WindowInteropHelper(_primaryWorkspace).EnsureHandle();
        }

        if (_viewModel.GlobalHotKeyEnabled)
        {
            _hotKeyService.AttachAndRegister(_primaryWorkspace);
        }

        if (_viewModel.TaskbarCompanionEnabled)
        {
            _taskbarCompanion.Show();
        }

        if (_viewModel.EdgeDrawerEnabled)
        {
            _edgeDrawer.Show();
        }

        try
        {
            AppLog.Info("InitializeAsync begin");
            await _viewModel.InitializeAsync(forceDemo, deepLink);
            ApplyThemeResources(_viewModel.IsDarkTheme);
            AppLog.Info("InitializeAsync done");
        }
        catch (Exception ex)
        {
            AppLog.Error("InitializeAsync failed", ex);
            _trayIcon?.ShowAlertToast("SSH Mon 初始化提示", ex.Message, isWarning: true);
        }
    }

    private WorkspaceWindow CreateWorkspaceWindow(AppViewModel vm, bool isPrimary)
    {
        var win = new WorkspaceWindow(vm);
        win.RegisterAdminView("mesh", new MeshNetworkView(vm));
        win.RegisterAdminView("jump", new JumpChannelsView(vm));
        win.RegisterAdminView("alerts", new AlertsAndHistoryView(vm));
        win.RegisterAdminView("settings", new SettingsView(vm));

        win.SourceInitialized += (_, _) =>
        {
            Win32WindowInterop.ApplyWindows11Chrome(win, vm.IsDarkTheme, useAcrylic: false);
        };

        win.Closed += (_, _) =>
        {
            _workspaceWindows.Remove(win);
            if (_primaryWorkspace == win)
            {
                _primaryWorkspace = _workspaceWindows.FirstOrDefault();
            }
        };

        _workspaceWindows.Add(win);
        if (isPrimary)
        {
            _primaryWorkspace = win;
        }
        return win;
    }

    private void WireShellEvents(AppViewModel vm)
    {
        vm.OnOpenWorkspace += (hostId, openSftp, newWindow) =>
        {
            Dispatcher.BeginInvoke(() =>
            {
                WorkspaceWindow target;
                if (newWindow || _primaryWorkspace == null || !_primaryWorkspace.IsLoaded)
                {
                    target = CreateWorkspaceWindow(vm, isPrimary: _primaryWorkspace == null);
                }
                else
                {
                    target = _primaryWorkspace;
                }

                target.ShowWorkspaceSection(openSftp);
                if (!target.IsVisible) target.Show();
                if (target.WindowState == WindowState.Minimized) target.WindowState = WindowState.Normal;
                target.Activate();

                if (hostId.HasValue && !openSftp)
                {
                    _ = vm.OpenTerminalTabAsync(hostId.Value, focus: true, forceNewTab: false);
                }
            });
        };

        vm.OnOpenAdminSection += section =>
        {
            Dispatcher.BeginInvoke(() =>
            {
                if (_primaryWorkspace == null || !_primaryWorkspace.IsLoaded)
                {
                    _primaryWorkspace = CreateWorkspaceWindow(vm, isPrimary: true);
                }
                _primaryWorkspace.ShowAdminSection(section);
                if (!_primaryWorkspace.IsVisible) _primaryWorkspace.Show();
                if (_primaryWorkspace.WindowState == WindowState.Minimized) _primaryWorkspace.WindowState = WindowState.Normal;
                _primaryWorkspace.Activate();
            });
        };

        vm.OnShowFlyoutCenter += () => Dispatcher.BeginInvoke(() => _trayFlyout?.ToggleFlyout());

        vm.OnToggleDesktopResidency += () => Dispatcher.BeginInvoke(ToggleDesktopResidencyAndFlyout);

        vm.OnShowDetachedWidget += hostId => Dispatcher.BeginInvoke(() => ShowDetachedWidget(hostId));

        vm.OnCollectDetached += () => Dispatcher.BeginInvoke(CollectAllDetachedWidgets);

        vm.OnRestoreClickThrough += () => Dispatcher.BeginInvoke(() =>
        {
            foreach (var widget in _detachedWidgets.Values)
            {
                widget.SetClickThrough(false);
            }
        });

        vm.OnClickThroughChanged += enabled => Dispatcher.BeginInvoke(() =>
        {
            foreach (var widget in _detachedWidgets.Values)
            {
                widget.SetClickThrough(enabled);
            }
        });

        vm.OnResetPositions += () => Dispatcher.BeginInvoke(() =>
        {
            _taskbarCompanion?.PositionNearTaskbar();
            _edgeDrawer?.PositionOnRightEdge();
            int i = 0;
            foreach (var widget in _detachedWidgets.Values)
            {
                widget.ResetPosition(i++);
            }
        });

        vm.OnTaskbarCompanionChanged += enabled => Dispatcher.BeginInvoke(() =>
        {
            if (_taskbarCompanion == null) return;
            if (enabled)
            {
                _taskbarCompanion.Show();
                _taskbarCompanion.PositionNearTaskbar();
            }
            else
            {
                _taskbarCompanion.Hide();
            }
        });

        vm.OnEdgeDrawerChanged += enabled => Dispatcher.BeginInvoke(() =>
        {
            if (_edgeDrawer == null) return;
            if (enabled)
            {
                _edgeDrawer.Show();
                _edgeDrawer.PositionOnRightEdge();
            }
            else
            {
                _edgeDrawer.Hide();
            }
        });

        vm.OnEdgeDrawerDockModeChanged += mode => Dispatcher.BeginInvoke(() =>
        {
            _edgeDrawer?.SetDockMode(mode);
        });

        vm.OnGlobalHotKeyChanged += enabled => Dispatcher.BeginInvoke(() =>
        {
            if (_hotKeyService != null && _primaryWorkspace != null)
            {
                _hotKeyService.SetEnabled(_primaryWorkspace, enabled);
            }
        });

        vm.OnThemeApplied += (_, isDark) => Dispatcher.BeginInvoke(() => ApplyThemeResources(isDark));

        vm.OnSendToast += (title, message) => Dispatcher.BeginInvoke(() =>
        {
            _trayIcon?.ShowAlertToast(title, message, isWarning: true);
        });

        vm.OnExitRequested += () => Dispatcher.BeginInvoke(() => _ = ShutdownGracefullyAsync());
    }

    private void ToggleDesktopResidencyAndFlyout()
    {
        if (_trayFlyout == null) return;
        _trayFlyout.ToggleFlyout();
    }

    private void ShowDetachedWidget(Guid hostId)
    {
        if (_viewModel == null) return;
        if (_detachedWidgets.TryGetValue(hostId, out var existing))
        {
            existing.Show();
            existing.Activate();
            return;
        }
        var host = _viewModel.Hosts.FirstOrDefault(h => h.Id == hostId);
        if (host == null) return;

        var widget = new DetachedWidgetWindow(_viewModel, host);
        widget.Closed += (_, _) =>
        {
            _detachedWidgets.Remove(hostId);
            _viewModel.SetDetachedCount(_detachedWidgets.Count);
        };
        _detachedWidgets[hostId] = widget;
        widget.ResetPosition(_detachedWidgets.Count - 1);
        widget.Show();
        _viewModel.SetDetachedCount(_detachedWidgets.Count);
    }

    private void CollectAllDetachedWidgets()
    {
        foreach (var widget in _detachedWidgets.Values.ToList())
        {
            widget.Close();
        }
        _detachedWidgets.Clear();
        _viewModel?.SetDetachedCount(0);
    }

    private void ApplyThemeResources(bool isDark)
    {
        var targetUri = new Uri(isDark ? "Themes/GraphiteDark.xaml" : "Themes/QuartzLight.xaml", UriKind.Relative);
        var merged = Resources.MergedDictionaries;
        if (merged.Count > 0)
        {
            merged[0] = new ResourceDictionary { Source = targetUri };
        }
        else
        {
            merged.Add(new ResourceDictionary { Source = targetUri });
        }

        foreach (var win in _workspaceWindows)
        {
            Win32WindowInterop.ApplyWindows11Chrome(win, isDark, useAcrylic: false);
        }
        if (_trayFlyout != null)
        {
            Win32WindowInterop.ApplyWindows11Chrome(_trayFlyout, isDark, useAcrylic: true);
        }
    }

    private async Task ShutdownGracefullyAsync()
    {
        if (_isShuttingDown) return;
        _isShuttingDown = true;

        _hotKeyService?.Dispose();
        _trayIcon?.Dispose();

        CollectAllDetachedWidgets();
        _trayFlyout?.Close();
        _taskbarCompanion?.Close();
        _edgeDrawer?.Close();

        foreach (var win in _workspaceWindows.ToList())
        {
            win.ForceClose();
        }

        if (_viewModel != null)
        {
            await _viewModel.DisposeAsync();
        }

        Shutdown();
    }
}
