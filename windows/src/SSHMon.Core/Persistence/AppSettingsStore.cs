using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using SSHMon.Core.Models;

namespace SSHMon.Core.Persistence;

/// <summary>
/// Persisted screen placement and mode for a detached desktop monitor widget window.
/// </summary>
public sealed record DetachedWidgetPlacement
{
    [JsonPropertyName("left")]
    public double? Left { get; init; }

    [JsonPropertyName("top")]
    public double? Top { get; init; }

    [JsonPropertyName("isMicroMode")]
    public bool IsMicroMode { get; init; }

    [JsonPropertyName("opacity")]
    public double Opacity { get; init; } = 0.96;

    [JsonPropertyName("topmost")]
    public bool Topmost { get; init; } = true;

    public DetachedWidgetPlacement Sanitize() => this with
    {
        Left = Left is double l && double.IsFinite(l) ? l : null,
        Top = Top is double t && double.IsFinite(t) ? t : null,
        Opacity = double.IsFinite(Opacity) ? Math.Clamp(Opacity, 0.5, 1.0) : 0.96
    };
}

/// <summary>
/// Persisted application settings document saved atomically to <c>%APPDATA%\SSHMon\settings.json</c>.
/// Credentials (passwords, key passphrases, tokens) are NEVER stored here.
/// </summary>
public sealed record AppSettings
{
    [JsonPropertyName("schemaVersion")]
    public int SchemaVersion { get; init; } = 1;

    [JsonPropertyName("servers")]
    public List<ServerDefinition> Servers { get; init; } = [];

    [JsonPropertyName("jumpChannels")]
    public List<JumpChannel> JumpChannels { get; init; } = [];

    [JsonPropertyName("defaultPanelPreferences")]
    public PanelPreferences DefaultPanelPreferences { get; init; } = new();

    [JsonPropertyName("hostPanelOverrides")]
    public Dictionary<Guid, PanelPreferences> HostPanelOverrides { get; init; } = [];

    [JsonPropertyName("dockPreferences")]
    public MonitorDockPreferences DockPreferences { get; init; } = new();

    [JsonPropertyName("alertRules")]
    public AlertRulesConfig AlertRules { get; init; } = new();

    [JsonPropertyName("meshServerUrl")]
    public string MeshServerUrl { get; init; } = "https://api.sshmon.com";

    [JsonPropertyName("cloudSnapshotSyncEnabled")]
    public bool CloudSnapshotSyncEnabled { get; init; } = true;

    [JsonPropertyName("preventSleepWhenConnector")]
    public bool PreventSleepWhenConnector { get; init; }

    [JsonPropertyName("sshDirectBypassTun")]
    public bool SshDirectBypassTun { get; init; } = true;

    [JsonPropertyName("detachedHostIds")]
    public List<Guid> DetachedHostIds { get; init; } = [];

    [JsonPropertyName("stripVisible")]
    public bool StripVisible { get; init; } = true;

    // Windows-only terminal, shell, and workspace layout preferences (not exported into macOS ConfigurationArchive)
    [JsonPropertyName("terminalThemeId")]
    public string TerminalThemeId { get; init; } = "adaptive";

    [JsonPropertyName("terminalFontFamily")]
    public string TerminalFontFamily { get; init; } = "auto";

    [JsonPropertyName("terminalFontSize")]
    public double TerminalFontSize { get; init; } = 13.0;

    [JsonPropertyName("copyOnSelect")]
    public bool CopyOnSelect { get; init; } = true;

    [JsonPropertyName("rightClickPaste")]
    public bool RightClickPaste { get; init; } = true;

    [JsonPropertyName("confirmMultilinePaste")]
    public bool ConfirmMultilinePaste { get; init; } = true;

    [JsonPropertyName("allowOsc52Clipboard")]
    public bool AllowOsc52Clipboard { get; init; } = true;

    [JsonPropertyName("altAsMetaKey")]
    public bool AltAsMetaKey { get; init; } = true;

    [JsonPropertyName("autoReconnect")]
    public bool AutoReconnect { get; init; } = true;

    [JsonPropertyName("antiIdleEnabled")]
    public bool AntiIdleEnabled { get; init; } = true;

    [JsonPropertyName("globalHotKeyEnabled")]
    public bool GlobalHotKeyEnabled { get; init; } = true;

    [JsonPropertyName("taskbarCompanionEnabled")]
    public bool TaskbarCompanionEnabled { get; init; } = true;

    [JsonPropertyName("edgeDrawerEnabled")]
    public bool EdgeDrawerEnabled { get; init; } = true;

    [JsonPropertyName("edgeDrawerDockMode")]
    public string EdgeDrawerDockMode { get; init; } = "OuterRight";

    [JsonPropertyName("workspaceLeft")]
    public double? WorkspaceLeft { get; init; }

    [JsonPropertyName("workspaceTop")]
    public double? WorkspaceTop { get; init; }

    [JsonPropertyName("workspaceWidth")]
    public double? WorkspaceWidth { get; init; }

    [JsonPropertyName("workspaceHeight")]
    public double? WorkspaceHeight { get; init; }

    [JsonPropertyName("workspaceMaximized")]
    public bool WorkspaceMaximized { get; init; }

    [JsonPropertyName("leftSidebarWidth")]
    public double LeftSidebarWidth { get; init; } = 210;

    [JsonPropertyName("rightMonitorWidth")]
    public double RightMonitorWidth { get; init; } = 272;

    [JsonPropertyName("sftpPaneWidth")]
    public double SftpPaneWidth { get; init; } = 260;

    [JsonPropertyName("leftSidebarCollapsed")]
    public bool LeftSidebarCollapsed { get; init; }

    [JsonPropertyName("rightMonitorCollapsed")]
    public bool RightMonitorCollapsed { get; init; }

    [JsonPropertyName("sftpPaneOpen")]
    public bool SftpPaneOpen { get; init; }

    [JsonPropertyName("taskbarCompanionLeft")]
    public double? TaskbarCompanionLeft { get; init; }

    [JsonPropertyName("taskbarCompanionTop")]
    public double? TaskbarCompanionTop { get; init; }

    [JsonPropertyName("detachedWidgetStates")]
    public Dictionary<Guid, DetachedWidgetPlacement> DetachedWidgetStates { get; init; } = [];

    public AppSettings Sanitize()
    {
        var defaultPrefs = (DefaultPanelPreferences ?? new PanelPreferences()).Sanitize() with { ClickThrough = false };
        var overrides = new Dictionary<Guid, PanelPreferences>();
        if (HostPanelOverrides is not null)
        {
            foreach (var (id, prefs) in HostPanelOverrides)
            {
                if (prefs is null)
                {
                    continue;
                }

                overrides[id] = prefs.Sanitize();
            }
        }

        var widgetStates = new Dictionary<Guid, DetachedWidgetPlacement>();
        if (DetachedWidgetStates is not null)
        {
            foreach (var (id, placement) in DetachedWidgetStates)
            {
                if (placement is null)
                {
                    continue;
                }

                widgetStates[id] = placement.Sanitize();
            }
        }

        return this with
        {
            Servers = Servers is null ? [] : Servers.Where(s => s is not null).ToList(),
            JumpChannels = JumpChannels is null ? [] : JumpChannels.Where(c => c is not null).ToList(),
            DefaultPanelPreferences = defaultPrefs,
            HostPanelOverrides = overrides,
            DockPreferences = (DockPreferences ?? new MonitorDockPreferences()).Sanitize(),
            AlertRules = (AlertRules ?? new AlertRulesConfig()).Sanitize(),
            MeshServerUrl = string.IsNullOrWhiteSpace(MeshServerUrl) || string.Equals(MeshServerUrl.Trim(), "https://mesh.sshmon.app", StringComparison.OrdinalIgnoreCase)
                ? "https://api.sshmon.com"
                : MeshServerUrl.Trim(),
            DetachedHostIds = DetachedHostIds is null ? [] : DetachedHostIds.Distinct().ToList(),
            TerminalThemeId = string.IsNullOrWhiteSpace(TerminalThemeId) ? "adaptive" : TerminalThemeId.Trim(),
            TerminalFontFamily = string.IsNullOrWhiteSpace(TerminalFontFamily) ? "auto" : TerminalFontFamily.Trim(),
            TerminalFontSize = double.IsFinite(TerminalFontSize) ? Math.Clamp(TerminalFontSize, 9.0, 28.0) : 13.0,
            EdgeDrawerDockMode = string.IsNullOrWhiteSpace(EdgeDrawerDockMode) ? "OuterRight" : EdgeDrawerDockMode.Trim(),
            WorkspaceLeft = WorkspaceLeft is double wl && double.IsFinite(wl) ? wl : null,
            WorkspaceTop = WorkspaceTop is double wt && double.IsFinite(wt) ? wt : null,
            WorkspaceWidth = WorkspaceWidth is double ww && double.IsFinite(ww) && ww >= 400 ? ww : null,
            WorkspaceHeight = WorkspaceHeight is double wh && double.IsFinite(wh) && wh >= 300 ? wh : null,
            LeftSidebarWidth = double.IsFinite(LeftSidebarWidth) ? Math.Clamp(LeftSidebarWidth, 140, 420) : 210,
            RightMonitorWidth = double.IsFinite(RightMonitorWidth) ? Math.Clamp(RightMonitorWidth, 200, 520) : 272,
            SftpPaneWidth = double.IsFinite(SftpPaneWidth) ? Math.Clamp(SftpPaneWidth, 180, 520) : 260,
            TaskbarCompanionLeft = TaskbarCompanionLeft is double tcl && double.IsFinite(tcl) ? tcl : null,
            TaskbarCompanionTop = TaskbarCompanionTop is double tct && double.IsFinite(tct) ? tct : null,
            DetachedWidgetStates = widgetStates
        };
    }

    public PanelPreferences GetEffectivePanelPreferences(Guid hostId) =>
        HostPanelOverrides.TryGetValue(hostId, out var custom) ? custom : DefaultPanelPreferences;

    public bool UsesDefaultPanelPreferences(Guid hostId) =>
        !HostPanelOverrides.ContainsKey(hostId);
}

/// <summary>
/// Thread-safe, atomic JSON persistence store for <see cref="AppSettings"/> under <c>%APPDATA%\SSHMon\</c>.
/// Protects against silent data wipes on transient file locks or corrupt JSON by retrying reads,
/// backing up corrupt files once to <c>.corrupt-&lt;timestamp&gt;</c>, and refusing to overwrite unreadable files.
/// </summary>
public sealed class AppSettingsStore
{
    private const int ReadRetryCount = 3;
    private const int ReadRetryBackoffMs = 40;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private readonly object _lock = new();
    private readonly string _settingsPath;
    private bool _loadFailedWithPreservedFile;
    private bool _corruptBackedUp;

    public string SettingsPath => _settingsPath;
    public bool LastLoadFailed => _loadFailedWithPreservedFile;
    public string? LastLoadError { get; private set; }

    public static string DefaultSettingsDirectory => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
        "SSHMon");

    public static string DefaultSettingsPath => Path.Combine(DefaultSettingsDirectory, "settings.json");

    public AppSettingsStore(string? settingsPath = null)
    {
        _settingsPath = settingsPath ?? DefaultSettingsPath;
    }

    public AppSettings Load()
    {
        lock (_lock)
        {
            try
            {
                return LoadStrictLocked();
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidDataException)
            {
                _loadFailedWithPreservedFile = true;
                LastLoadError = ex.Message;
                return new AppSettings().Sanitize();
            }
        }
    }

    public void Save(AppSettings settings) => Save(settings, overwriteOnLoadFailure: false);

    public void Save(AppSettings settings, bool overwriteOnLoadFailure)
    {
        var clean = settings.Sanitize();
        string json = JsonSerializer.Serialize(clean, JsonOptions);

        lock (_lock)
        {
            if (_loadFailedWithPreservedFile && !overwriteOnLoadFailure && File.Exists(_settingsPath))
            {
                throw new IOException(
                    "检测到原配置文件读取失败或已损坏，已保留原文件与备份，拒绝自动覆盖。请修复或明确重置配置。");
            }

            string? dir = Path.GetDirectoryName(_settingsPath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }

            string tempPath = _settingsPath + ".tmp-" + Guid.NewGuid().ToString("N")[..8];
            byte[] payload = new UTF8Encoding(false).GetBytes(json);
            try
            {
                using (var fs = new FileStream(tempPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 4096, FileOptions.WriteThrough))
                {
                    fs.Write(payload, 0, payload.Length);
                    fs.Flush(flushToDisk: true);
                }

                File.Move(tempPath, _settingsPath, overwrite: true);
                _loadFailedWithPreservedFile = false;
                LastLoadError = null;
            }
            catch
            {
                try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
                throw;
            }
        }
    }

    public AppSettings Update(Func<AppSettings, AppSettings> mutator)
    {
        lock (_lock)
        {
            // Strict load: throws on transient IO or corrupt JSON instead of silently wiping servers!
            var current = LoadStrictLocked();
            var updated = mutator(current).Sanitize();
            Save(updated);
            return updated;
        }
    }

    private AppSettings LoadStrictLocked()
    {
        string json;
        try
        {
            json = ReadAllTextWithRetry(_settingsPath);
        }
        catch (FileNotFoundException)
        {
            _loadFailedWithPreservedFile = false;
            LastLoadError = null;
            return new AppSettings().Sanitize();
        }
        catch (DirectoryNotFoundException)
        {
            _loadFailedWithPreservedFile = false;
            LastLoadError = null;
            return new AppSettings().Sanitize();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            _loadFailedWithPreservedFile = true;
            LastLoadError = ex.Message;
            throw;
        }

        if (string.IsNullOrWhiteSpace(json))
        {
            BackupCorruptFileLocked(_settingsPath);
            _loadFailedWithPreservedFile = true;
            LastLoadError = "配置文件内容为空。";
            throw new InvalidDataException("配置文件内容为空，已备份原文件以防覆盖。");
        }

        try
        {
            var parsed = JsonSerializer.Deserialize<AppSettings>(json, JsonOptions);
            if (parsed is null)
            {
                BackupCorruptFileLocked(_settingsPath);
                _loadFailedWithPreservedFile = true;
                LastLoadError = "配置文件反序列化为空对象。";
                throw new InvalidDataException("配置文件损坏（根对象为空），已备份原文件以防覆盖。");
            }

            _loadFailedWithPreservedFile = false;
            LastLoadError = null;
            return parsed.Sanitize();
        }
        catch (JsonException ex)
        {
            BackupCorruptFileLocked(_settingsPath);
            _loadFailedWithPreservedFile = true;
            LastLoadError = ex.Message;
            throw new InvalidDataException($"配置文件 JSON 已损坏：{ex.Message}", ex);
        }
    }

    private static string ReadAllTextWithRetry(string path)
    {
        IOException? lastIo = null;
        for (int attempt = 0; attempt < ReadRetryCount; attempt++)
        {
            try
            {
                using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                using var reader = new StreamReader(fs, Encoding.UTF8, detectEncodingFromByteOrderMarks: true);
                return reader.ReadToEnd();
            }
            catch (FileNotFoundException)
            {
                throw;
            }
            catch (DirectoryNotFoundException)
            {
                throw;
            }
            catch (IOException ex)
            {
                lastIo = ex;
                if (attempt + 1 < ReadRetryCount)
                {
                    Thread.Sleep(ReadRetryBackoffMs);
                }
            }
        }

        throw lastIo ?? new IOException($"无法读取配置文件：{path}");
    }

    private void BackupCorruptFileLocked(string path)
    {
        if (_corruptBackedUp || !File.Exists(path))
        {
            return;
        }

        try
        {
            string stamp = DateTimeOffset.UtcNow.ToString("yyyyMMdd-HHmmssfff", CultureInfo.InvariantCulture);
            string backupPath = $"{path}.corrupt-{stamp}";
            File.Copy(path, backupPath, overwrite: false);
            _corruptBackedUp = true;
        }
        catch
        {
            // Best effort backup; caller still refuses to overwrite original file
        }
    }

    public ConfigurationArchive ExportArchive(AppSettings settings)
    {
        var clean = settings.Sanitize();
        return new ConfigurationArchive
        {
            SchemaVersion = ConfigurationArchive.CurrentSchemaVersion,
            App = "SSH Mon",
            ExportedAt = DateTimeOffset.UtcNow,
            JumpChannels = [.. clean.JumpChannels],
            Servers = [.. clean.Servers],
            DefaultPanelPreferences = clean.DefaultPanelPreferences,
            DockPreferences = clean.DockPreferences
        };
    }

    public (AppSettings Updated, ConfigurationMergeResult MergeResult) ImportArchive(
        AppSettings current,
        ConfigurationArchive archive)
    {
        var merge = archive.MergeInto(current.Servers, current.JumpChannels);
        var updated = current with
        {
            Servers = [.. merge.Servers],
            JumpChannels = [.. merge.JumpChannels]
        };
        Save(updated);
        return (updated, merge);
    }
}
