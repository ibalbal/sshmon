using System;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using SSHMon.App.Dialogs;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;
using SSHMon.App.Views;
using SSHMon.App.Windows;
using SSHMon.Core.Models;
using SSHMon.Core.Persistence;

namespace SSHMon.App;

public partial class App : Application
{
    private SingleInstanceManager? _singleInstance;
    private AppViewModel? _viewModel;
    private readonly List<WorkspaceWindow> _workspaceWindows = [];
    private WorkspaceWindow? _primaryWorkspace;
    private TaskbarCompanionWindow? _taskbarCompanion;
    private TrayCommandFlyoutWindow? _trayFlyout;
    private EdgeDrawerWindow? _edgeDrawer;
    private readonly Dictionary<Guid, DetachedWidgetWindow> _detachedWidgets = [];
    private TrayIconManager? _trayIcon;
    private GlobalHotKeyService? _hotKeyService;
    private bool? _lastAppliedDarkTheme;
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

            // Enforce per-user single instance and forward deep links / activation args to primary process
            _singleInstance = new SingleInstanceManager();
            if (!_singleInstance.IsPrimaryInstance)
            {
                AppLog.Info("Secondary instance detected; forwarding arguments to primary instance.");
                SingleInstanceManager.TryForwardToPrimaryInstance(e.Args);
                _singleInstance.Dispose();
                _singleInstance = null;
                Shutdown(0);
                return;
            }

            _singleInstance.SecondaryInstanceActivated += args =>
                Dispatcher.BeginInvoke(() => HandleSecondaryInstanceArgs(args));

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
        InstallAppDialogHandlers(_viewModel);
        WireShellEvents(_viewModel);

        // Apply saved/resolved theme BEFORE creating or showing any windows (zero flash)
        ApplyThemeResources(_viewModel.IsDarkTheme);

        AppLog.Info("Creating WorkspaceWindow");
        _primaryWorkspace = CreateWorkspaceWindow(_viewModel, isPrimary: true);

        AppLog.Info("Creating desktop residency windows + tray");
        _trayFlyout = new TrayCommandFlyoutWindow(_viewModel);
        _taskbarCompanion = new TaskbarCompanionWindow(_viewModel);
        _taskbarCompanion.SetCarouselIntervalSeconds(_viewModel.CarouselIntervalSeconds);
        _taskbarCompanion.SetCarouselEnabled(_viewModel.CarouselEnabled);

        _edgeDrawer = new EdgeDrawerWindow(_viewModel);
        _trayIcon = new TrayIconManager(_viewModel);

        // Global hotkey uses its own dedicated HWND_MESSAGE window (independent of WorkspaceWindow lifetime)
        _hotKeyService = new GlobalHotKeyService();
        _hotKeyService.Triggered += () => Dispatcher.BeginInvoke(ToggleDesktopResidencyAndFlyout);
        if (_viewModel.GlobalHotKeyEnabled)
        {
            _hotKeyService.Register();
        }

        if (!startMinimized)
        {
            AppLog.Info("Showing WorkspaceWindow");
            _primaryWorkspace.Show();
            Win32WindowInterop.EnsureWindowOnVisibleScreen(_primaryWorkspace);
            Win32WindowInterop.BringToForeground(_primaryWorkspace);
        }

        if (_viewModel.TaskbarCompanionEnabled)
        {
            _taskbarCompanion.Show();
            ApplySavedTaskbarCompanionPosition(_viewModel.GetSettingsSnapshot());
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
            RestorePersistedDetachedWidgets();
            AppLog.Info("InitializeAsync done");
        }
        catch (Exception ex)
        {
            AppLog.Error("InitializeAsync failed", ex);
            _trayIcon?.ShowAlertToast("SSH Mon 初始化提示", ex.Message, isWarning: true);
        }
    }

    private void HandleSecondaryInstanceArgs(string[] args)
    {
        if (_isShuttingDown || _viewModel is null) return;

        bool startMinimized = args.Any(a => string.Equals(a, "--minimized", StringComparison.OrdinalIgnoreCase));
        string? deepLink = args.FirstOrDefault(a => a.StartsWith("sshmon://", StringComparison.OrdinalIgnoreCase));

        if (!startMinimized)
        {
            ActivatePrimaryWorkspaceWindow(_viewModel, openSftp: false);
        }

        if (!string.IsNullOrWhiteSpace(deepLink))
        {
            _ = _viewModel.HandleDeepLinkAsync(deepLink);
        }
    }

    private WorkspaceWindow CreateWorkspaceWindow(AppViewModel vm, bool isPrimary)
    {
        Guid windowId = isPrimary ? Guid.Empty : Guid.NewGuid();
        var win = new WorkspaceWindow(vm)
        {
            Tag = windowId
        };

        // Re-install App-owned owner-resolving dialog handlers so closing any window never leaks or crashes Owner
        InstallAppDialogHandlers(vm);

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
                _primaryWorkspace = _workspaceWindows.FirstOrDefault(w => w.Tag is Guid g && g == Guid.Empty)
                    ?? _workspaceWindows.FirstOrDefault();
            }

            if (!_isShuttingDown && windowId != Guid.Empty)
            {
                _ = vm.CloseTabsForWindowAsync(windowId);
            }

            // Guarantee dialog handlers never reference a closed WorkspaceWindow
            InstallAppDialogHandlers(vm);
        };

        _workspaceWindows.Add(win);
        if (isPrimary)
        {
            _primaryWorkspace = win;
        }
        return win;
    }

    private WorkspaceWindow ActivatePrimaryWorkspaceWindow(AppViewModel vm, bool openSftp)
    {
        _trayFlyout?.HideFlyout();

        if (_primaryWorkspace == null)
        {
            _primaryWorkspace = CreateWorkspaceWindow(vm, isPrimary: true);
        }

        if (openSftp)
        {
            vm.SetSftpVisible(true);
        }

        _primaryWorkspace.ShowWorkspaceSection(openSftp);
        if (!_primaryWorkspace.IsVisible) _primaryWorkspace.Show();
        if (_primaryWorkspace.WindowState == WindowState.Minimized) _primaryWorkspace.WindowState = WindowState.Normal;
        Win32WindowInterop.EnsureWindowOnVisibleScreen(_primaryWorkspace);
        Win32WindowInterop.BringToForeground(_primaryWorkspace);
        return _primaryWorkspace;
    }

    private void InstallAppDialogHandlers(AppViewModel vm)
    {
        vm.InteractiveAuthPromptHandler = req =>
            AuthPromptDialog.ShowPromptAsync(ResolveActiveDialogOwner(), req, vm.IsDarkTheme);
        vm.ServerEditorHandler = (existing, peerId) =>
            ShowServerEditorFromAppAsync(vm, existing, peerId);
    }

    private Window? ResolveActiveDialogOwner()
    {
        var active = _workspaceWindows.FirstOrDefault(w => w.IsActive && w.IsLoaded && w.IsVisible);
        if (active is not null) return active;

        if (_primaryWorkspace is { IsLoaded: true, IsVisible: true })
        {
            return _primaryWorkspace;
        }

        return _workspaceWindows.FirstOrDefault(w => w.IsLoaded && w.IsVisible);
    }

    private Task<(ServerDefinition Server, string? Password, bool Remember, bool ConnectNow, bool CompactWidget)?> ShowServerEditorFromAppAsync(
        AppViewModel vm,
        ServerDefinition? existing,
        string? preselectedPeerId)
    {
        var owner = ResolveActiveDialogOwner();
        bool? initialCompactWidget = existing is not null ? vm.GetHostCompactMode(existing.Id) : false;
        var dialog = new ServerEditorDialog(
            existing,
            vm.JumpChannels,
            vm.MeshStatus?.Peers,
            preselectedPeerId,
            vm.IsDarkTheme,
            initialCompactWidget);

        if (owner is not null)
        {
            dialog.Owner = owner;
            dialog.WindowStartupLocation = WindowStartupLocation.CenterOwner;
        }
        else
        {
            dialog.WindowStartupLocation = WindowStartupLocation.CenterScreen;
        }

        if (dialog.ShowDialog() == true && dialog.ResultServer is not null)
        {
            return Task.FromResult<(ServerDefinition, string?, bool, bool, bool)?>(
                (dialog.ResultServer, dialog.ResultPassword, dialog.RememberPassword, dialog.ConnectNow, dialog.CompactWidget));
        }

        return Task.FromResult<(ServerDefinition, string?, bool, bool, bool)?>(null);
    }

    private void WireShellEvents(AppViewModel vm)
    {
        vm.Hosts.CollectionChanged += OnHostsCollectionChanged;
        vm.PropertyChanged += OnViewModelPropertyChanged;

        vm.OnOpenWorkspace += (hostId, openSftp, newWindow) =>
        {
            Dispatcher.BeginInvoke(() =>
            {
                _trayFlyout?.HideFlyout();

                WorkspaceWindow target;
                if (newWindow || _primaryWorkspace == null)
                {
                    bool makePrimary = _primaryWorkspace == null;
                    target = CreateWorkspaceWindow(vm, isPrimary: makePrimary);
                }
                else
                {
                    target = _primaryWorkspace;
                }

                Guid ownerWindowId = target.Tag is Guid id ? id : Guid.Empty;
                if (openSftp)
                {
                    vm.SetSftpVisible(true);
                }

                target.ShowWorkspaceSection(openSftp);
                if (!target.IsVisible) target.Show();
                if (target.WindowState == WindowState.Minimized) target.WindowState = WindowState.Normal;
                Win32WindowInterop.EnsureWindowOnVisibleScreen(target);
                Win32WindowInterop.BringToForeground(target);

                if (hostId.HasValue && !openSftp)
                {
                    _ = vm.OpenTerminalTabAsync(
                        hostId.Value,
                        focus: true,
                        forceNewTab: newWindow,
                        ownerWindowId: ownerWindowId);
                }
            });
        };

        vm.OnOpenAdminSection += section =>
        {
            Dispatcher.BeginInvoke(() =>
            {
                _trayFlyout?.HideFlyout();

                if (_primaryWorkspace == null)
                {
                    _primaryWorkspace = CreateWorkspaceWindow(vm, isPrimary: true);
                }

                _primaryWorkspace.ShowAdminSection(section);
                if (!_primaryWorkspace.IsVisible) _primaryWorkspace.Show();
                if (_primaryWorkspace.WindowState == WindowState.Minimized) _primaryWorkspace.WindowState = WindowState.Normal;
                Win32WindowInterop.EnsureWindowOnVisibleScreen(_primaryWorkspace);
                Win32WindowInterop.BringToForeground(_primaryWorkspace);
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
            _viewModel?.SaveTaskbarCompanionPosition(null, null);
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
                if (_viewModel is not null)
                {
                    ApplySavedTaskbarCompanionPosition(_viewModel.GetSettingsSnapshot());
                }
                else
                {
                    _taskbarCompanion.PositionNearTaskbar();
                }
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
            _hotKeyService?.SetEnabled(enabled);
        });

        vm.OnThemeApplied += (_, isDark) => Dispatcher.BeginInvoke(() => ApplyThemeResources(isDark));

        vm.OnSendToast += (title, message) => Dispatcher.BeginInvoke(() =>
        {
            _trayIcon?.ShowAlertToast(title, message, isWarning: true);
        });

        vm.OnExitRequested += () => Dispatcher.BeginInvoke(() => _ = ShutdownGracefullyAsync());
    }

    private void OnViewModelPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (_viewModel is null) return;

        if (e.PropertyName == nameof(AppViewModel.CarouselEnabled))
        {
            Dispatcher.BeginInvoke(() => _taskbarCompanion?.SetCarouselEnabled(_viewModel.CarouselEnabled));
        }
        else if (e.PropertyName == nameof(AppViewModel.CarouselIntervalSeconds))
        {
            Dispatcher.BeginInvoke(() => _taskbarCompanion?.SetCarouselIntervalSeconds(_viewModel.CarouselIntervalSeconds));
        }
    }

    private void OnHostsCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        if (_viewModel is null || _isShuttingDown) return;

        Dispatcher.BeginInvoke(() =>
        {
            if (_viewModel is null || _isShuttingDown) return;
            var liveHostIds = new HashSet<Guid>(_viewModel.Hosts.Select(h => h.Id));
            foreach (var staleHostId in _detachedWidgets.Keys.Where(id => !liveHostIds.Contains(id)).ToList())
            {
                if (_detachedWidgets.TryGetValue(staleHostId, out var widget))
                {
                    widget.Close();
                }
            }
        });
    }

    private void ApplySavedTaskbarCompanionPosition(AppSettings settings)
    {
        if (_taskbarCompanion is null) return;
        if (settings.TaskbarCompanionLeft is double left && settings.TaskbarCompanionTop is double top
            && double.IsFinite(left) && double.IsFinite(top))
        {
            _taskbarCompanion.Left = left;
            _taskbarCompanion.Top = top;
            Win32WindowInterop.EnsureWindowOnVisibleScreen(_taskbarCompanion);
        }
        else
        {
            _taskbarCompanion.PositionNearTaskbar();
        }
    }

    private void RestorePersistedDetachedWidgets()
    {
        if (_viewModel is null || _viewModel.IsDemoMode) return;
        var settings = _viewModel.GetSettingsSnapshot();
        if (settings.DetachedHostIds.Count == 0) return;

        foreach (Guid hostId in settings.DetachedHostIds)
        {
            if (_viewModel.Hosts.Any(h => h.Id == hostId))
            {
                ShowDetachedWidget(hostId, isRestoring: true);
            }
        }
    }

    private void ToggleDesktopResidencyAndFlyout()
    {
        if (_trayFlyout == null) return;
        _trayFlyout.ToggleFlyout();
    }

    private void ShowDetachedWidget(Guid hostId, bool isRestoring = false)
    {
        if (_viewModel == null) return;
        if (_detachedWidgets.TryGetValue(hostId, out var existing))
        {
            existing.Show();
            Win32WindowInterop.EnsureWindowOnVisibleScreen(existing);
            Win32WindowInterop.BringToForeground(existing);
            return;
        }
        var host = _viewModel.Hosts.FirstOrDefault(h => h.Id == hostId);
        if (host == null) return;

        var placement = _viewModel.GetDetachedWidgetPlacement(hostId);
        var widget = new DetachedWidgetWindow(_viewModel, host)
        {
            IsMicroMode = placement?.IsMicroMode ?? _viewModel.GetHostCompactMode(hostId)
        };

        if (placement is not null)
        {
            widget.Topmost = placement.Topmost;
            widget.Opacity = placement.Opacity;
            if (placement.Left is double left && placement.Top is double top
                && double.IsFinite(left) && double.IsFinite(top))
            {
                widget.WindowStartupLocation = WindowStartupLocation.Manual;
                widget.Left = left;
                widget.Top = top;
            }
            else
            {
                widget.ResetPosition(_detachedWidgets.Count);
            }
        }
        else
        {
            widget.ResetPosition(_detachedWidgets.Count);
        }

        widget.Closed += (_, _) =>
        {
            if (_viewModel is not null && !_viewModel.IsDemoMode)
            {
                var finalPlacement = new DetachedWidgetPlacement
                {
                    Left = double.IsFinite(widget.Left) ? widget.Left : null,
                    Top = double.IsFinite(widget.Top) ? widget.Top : null,
                    IsMicroMode = widget.IsMicroMode,
                    Opacity = double.IsFinite(widget.Opacity) ? widget.Opacity : 0.96,
                    Topmost = widget.Topmost
                };
                _viewModel.SaveDetachedWidgetPlacement(hostId, finalPlacement);
            }

            _detachedWidgets.Remove(hostId);
            _viewModel?.SetDetachedCount(_detachedWidgets.Count);
            if (!_isShuttingDown)
            {
                _viewModel?.SetDetachedHostIds(_detachedWidgets.Keys);
            }
        };

        _detachedWidgets[hostId] = widget;
        widget.Show();
        Win32WindowInterop.EnsureWindowOnVisibleScreen(widget);
        _viewModel.SetDetachedCount(_detachedWidgets.Count);
        if (!isRestoring && !_isShuttingDown)
        {
            _viewModel.SetDetachedHostIds(_detachedWidgets.Keys);
        }
    }

    private void CollectAllDetachedWidgets()
    {
        foreach (var widget in _detachedWidgets.Values.ToList())
        {
            widget.Close();
        }
        _detachedWidgets.Clear();
        _viewModel?.SetDetachedCount(0);
        if (!_isShuttingDown)
        {
            _viewModel?.SetDetachedHostIds(Array.Empty<Guid>());
        }
    }

    private void ApplyThemeResources(bool isDark)
    {
        if (_lastAppliedDarkTheme != isDark)
        {
            _lastAppliedDarkTheme = isDark;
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
        }

        foreach (var win in _workspaceWindows)
        {
            Win32WindowInterop.ApplyWindows11Chrome(win, isDark, useAcrylic: false);
        }
    }

    private async Task ShutdownGracefullyAsync()
    {
        if (_isShuttingDown) return;
        _isShuttingDown = true;

        if (_viewModel is not null)
        {
            _viewModel.Hosts.CollectionChanged -= OnHostsCollectionChanged;
            _viewModel.PropertyChanged -= OnViewModelPropertyChanged;
        }

        _hotKeyService?.Dispose();
        _hotKeyService = null;

        _trayIcon?.Dispose();
        _trayIcon = null;

        _singleInstance?.Dispose();
        _singleInstance = null;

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
