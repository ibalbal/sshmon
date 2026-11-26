using System.Text;
using SSHMon.Core.Collectors;

namespace SSHMon.Core.Sftp;

public enum SftpErrorCode
{
    Disconnected,
    ProtocolViolation,
    RemoteStatus,
    LocalFileError,
    InvalidFileName,
    UnsupportedPeerDirect,
    LocalMeshDaemonOutdated,
    PeerDirectFailed,
    FileTooLargeForEditor,
    BinaryFileNotEditable,
    Cancelled
}

public sealed class SftpException : Exception
{
    public SftpErrorCode Code { get; }
    public uint? RemoteStatusCode { get; }

    public SftpException(SftpErrorCode code, string message, uint? remoteStatusCode = null, Exception? inner = null)
        : base(message, inner)
    {
        Code = code;
        RemoteStatusCode = remoteStatusCode;
    }

    public static SftpException Disconnected() => new(SftpErrorCode.Disconnected, "SFTP 连接已断开。");
    public static SftpException InvalidFileName(string reason) => new(SftpErrorCode.InvalidFileName, reason);
    public static SftpException FileTooLarge(ulong maxBytes) =>
        new(SftpErrorCode.FileTooLargeForEditor, $"文件超过在线快速编辑上限（{maxBytes / 1024} KiB），请下载到本地编辑。");
    public static SftpException BinaryNotEditable() =>
        new(SftpErrorCode.BinaryFileNotEditable, "该文件为二进制或非 UTF-8 文本格式，暂不支持在线文本编辑，请直接下载查看。");
    public static SftpException Cancelled() => new(SftpErrorCode.Cancelled, "传输已取消。");
    public static SftpException LocalFile(string detail, Exception? inner = null) =>
        new(SftpErrorCode.LocalFileError, $"本地文件读写失败：{detail}", inner: inner);
    public static SftpException RemoteFailure(string detail, uint statusCode = 4, Exception? inner = null) =>
        new(SftpErrorCode.RemoteStatus, $"远端文件操作失败：{SshOutputSanitizer.CleanSingleLine(detail)}", statusCode, inner);
}

public enum SftpEntryKind
{
    Directory,
    RegularFile,
    Symlink,
    Other
}

public enum UploadConflictResolution
{
    Overwrite,
    KeepBoth,
    Skip
}

public enum SftpTransferDirection
{
    Upload,
    Download
}

public enum SftpTransferStatus
{
    Queued,
    Running,
    Completed,
    Failed,
    Cancelled,
    Skipped
}

public sealed record SftpTransferProgress(
    Guid TaskId,
    SftpTransferDirection Direction,
    string LocalPath,
    string RemotePath,
    SftpTransferStatus Status,
    ulong BytesTransferred,
    ulong? TotalBytes,
    string? ErrorMessage = null,
    double? BytesPerSecond = null);

public sealed record SftpDirectoryEntry(
    string Name,
    string Path,
    SftpEntryKind Kind,
    bool TargetIsDirectory = false,
    ulong? Size = null,
    uint? Permissions = null,
    DateTimeOffset? ModifiedAt = null)
{
    public string Id => Path;
    public bool IsHidden => Name.StartsWith('.');
    public bool NavigatesAsDirectory => Kind == SftpEntryKind.Directory || TargetIsDirectory;

    public string PermissionText
    {
        get
        {
            if (!Permissions.HasValue)
            {
                return Kind == SftpEntryKind.Directory ? "drwxr-xr-x" : "-rw-r--r--";
            }

            uint mode = Permissions.Value;
            char typeChar = (mode & 0xF000) switch
            {
                0x4000 => 'd',
                0xA000 => 'l',
                _ => '-'
            };

            Span<char> chars = stackalloc char[10];
            chars[0] = typeChar;
            chars[1] = (mode & 0x0100) != 0 ? 'r' : '-';
            chars[2] = (mode & 0x0080) != 0 ? 'w' : '-';
            chars[3] = (mode & 0x0040) != 0 ? 'x' : '-';
            chars[4] = (mode & 0x0020) != 0 ? 'r' : '-';
            chars[5] = (mode & 0x0010) != 0 ? 'w' : '-';
            chars[6] = (mode & 0x0008) != 0 ? 'x' : '-';
            chars[7] = (mode & 0x0004) != 0 ? 'r' : '-';
            chars[8] = (mode & 0x0002) != 0 ? 'w' : '-';
            chars[9] = (mode & 0x0001) != 0 ? 'x' : '-';
            return new string(chars);
        }
    }

    public string OctalPermissions
    {
        get
        {
            uint low = (Permissions ?? (Kind == SftpEntryKind.Directory ? 0x1EDu : 0x1A4u)) & 0x0FFFu;
            string octal = Convert.ToString(low, 8);
            return low > 0x1FFu ? octal.PadLeft(4, '0') : octal.PadLeft(3, '0');
        }
    }

    public static uint? ParseOctalPermissions(string? raw)
    {
        string trimmed = (raw ?? string.Empty).Trim();
        if (trimmed.Length is < 3 or > 4)
        {
            return null;
        }

        foreach (char c in trimmed)
        {
            if (c is < '0' or > '7')
            {
                return null;
            }
        }

        uint value = Convert.ToUInt32(trimmed, 8);
        return value <= 0x0FFFu ? value : null;
    }

    public static string UniqueNonConflictingName(string originalName, IReadOnlySet<string> existingNames)
    {
        if (!existingNames.Contains(originalName))
        {
            return originalName;
        }

        string ext = System.IO.Path.GetExtension(originalName);
        string stem;
        string suffixDot;
        if (!string.IsNullOrEmpty(ext) && !string.Equals(originalName, ext, StringComparison.Ordinal))
        {
            stem = originalName[..^ext.Length];
            suffixDot = ext;
        }
        else
        {
            stem = originalName;
            suffixDot = string.Empty;
        }

        for (int index = 2; index <= 999; index++)
        {
            string candidate = $"{stem}-{index}{suffixDot}";
            if (!existingNames.Contains(candidate))
            {
                return candidate;
            }
        }

        return $"{stem}-{Guid.NewGuid().ToString("N")[..6]}{suffixDot}";
    }
}

/// <summary>
/// SFTP path normalization & validation supporting both POSIX (<c>/</c>) and Windows OpenSSH
/// (<c>/C:/Users/...</c>, <c>C:\Users\...</c>) path styles. Matches macOS <c>SFTPPath</c>.
/// </summary>
public static class SftpPath
{
    private static string NormalizeWindowsDriveInput(string trimmed)
    {
        if (trimmed.Length >= 2
            && IsAsciiLetter(trimmed[0])
            && trimmed[1] == ':'
            && (trimmed.Length == 2 || trimmed[2] is '/' or '\\'))
        {
            return "/" + trimmed.Replace('\\', '/');
        }

        if (trimmed.Length >= 3
            && trimmed[0] == '/'
            && IsAsciiLetter(trimmed[1])
            && trimmed[2] == ':')
        {
            return trimmed.Replace('\\', '/');
        }

        return trimmed;
    }

    private static bool IsAsciiLetter(char c) => (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');

    public static string Normalize(string? raw)
    {
        string trimmed = NormalizeWindowsDriveInput((raw ?? string.Empty).Trim());
        if (string.IsNullOrEmpty(trimmed))
        {
            return "/";
        }

        if (!trimmed.StartsWith('/'))
        {
            return trimmed;
        }

        var parts = new List<string>();
        foreach (string component in trimmed.Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            if (component == ".")
            {
                continue;
            }

            if (component == "..")
            {
                if (parts.Count > 0)
                {
                    parts.RemoveAt(parts.Count - 1);
                }
            }
            else
            {
                parts.Add(component);
            }
        }

        return parts.Count == 0 ? "/" : "/" + string.Join("/", parts);
    }

    public static string Join(string directory, string name)
    {
        string baseDir = Normalize(directory);
        string cleanName = (name ?? string.Empty).Trim('/');
        if (string.IsNullOrEmpty(cleanName))
        {
            return baseDir;
        }

        return baseDir == "/" ? $"/{cleanName}" : $"{baseDir}/{cleanName}";
    }

    public static string Parent(string path)
    {
        string norm = Normalize(path);
        if (norm == "/" || !norm.StartsWith('/'))
        {
            return "/";
        }

        int slash = norm.LastIndexOf('/');
        return slash <= 0 ? "/" : norm[..slash];
    }

    public static string FileName(string path)
    {
        string norm = Normalize(path);
        if (norm == "/")
        {
            return "/";
        }

        int slash = norm.LastIndexOf('/');
        return slash >= 0 ? norm[(slash + 1)..] : norm;
    }

    public static IReadOnlyList<(string Title, string Path)> Breadcrumbs(string path)
    {
        string norm = Normalize(path);
        var crumbs = new List<(string, string)> { ("/", "/") };
        if (norm == "/")
        {
            return crumbs;
        }

        var running = new StringBuilder();
        foreach (string part in norm.Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            running.Append('/').Append(part);
            crumbs.Add((part, running.ToString()));
        }

        return crumbs;
    }

    public static string ValidateSingleName(string? raw)
    {
        string trimmed = (raw ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            throw SftpException.InvalidFileName("请输入文件或文件夹名称。");
        }

        if (trimmed is "." or "..")
        {
            throw SftpException.InvalidFileName("名称不能为「.」或「..」。");
        }

        if (trimmed.Contains('/') || trimmed.Contains('\0'))
        {
            throw SftpException.InvalidFileName("名称不能包含斜杠「/」或空字符。");
        }

        if (Encoding.UTF8.GetByteCount(trimmed) > 255)
        {
            throw SftpException.InvalidFileName("名称长度不能超过 255 字节。");
        }

        return trimmed;
    }
}

public interface ISftpFileSystem
{
    bool IsConnected { get; }
    Task<string> GetRealPathAsync(string path, CancellationToken cancellationToken = default);
    Task<IReadOnlyList<SftpDirectoryEntry>> ListDirectoryAsync(string directoryPath, CancellationToken cancellationToken = default);
    Task CreateDirectoryAsync(string remotePath, uint permissions = 0x1ED, CancellationToken cancellationToken = default);
    Task RenameAsync(string oldPath, string newPath, bool overwrite = false, CancellationToken cancellationToken = default);
    Task SetPermissionsAsync(string remotePath, uint permissions, CancellationToken cancellationToken = default);
    Task DeleteFileAsync(string remotePath, CancellationToken cancellationToken = default);
    Task DeleteDirectoryRecursiveAsync(string remotePath, int maxDepth = 32, CancellationToken cancellationToken = default);
    Task<(string Text, uint? Permissions)> ReadTextFileAsync(string remotePath, ulong maxBytes = SftpService.MaxEditableTextBytes, CancellationToken cancellationToken = default);
    Task WriteTextFileAsync(string text, string remotePath, uint? permissions = null, CancellationToken cancellationToken = default);
    Task<Guid> EnqueueUploadAsync(string localPath, string remoteDirectory, UploadConflictResolution conflictResolution = UploadConflictResolution.Overwrite, Action<SftpTransferProgress>? onProgress = null, CancellationToken cancellationToken = default);
    Task<Guid> EnqueueDownloadAsync(string remotePath, string localPath, Action<SftpTransferProgress>? onProgress = null, CancellationToken cancellationToken = default);

    Task<IReadOnlyList<Guid>> EnqueueUploadDirectoryAsync(
        string localDirectoryPath,
        string remoteParentDirectory,
        UploadConflictResolution conflictResolution = UploadConflictResolution.Overwrite,
        Action<SftpTransferProgress>? onProgress = null,
        CancellationToken cancellationToken = default) =>
        throw new NotSupportedException("当前 SFTP 实现不支持递归上传目录。");

    Task<IReadOnlyList<Guid>> EnqueueDownloadDirectoryAsync(
        string remoteDirectoryPath,
        string localParentDirectory,
        Action<SftpTransferProgress>? onProgress = null,
        CancellationToken cancellationToken = default) =>
        throw new NotSupportedException("当前 SFTP 实现不支持递归下载目录。");
}
