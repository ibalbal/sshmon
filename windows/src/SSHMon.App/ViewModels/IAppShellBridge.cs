using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Threading.Tasks;
using SSHMon.Core.Collectors;
using SSHMon.Core.Mesh;
using SSHMon.Core.Models;
using SSHMon.Core.Persistence;

namespace SSHMon.App.ViewModels;

/// <summary>
/// Shared UI contract between WorkspaceWindow (Agent 4A) and Desktop Residency / Admin Views (Agent 4B)
/// so both modules compile cleanly and stay strictly decoupled.
/// </summary>
public interface IHostCardState : INotifyPropertyChanged
{
    Guid Id { get; }
    ServerDefinition Server { get; }
    string DisplayName { get; }
    string RouteSummary { get; }
    string OsSummary { get; }
    bool IsOnline { get; }
    bool IsConnecting { get; }
    bool HasAlert { get; }
    bool HostKeyChanged { get; }
    bool IsStarred { get; }
    string AlertMessage { get; }
    string DiagnosticMessage { get; }
    bool HasDiagnostic { get; }
    int? RttMs { get; }
    string RttTone { get; }
    string SampleAgeText { get; }
    bool IsStale { get; }
    double? CpuPercent { get; }
    double? MemoryPercent { get; }
    double? DiskPercent { get; }
    double? TemperatureCelsius { get; }
    double? NetworkUpBps { get; }
    double? NetworkDownBps { get; }
    string CpuText { get; }
    string MemoryText { get; }
    string MemoryRatioText { get; }
    string SwapText { get; }
    string NetworkUpText { get; }
    string NetworkDownText { get; }
    string DiskText { get; }
    string DiskIoText { get; }
    string RttText { get; }
    string LoadText { get; }
    IReadOnlyList<double?> CpuHistory60s { get; }
    IReadOnlyList<double?> NetUpHistory60s { get; }
    IReadOnlyList<double?> NetDownHistory60s { get; }
    IReadOnlyList<double?> DiskReadHistory60s { get; }
    IReadOnlyList<double?> DiskWriteHistory60s { get; }
    IReadOnlyList<double> PerCoreCpuPercents { get; }
    MetricsSnapshot? LatestSnapshot { get; }
}

public sealed record AlertTimelineItem(
    DateTimeOffset Timestamp,
    string HostName,
    string Message,
    bool IsResolved);

public interface IAppShellBridge : INotifyPropertyChanged
{
    bool IsDemoMode { get; }
    bool IsDarkTheme { get; }
    AppThemeMode ThemeMode { get; set; }
    string SelectedTerminalThemeId { get; set; }
    string TerminalFontFamily { get; set; }
    double TerminalFontSize { get; set; }
    bool CopyOnSelect { get; set; }
    bool RightClickPaste { get; set; }
    bool ConfirmMultilinePaste { get; set; }
    bool AllowOsc52Clipboard { get; set; }
    bool AltAsMetaKey { get; set; }
    bool AutoReconnect { get; set; }
    bool AntiIdleEnabled { get; set; }
    bool LaunchAtStartup { get; set; }
    bool GlobalHotKeyEnabled { get; set; }
    bool TaskbarCompanionEnabled { get; set; }
    bool EdgeDrawerEnabled { get; set; }
    string EdgeDrawerDockMode { get; set; } // "OuterRight" | "OuterLeft" | "PrimaryRight"
    bool CarouselEnabled { get; set; }
    int CarouselIntervalSeconds { get; set; }
    IReadOnlyList<WorkspaceColumn> WorkspaceColumnOrderList { get; set; }
    bool ClickThroughEnabled { get; set; }
    bool PreventSleepEnabled { get; set; }
    bool CloudSyncEnabled { get; set; }
    bool SshDirectBypassTun { get; set; }

    AlertRulesConfig AlertRules { get; }
    ObservableCollection<IHostCardState> Hosts { get; }
    ObservableCollection<JumpChannel> JumpChannels { get; }
    ObservableCollection<AlertTimelineItem> AlertEvents { get; }
    MeshDaemonStatus? MeshStatus { get; }
    string HistoryDatabasePath { get; }
    string HistoryStatusSummary { get; }
    string BackupStatusMessage { get; }

    int OnlineCount { get; }
    int AlertCount { get; }
    int DetachedCount { get; }

    void OpenWorkspace(Guid? hostId = null, bool openSftp = false, bool newWindow = false);
    void OpenAdminSection(string section); // "mesh" | "jump" | "alerts" | "settings"
    void ToggleFlyoutCenter();
    void ToggleDesktopResidency();
    void ShowDetachedWidget(Guid hostId);
    void CollectAllDetachedWidgets();
    void RestoreAllClickThrough();
    void ResetAllWindowPositions();
    void RequestExitApplication();

    Task StartMonitoringAsync(Guid hostId);
    Task StopMonitoringAsync(Guid hostId);
    bool GetHostCompactMode(Guid hostId);
    Task SaveServerAsync(ServerDefinition server, string? password, bool rememberPassword, bool connectNow);
    Task SaveServerAsync(ServerDefinition server, string? password, bool rememberPassword, bool connectNow, bool? compactWidget);
    Task DeleteServerAsync(Guid hostId);
    Task ResetHostTrustAsync(Guid hostId);
    Task ForgetServerCredentialsAsync(Guid hostId);
    Task RunCommandInTerminalAsync(Guid hostId, string command, bool execute);
    Task<IReadOnlyList<BasicHistorySample>> QueryHistoryAsync(Guid hostId, TimeSpan window);

    Task SaveJumpChannelAsync(JumpChannel channel);
    Task DeleteJumpChannelAsync(Guid channelId);
    Task<(bool Success, string Message)> TestJumpChannelAsync(JumpChannel channel);
    Task ResetJumpTrustAsync(JumpChannel channel);
    Task ForgetJumpCredentialsAsync(JumpChannel channel);

    Task RefreshMeshStatusAsync();
    Task<(bool Ok, string Message)> LoginMeshAsync(string serverUrl, string username, string password, string? totp, string deviceName, bool isRegister);
    Task LogoutMeshAsync();
    Task<(bool Ok, string Message)> UpdateMeshSelfPolicyAsync(MeshNodeSelfPolicy policy);
    Task<(bool Ok, string Message, string? ShareCode)> CreateMeshShareAsync(bool allowMetrics, bool allowPty, bool allowSubnet, int maxUses);
    Task<(bool Ok, string Message)> RedeemMeshShareAsync(string serverUrl, string code);
    Task<(bool Ok, string Message)> RevokeMeshShareOrGrantAsync(string id, bool isGrant);
    Task<(bool Ok, string Message)> PingMeshPeerAsync(string nodeId);
    Task<(bool Ok, string Message)> UpgradeMeshPeerDirectAsync(string nodeId);
    Task<(bool Ok, string Message)> TrustMeshPeerKeyAsync(string nodeId);
    Task<(bool Ok, string Message)> ApproveMeshNodeAsync(string nodeId, bool approved);
    Task<(bool Ok, string Message)> UpdateMeshNetPreferencesAsync(MeshNetPreferences prefs);
    Task<(bool Ok, string Message)> AddPeerSelfAsServerAsync(MeshPeerRuntimeStatus peer);
    void AddPeerSelfAsServer(MeshPeerRuntimeStatus peer);
    void BeginAddServerViaPeer(string peerNodeId);

    void UpdateAlertRules(Action<AlertRulesConfig> update);
    void ReplaceAlertRules(AlertRulesConfig next);
    void SendTestToastNotification();
    void ExportConfigurationInteractive();
    void ImportConfigurationInteractive();
    void ApplyTheme(AppThemeMode mode);

    AppSettings GetSettingsSnapshot();
    void SaveWorkspaceLayout(
        double? left,
        double? top,
        double? width,
        double? height,
        bool maximized,
        double leftSidebarWidth,
        double rightMonitorWidth,
        double sftpPaneWidth,
        bool leftCollapsed,
        bool rightCollapsed,
        bool sftpOpen);
    void SaveTaskbarCompanionPosition(double? left, double? top);
    void SaveDetachedWidgetPlacement(Guid hostId, DetachedWidgetPlacement placement);
    DetachedWidgetPlacement? GetDetachedWidgetPlacement(Guid hostId);
}
