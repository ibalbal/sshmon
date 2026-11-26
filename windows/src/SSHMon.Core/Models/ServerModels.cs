using System.Text.Json;
using System.Text.Json.Serialization;

namespace SSHMon.Core.Models;

/// <summary>
/// Validator for Mesh peer node identifiers. Matches macOS <c>MeshNodeIDValidator</c>.
/// </summary>
public static class MeshNodeIdValidator
{
    public static bool IsValid(string? raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return false;
        }

        if (System.Text.Encoding.UTF8.GetByteCount(raw) > 128 || raw.StartsWith('-'))
        {
            return false;
        }

        foreach (char c in raw)
        {
            bool allowed = (c >= 'a' && c <= 'z')
                || (c >= 'A' && c <= 'Z')
                || (c >= '0' && c <= '9')
                || c is '.' or '_' or ':' or '-';
            if (!allowed)
            {
                return false;
            }
        }

        return true;
    }
}

[JsonConverter(typeof(CamelCaseEnumJsonConverter<AuthenticationMethod>))]
public enum AuthenticationMethod
{
    Password,
    PrivateKey,
    Agent
}

[JsonConverter(typeof(CamelCaseEnumJsonConverter<SshAuthenticationMethod>))]
public enum SshAuthenticationMethod
{
    Automatic,
    Password,
    PrivateKey
}

/// <summary>
/// Per-server proxy-TUN bypass override for direct SSH connections, JSON-compatible with macOS <c>SSHTUNBypassPolicy</c>.
/// </summary>
[JsonConverter(typeof(CamelCaseEnumJsonConverter<SshTunBypassPolicy>))]
public enum SshTunBypassPolicy
{
    Inherit,
    Bypass,
    FollowSystem
}

[JsonConverter(typeof(CamelCaseEnumJsonConverter<PanelModule>))]
public enum PanelModule
{
    Cpu,
    Memory,
    Network,
    Disks,
    Containers,
    Processes
}

[JsonConverter(typeof(CamelCaseEnumJsonConverter<AppThemeMode>))]
public enum AppThemeMode
{
    System,
    Dark,
    Light
}

public enum WorkspaceColumnPlacement
{
    Leading,
    Center,
    Trailing
}

[JsonConverter(typeof(CamelCaseEnumJsonConverter<WorkspaceColumn>))]
public enum WorkspaceColumn
{
    Monitor,
    Terminal,
    Sftp
}

/// <summary>
/// Helper utilities for workspace column ordering, matching macOS <c>WorkspaceColumn</c>.
/// </summary>
public static class WorkspaceColumnOrder
{
    public static readonly IReadOnlyList<WorkspaceColumn> DefaultOrder =
        [WorkspaceColumn.Monitor, WorkspaceColumn.Terminal, WorkspaceColumn.Sftp];

    public static readonly IReadOnlyList<IReadOnlyList<WorkspaceColumn>> Presets =
    [
        [WorkspaceColumn.Monitor, WorkspaceColumn.Terminal, WorkspaceColumn.Sftp],
        [WorkspaceColumn.Monitor, WorkspaceColumn.Sftp, WorkspaceColumn.Terminal],
        [WorkspaceColumn.Sftp, WorkspaceColumn.Monitor, WorkspaceColumn.Terminal],
        [WorkspaceColumn.Terminal, WorkspaceColumn.Monitor, WorkspaceColumn.Sftp],
        [WorkspaceColumn.Terminal, WorkspaceColumn.Sftp, WorkspaceColumn.Monitor],
        [WorkspaceColumn.Sftp, WorkspaceColumn.Terminal, WorkspaceColumn.Monitor]
    ];

    public static string GetTitle(WorkspaceColumn column) => column switch
    {
        WorkspaceColumn.Monitor => "服务器信息",
        WorkspaceColumn.Terminal => "SSH 终端",
        WorkspaceColumn.Sftp => "SFTP 文件",
        _ => column.ToString()
    };

    public static string GetShortTitle(WorkspaceColumn column) => column switch
    {
        WorkspaceColumn.Monitor => "监控",
        WorkspaceColumn.Terminal => "终端",
        WorkspaceColumn.Sftp => "SFTP",
        _ => column.ToString()
    };

    public static string PresetTitle(IEnumerable<WorkspaceColumn>? order) =>
        string.Join(" · ", Normalize(order).Select(GetShortTitle));

    public static List<WorkspaceColumn> Normalize(IEnumerable<WorkspaceColumn>? raw)
    {
        var result = new List<WorkspaceColumn>(3);
        if (raw is not null)
        {
            foreach (var item in raw)
            {
                if (!result.Contains(item))
                {
                    result.Add(item);
                }
            }
        }

        foreach (var item in DefaultOrder)
        {
            if (!result.Contains(item))
            {
                result.Add(item);
            }
        }

        return result;
    }

    public static List<WorkspaceColumn> VisibleOrder(
        IEnumerable<WorkspaceColumn>? order,
        IReadOnlySet<WorkspaceColumn> active) =>
        Normalize(order).Where(active.Contains).ToList();

    public static List<WorkspaceColumn> Move(
        WorkspaceColumn column,
        int delta,
        IEnumerable<WorkspaceColumn>? order,
        IReadOnlySet<WorkspaceColumn> visible)
    {
        var current = Normalize(order);
        if (delta == 0)
        {
            return current;
        }

        var activeList = current.Where(visible.Contains).ToList();
        int visIndex = activeList.IndexOf(column);
        if (visIndex < 0)
        {
            return current;
        }

        int targetVisIndex = visIndex + (delta < 0 ? -1 : 1);
        if (targetVisIndex < 0 || targetVisIndex >= activeList.Count)
        {
            return current;
        }

        var neighbor = activeList[targetVisIndex];
        current.Remove(column);
        int neighborIndex = current.IndexOf(neighbor);
        if (neighborIndex < 0)
        {
            return Normalize(order);
        }

        current.Insert(delta < 0 ? neighborIndex : neighborIndex + 1, column);
        return current;
    }

    public static List<WorkspaceColumn> MoveToPlacement(
        WorkspaceColumn column,
        WorkspaceColumnPlacement placement,
        IEnumerable<WorkspaceColumn>? order)
    {
        var current = Normalize(order);
        current.Remove(column);
        switch (placement)
        {
            case WorkspaceColumnPlacement.Leading:
                current.Insert(0, column);
                break;
            case WorkspaceColumnPlacement.Center:
                current.Insert(Math.Min(1, current.Count), column);
                break;
            case WorkspaceColumnPlacement.Trailing:
                current.Add(column);
                break;
        }

        return current;
    }
}

/// <summary>
/// Reusable jump/bastion host metadata. Passwords and passphrases are never persisted here.
/// Compatible with macOS <c>SSHJumpChannel</c> JSON schema.
/// </summary>
public sealed record JumpChannel
{
    [JsonPropertyName("id")]
    public Guid Id { get; init; } = Guid.NewGuid();

    [JsonPropertyName("name")]
    public string Name { get; init; } = string.Empty;

    [JsonPropertyName("host")]
    public string Host { get; init; } = string.Empty;

    [JsonPropertyName("port")]
    public int Port { get; init; } = 22;

    [JsonPropertyName("username")]
    public string Username { get; init; } = string.Empty;

    [JsonPropertyName("authentication")]
    public SshAuthenticationMethod Authentication { get; init; } = SshAuthenticationMethod.Password;

    [JsonPropertyName("identityFile")]
    public string IdentityFile { get; init; } = string.Empty;

    [JsonIgnore]
    public string DisplayName => string.IsNullOrWhiteSpace(Name) ? Host : Name.Trim();

    public string? Validate()
    {
        if (string.IsNullOrWhiteSpace(Username))
        {
            return "请输入跳板用户名。";
        }

        string trimmedHost = (Host ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(trimmedHost))
        {
            return "请输入跳板服务器地址。";
        }

        if (trimmedHost.StartsWith('-') || ContainsInvalidHostChar(trimmedHost))
        {
            return "跳板地址不能以连字符开头，也不能包含空白字符。";
        }

        if (Port is < 1 or > 65535)
        {
            return "跳板端口应为 1–65535。";
        }

        if (Authentication == SshAuthenticationMethod.PrivateKey && string.IsNullOrWhiteSpace(IdentityFile))
        {
            return "请选择跳板私钥文件。";
        }

        return null;
    }

    internal static bool ContainsInvalidHostChar(string value)
    {
        foreach (char c in value)
        {
            if (char.IsWhiteSpace(c) || c == '\0' || c == '\r' || c == '\n')
            {
                return true;
            }
        }

        return false;
    }
}

/// <summary>
/// Connection metadata only. Credentials are deliberately excluded from persistence.
/// 100% JSON schema compatible with macOS <c>ServerDefinition</c>.
/// </summary>
public sealed record ServerDefinition
{
    [JsonPropertyName("id")]
    public Guid Id { get; init; } = Guid.NewGuid();

    [JsonPropertyName("name")]
    public string Name { get; init; } = string.Empty;

    [JsonPropertyName("host")]
    public string Host { get; init; } = string.Empty;

    [JsonPropertyName("port")]
    public int Port { get; init; } = 22;

    [JsonPropertyName("username")]
    public string Username { get; init; } = string.Empty;

    [JsonPropertyName("authentication")]
    public AuthenticationMethod Authentication { get; init; } = AuthenticationMethod.Agent;

    [JsonPropertyName("privateKeyPath")]
    public string PrivateKeyPath { get; init; } = string.Empty;

    [JsonPropertyName("usesSSHConfig")]
    public bool UsesSshConfig { get; init; } = true;

    private readonly int _connectionTimeoutSeconds = 30;

    [JsonPropertyName("connectionTimeoutSeconds")]
    public int ConnectionTimeoutSeconds
    {
        get => _connectionTimeoutSeconds;
        init => _connectionTimeoutSeconds = value is >= 5 and <= 300 ? value : 30;
    }

    [JsonPropertyName("jumpChannelID")]
    public Guid? JumpChannelId { get; init; }

    private readonly string? _peerNodeId;

    [JsonPropertyName("peerNodeID")]
    public string? PeerNodeId
    {
        get => _peerNodeId;
        init
        {
            string? trimmed = value?.Trim();
            _peerNodeId = string.IsNullOrEmpty(trimmed) ? null : trimmed;
        }
    }

    [JsonPropertyName("isPeerSelfHost")]
    public bool IsPeerSelfHost { get; init; }

    [JsonPropertyName("tunBypassPolicy")]
    public SshTunBypassPolicy TunBypassPolicy { get; init; } = SshTunBypassPolicy.Inherit;

    public bool ShouldBypassTun(bool globalSshDirectBypassTun)
    {
        if (JumpChannelId.HasValue || !string.IsNullOrWhiteSpace(PeerNodeId))
        {
            return false;
        }
        return TunBypassPolicy switch
        {
            SshTunBypassPolicy.Bypass => true,
            SshTunBypassPolicy.FollowSystem => false,
            _ => globalSshDirectBypassTun
        };
    }

    [JsonIgnore]
    public string DisplayName
    {
        get
        {
            string trimmedName = (Name ?? string.Empty).Trim();
            if (!string.IsNullOrEmpty(trimmedName))
            {
                return trimmedName;
            }

            string trimmedHost = (Host ?? string.Empty).Trim();
            if (!string.IsNullOrEmpty(trimmedHost))
            {
                return trimmedHost;
            }

            return PeerNodeId ?? Host ?? string.Empty;
        }
    }

    public bool HasSameAuthenticationTarget(ServerDefinition other) =>
        Id == other.Id
        && Host == other.Host
        && Port == other.Port
        && Username == other.Username
        && Authentication == other.Authentication
        && PrivateKeyPath == other.PrivateKeyPath
        && UsesSshConfig == other.UsesSshConfig
        && JumpChannelId == other.JumpChannelId
        && PeerNodeId == other.PeerNodeId
        && IsPeerSelfHost == other.IsPeerSelfHost;

    public string? Validate()
    {
        if (JumpChannelId.HasValue && PeerNodeId is not null)
        {
            return "不能同时选择 SSH 跳板通道与组网设备通道。";
        }

        if (IsPeerSelfHost && PeerNodeId is null)
        {
            return "直连对端本机模式必须指定组网节点。";
        }

        if (PeerNodeId is not null && !MeshNodeIdValidator.IsValid(PeerNodeId))
        {
            return "组网节点标识格式无效。";
        }

        string address = (Host ?? string.Empty).Trim();
        if (IsPeerSelfHost && PeerNodeId is not null)
        {
            if (!string.IsNullOrEmpty(address))
            {
                if (address.StartsWith('-') || JumpChannel.ContainsInvalidHostChar(address))
                {
                    return "地址不能以连字符开头，也不能包含空白字符。";
                }
            }

            if (Port is < 1 or > 65535)
            {
                return "端口应为 1–65535。";
            }

            if (ConnectionTimeoutSeconds is < 5 or > 300)
            {
                return "超时应为 5–300 秒。";
            }

            return null;
        }

        if (string.IsNullOrEmpty(address))
        {
            return "请输入服务器地址或 SSH Host 别名。";
        }

        if (address.StartsWith('-') || JumpChannel.ContainsInvalidHostChar(address))
        {
            return "地址不能以连字符开头，也不能包含空白字符。";
        }

        if (Port is < 1 or > 65535)
        {
            return "端口应为 1–65535。";
        }

        if (ConnectionTimeoutSeconds is < 5 or > 300)
        {
            return "SSH 超时应为 5–300 秒。";
        }

        if ((!UsesSshConfig || JumpChannelId.HasValue || PeerNodeId is not null)
            && string.IsNullOrWhiteSpace(Username))
        {
            if (JumpChannelId.HasValue)
            {
                return "通过跳板连接时请输入目标服务器用户名。";
            }

            if (PeerNodeId is not null)
            {
                return "通过组网设备连接时请输入目标服务器用户名。";
            }

            return "直接连接时请输入 Linux 用户名。";
        }

        if (Authentication == AuthenticationMethod.PrivateKey && string.IsNullOrWhiteSpace(PrivateKeyPath))
        {
            return "请选择私钥文件。";
        }

        return null;
    }
}

/// <summary>
/// Panel display and module preferences, JSON compatible with macOS <c>PanelPreferences</c>.
/// </summary>
public sealed record PanelPreferences
{
    public static readonly IReadOnlyList<PanelModule> AllModules =
    [
        PanelModule.Cpu,
        PanelModule.Memory,
        PanelModule.Network,
        PanelModule.Disks,
        PanelModule.Containers,
        PanelModule.Processes
    ];

    [JsonPropertyName("appearance")]
    public AppThemeMode Appearance { get; init; } = AppThemeMode.Dark;

    [JsonPropertyName("alwaysOnTop")]
    public bool AlwaysOnTop { get; init; } = true;

    [JsonPropertyName("allSpaces")]
    public bool AllSpaces { get; init; } = true;

    [JsonPropertyName("clickThrough")]
    public bool ClickThrough { get; init; }

    [JsonPropertyName("compact")]
    public bool Compact { get; init; }

    private readonly double _width = 320;

    [JsonPropertyName("width")]
    public double Width
    {
        get => _width;
        init => _width = double.IsFinite(value) ? Math.Clamp(value, 280, 440) : 320;
    }

    private readonly double _opacity = 0.96;

    [JsonPropertyName("opacity")]
    public double Opacity
    {
        get => _opacity;
        init => _opacity = double.IsFinite(value) ? Math.Clamp(value, 0.75, 1.0) : 0.96;
    }

    private readonly List<PanelModule> _moduleOrder = [.. AllModules];

    [JsonPropertyName("moduleOrder")]
    public List<PanelModule> ModuleOrder
    {
        get => _moduleOrder;
        init => _moduleOrder = NormalizeModules(value);
    }

    [JsonPropertyName("hiddenModules")]
    public HashSet<PanelModule> HiddenModules { get; init; } = [];

    private readonly List<WorkspaceColumn> _workspaceColumnOrder = [.. WorkspaceColumnOrder.DefaultOrder];

    [JsonPropertyName("workspaceColumnOrder")]
    public List<WorkspaceColumn> WorkspaceColumnOrderList
    {
        get => _workspaceColumnOrder;
        init => _workspaceColumnOrder = WorkspaceColumnOrder.Normalize(value);
    }

    public static List<PanelModule> NormalizeModules(IEnumerable<PanelModule>? raw)
    {
        var result = new List<PanelModule>(AllModules.Count);
        if (raw is not null)
        {
            foreach (var mod in raw)
            {
                if (!result.Contains(mod))
                {
                    result.Add(mod);
                }
            }
        }

        foreach (var mod in AllModules)
        {
            if (!result.Contains(mod))
            {
                result.Add(mod);
            }
        }

        return result;
    }

    public PanelPreferences Sanitize() => this with
    {
        Width = double.IsFinite(Width) ? Math.Clamp(Width, 280, 440) : 320,
        Opacity = double.IsFinite(Opacity) ? Math.Clamp(Opacity, 0.75, 1.0) : 0.96,
        ModuleOrder = NormalizeModules(ModuleOrder),
        HiddenModules = HiddenModules is null ? [] : new HashSet<PanelModule>(HiddenModules),
        WorkspaceColumnOrderList = WorkspaceColumnOrder.Normalize(WorkspaceColumnOrderList)
    };
}

/// <summary>
/// Monitor dock preferences, JSON compatible with macOS <c>MonitorDockPreferences</c>.
/// </summary>
public sealed record MonitorDockPreferences
{
    [JsonPropertyName("expanded")]
    public bool Expanded { get; init; } = true;

    [JsonPropertyName("carouselEnabled")]
    public bool CarouselEnabled { get; init; } = true;

    private readonly double _carouselInterval = 5;

    [JsonPropertyName("carouselInterval")]
    public double CarouselInterval
    {
        get => _carouselInterval;
        init => _carouselInterval = double.IsFinite(value) ? Math.Clamp(value, 2, 60) : 5;
    }

    [JsonPropertyName("hoverPreview")]
    public bool HoverPreview { get; init; } = true;

    [JsonPropertyName("selectedHostID")]
    public Guid? SelectedHostId { get; init; }

    [JsonPropertyName("favorites")]
    public HashSet<Guid> Favorites { get; init; } = [];

    [JsonPropertyName("rotationExcluded")]
    public HashSet<Guid> RotationExcluded { get; init; } = [];

    [JsonPropertyName("order")]
    public List<Guid> Order { get; init; } = [];

    public MonitorDockPreferences Sanitize()
    {
        var seen = new HashSet<Guid>();
        var dedupedOrder = new List<Guid>();
        if (Order is not null)
        {
            foreach (var id in Order)
            {
                if (seen.Add(id))
                {
                    dedupedOrder.Add(id);
                }
            }
        }

        return this with
        {
            CarouselInterval = double.IsFinite(CarouselInterval) ? Math.Clamp(CarouselInterval, 2, 60) : 5,
            Favorites = Favorites is null ? [] : new HashSet<Guid>(Favorites),
            RotationExcluded = RotationExcluded is null ? [] : new HashSet<Guid>(RotationExcluded),
            Order = dedupedOrder
        };
    }

    public List<Guid> OrderedIds(IEnumerable<Guid> ids)
    {
        var idList = ids.ToList();
        var known = new HashSet<Guid>(idList);
        var seen = new HashSet<Guid>();
        var merged = new List<Guid>(idList.Count);

        if (Order is not null)
        {
            foreach (var id in Order)
            {
                if (known.Contains(id) && seen.Add(id))
                {
                    merged.Add(id);
                }
            }
        }

        foreach (var id in idList)
        {
            if (known.Contains(id) && seen.Add(id))
            {
                merged.Add(id);
            }
        }

        var favorites = Favorites ?? [];
        var result = new List<Guid>(merged.Count);
        result.AddRange(merged.Where(favorites.Contains));
        result.AddRange(merged.Where(id => !favorites.Contains(id)));
        return result;
    }
}

/// <summary>
/// Persisted alert thresholds configuration.
/// </summary>
public sealed record AlertRulesConfig
{
    [JsonPropertyName("enabled")]
    public bool Enabled { get; init; } = true;

    [JsonPropertyName("cpuEnabled")]
    public bool CpuEnabled { get; init; } = true;

    [JsonPropertyName("cpuThreshold")]
    public double CpuThreshold { get; init; } = 90;

    [JsonPropertyName("memoryEnabled")]
    public bool MemoryEnabled { get; init; } = true;

    [JsonPropertyName("memoryThreshold")]
    public double MemoryThreshold { get; init; } = 90;

    [JsonPropertyName("diskEnabled")]
    public bool DiskEnabled { get; init; } = true;

    [JsonPropertyName("diskThreshold")]
    public double DiskThreshold { get; init; } = 90;

    [JsonPropertyName("consecutiveSamples")]
    public int ConsecutiveSamples { get; init; } = 3;

    [JsonPropertyName("cooldownSeconds")]
    public double CooldownSeconds { get; init; } = 300;

    [JsonPropertyName("maximumSampleAgeSeconds")]
    public double MaximumSampleAgeSeconds { get; init; } = 10;

    [JsonPropertyName("toastNotificationsEnabled")]
    public bool ToastNotificationsEnabled { get; init; } = true;

    public AlertRulesConfig Sanitize() => this with
    {
        CpuThreshold = double.IsFinite(CpuThreshold) ? Math.Clamp(CpuThreshold, 1, 100) : 90,
        MemoryThreshold = double.IsFinite(MemoryThreshold) ? Math.Clamp(MemoryThreshold, 1, 100) : 90,
        DiskThreshold = double.IsFinite(DiskThreshold) ? Math.Clamp(DiskThreshold, 1, 100) : 90,
        ConsecutiveSamples = Math.Clamp(ConsecutiveSamples, 1, 10_000),
        CooldownSeconds = double.IsFinite(CooldownSeconds) ? Math.Max(0, CooldownSeconds) : 300,
        MaximumSampleAgeSeconds = double.IsFinite(MaximumSampleAgeSeconds) && MaximumSampleAgeSeconds > 0
            ? MaximumSampleAgeSeconds
            : 10
    };
}

/// <summary>
/// Serializes and deserializes enums using camelCase strings (matching Swift <c>RawRepresentable</c>).
/// </summary>
public sealed class CamelCaseEnumJsonConverter<TEnum> : JsonConverter<TEnum>
    where TEnum : struct, Enum
{
    public override TEnum Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.String)
        {
            string? text = reader.GetString();
            if (!string.IsNullOrWhiteSpace(text) && Enum.TryParse<TEnum>(text, ignoreCase: true, out var parsed))
            {
                return parsed;
            }
        }
        else if (reader.TokenType == JsonTokenType.Number && reader.TryGetInt32(out int num))
        {
            if (Enum.IsDefined(typeof(TEnum), num))
            {
                return (TEnum)Enum.ToObject(typeof(TEnum), num);
            }
        }

        throw new JsonException($"Invalid value for enum {typeof(TEnum).Name}.");
    }

    public override void Write(Utf8JsonWriter writer, TEnum value, JsonSerializerOptions options)
    {
        string name = value.ToString();
        if (name.Length > 0)
        {
            name = char.ToLowerInvariant(name[0]) + name[1..];
        }

        writer.WriteStringValue(name);
    }
}
