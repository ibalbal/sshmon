using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using SSHMon.Core.Models;

namespace SSHMon.Core.Persistence;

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
    public string MeshServerUrl { get; init; } = "https://mesh.sshmon.app";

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

    public AppSettings Sanitize()
    {
        var defaultPrefs = (DefaultPanelPreferences ?? new PanelPreferences()).Sanitize() with { ClickThrough = false };
        var overrides = new Dictionary<Guid, PanelPreferences>();
        if (HostPanelOverrides is not null)
        {
            foreach (var (id, prefs) in HostPanelOverrides)
            {
                overrides[id] = prefs.Sanitize();
            }
        }

        return this with
        {
            Servers = Servers ?? [],
            JumpChannels = JumpChannels ?? [],
            DefaultPanelPreferences = defaultPrefs,
            HostPanelOverrides = overrides,
            DockPreferences = (DockPreferences ?? new MonitorDockPreferences()).Sanitize(),
            AlertRules = (AlertRules ?? new AlertRulesConfig()).Sanitize(),
            MeshServerUrl = string.IsNullOrWhiteSpace(MeshServerUrl) ? "https://mesh.sshmon.app" : MeshServerUrl.Trim(),
            DetachedHostIds = DetachedHostIds is null ? [] : DetachedHostIds.Distinct().ToList()
        };
    }

    public PanelPreferences GetEffectivePanelPreferences(Guid hostId) =>
        HostPanelOverrides.TryGetValue(hostId, out var custom) ? custom : DefaultPanelPreferences;

    public bool UsesDefaultPanelPreferences(Guid hostId) =>
        !HostPanelOverrides.ContainsKey(hostId);
}

/// <summary>
/// Thread-safe, atomic JSON persistence store for <see cref="AppSettings"/> under <c>%APPDATA%\SSHMon\</c>.
/// </summary>
public sealed class AppSettingsStore
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private readonly object _lock = new();
    private readonly string _settingsPath;

    public string SettingsPath => _settingsPath;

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
            if (!File.Exists(_settingsPath))
            {
                return new AppSettings().Sanitize();
            }

            try
            {
                string json = File.ReadAllText(_settingsPath, Encoding.UTF8);
                var parsed = JsonSerializer.Deserialize<AppSettings>(json, JsonOptions);
                return (parsed ?? new AppSettings()).Sanitize();
            }
            catch
            {
                return new AppSettings().Sanitize();
            }
        }
    }

    public void Save(AppSettings settings)
    {
        var clean = settings.Sanitize();
        string json = JsonSerializer.Serialize(clean, JsonOptions);

        lock (_lock)
        {
            string? dir = Path.GetDirectoryName(_settingsPath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }

            string tempPath = _settingsPath + ".tmp-" + Guid.NewGuid().ToString("N")[..8];
            File.WriteAllText(tempPath, json, new UTF8Encoding(false));
            File.Move(tempPath, _settingsPath, overwrite: true);
        }
    }

    public AppSettings Update(Func<AppSettings, AppSettings> mutator)
    {
        lock (_lock)
        {
            var current = Load();
            var updated = mutator(current).Sanitize();
            Save(updated);
            return updated;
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
