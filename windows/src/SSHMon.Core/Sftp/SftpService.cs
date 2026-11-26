using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using Renci.SshNet;
using Renci.SshNet.Sftp;
using SSHMon.Core.Ssh;

namespace SSHMon.Core.Sftp;

/// <summary>
/// Full SFTP file operations service built on <see cref="SftpClient"/> (SSH.NET),
/// featuring 20,000-entry directory listing with bounded symlink resolution, an 8-concurrency
/// queued transfer scheduler with upload conflict strategies, online UTF-8 text editing (≤512 KiB,
/// binary rejection, atomic temp+rename writeback), and symlink-safe recursive deletion.
/// </summary>
public sealed class SftpService : ISftpFileSystem, IAsyncDisposable
{
    public const int MaxDirectoryEntries = 20_000;
    public const int SymlinkResolutionConcurrency = 12;
    public const int MaxConcurrentTransfers = 8;
    public const ulong MaxEditableTextBytes = 512 * 1024;
    private const int TransferBufferBytes = 65_536;

    private static readonly UTF8Encoding StrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    private readonly SshMultiplexedClient? _ownedMultiplexed;
    private readonly SftpClient _client;
    private readonly SemaphoreSlim _transferSlots = new(MaxConcurrentTransfers, MaxConcurrentTransfers);
    private readonly ConcurrentDictionary<Guid, CancellationTokenSource> _activeTransfers = new();
    private readonly ConcurrentDictionary<Guid, Task> _activeTransferTasks = new();
    private int _disposed;

    public bool IsConnected => Volatile.Read(ref _disposed) == 0 && _client.IsConnected;

    /// <summary>
    /// Converts a POSIX permission bitmask (e.g. <c>0x1ED</c> for 0755, <c>0x1A4</c> for 0644,
    /// <c>0x3FF</c> for 01777) into SSH.NET's decimal-encoded octal <see cref="short"/> format
    /// (<c>755</c>, <c>644</c>, <c>1777</c>) expected by <see cref="SftpClient.ChangePermissions"/>.
    /// </summary>
    internal static short ToSshNetOctalMode(uint posixMode)
    {
        uint m = posixMode & 0x0FFFu;
        return (short)(((m >> 9) & 7u) * 1000u + ((m >> 6) & 7u) * 100u + ((m >> 3) & 7u) * 10u + (m & 7u));
    }

    public SftpService(SftpClient client, SshMultiplexedClient? ownedMultiplexed = null)
    {
        _client = client;
        _ownedMultiplexed = ownedMultiplexed;
    }

    public static async Task<SftpService> ConnectAsync(
        SshConnectionFactory factory,
        SshConnectionOptions options,
        SshInteractionHandler? interaction = null,
        CancellationToken cancellationToken = default)
    {
        var mux = await factory.ConnectAsync(
            options with { Profile = SshSessionProfile.Interactive },
            interaction,
            cancellationToken).ConfigureAwait(false);
        try
        {
            var sftp = await mux.CreateConnectedSftpClientAsync(cancellationToken).ConfigureAwait(false);
            return new SftpService(sftp, ownedMultiplexed: mux);
        }
        catch
        {
            await mux.DisposeAsync().ConfigureAwait(false);
            throw;
        }
    }

    public static async Task<SftpService> ConnectReusingAsync(
        SshMultiplexedClient existingClient,
        CancellationToken cancellationToken = default)
    {
        if (!existingClient.IsConnected)
        {
            throw SftpException.Disconnected();
        }

        var sftp = await existingClient.CreateConnectedSftpClientAsync(cancellationToken).ConfigureAwait(false);
        return new SftpService(sftp, ownedMultiplexed: null);
    }

    public async Task<string> GetRealPathAsync(string path, CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string resolved = await Task.Run(() =>
        {
            string candidate = string.IsNullOrWhiteSpace(path) || path == "." ? _client.WorkingDirectory : path;
            return SftpPath.Normalize(candidate);
        }, cancellationToken).ConfigureAwait(false);
        return resolved;
    }

    public async Task<IReadOnlyList<SftpDirectoryEntry>> ListDirectoryAsync(
        string directoryPath,
        CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string normalizedDir = SftpPath.Normalize(directoryPath);

        var rawItems = await Task.Run(() =>
        {
            var items = new List<ISftpFile>();
            foreach (var file in _client.ListDirectory(normalizedDir))
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (file.Name is "." or ".." || string.IsNullOrEmpty(file.Name))
                {
                    continue;
                }

                items.Add(file);
                if (items.Count >= MaxDirectoryEntries)
                {
                    break;
                }
            }

            return items;
        }, cancellationToken).ConfigureAwait(false);

        // Resolve symlink targets concurrently in bounded batches (up to 12 in flight)
        var symlinkTargets = new ConcurrentDictionary<int, (bool IsDir, ulong? Size)>();
        var symlinkIndices = new List<int>();
        for (int i = 0; i < rawItems.Count; i++)
        {
            if (rawItems[i].IsSymbolicLink)
            {
                symlinkIndices.Add(i);
            }
        }

        if (symlinkIndices.Count > 0)
        {
            using var gate = new SemaphoreSlim(SymlinkResolutionConcurrency, SymlinkResolutionConcurrency);
            var tasks = symlinkIndices.Select(async idx =>
            {
                await gate.WaitAsync(cancellationToken).ConfigureAwait(false);
                try
                {
                    string fullPath = SftpPath.Join(normalizedDir, rawItems[idx].Name);
                    await Task.Run(() =>
                    {
                        try
                        {
                            var attrs = _client.GetAttributes(fullPath);
                            symlinkTargets[idx] = (attrs.IsDirectory, attrs.IsDirectory ? null : (ulong)Math.Max(0, attrs.Size));
                        }
                        catch
                        {
                            // Broken symlink — keep as non-directory symlink
                        }
                    }, cancellationToken).ConfigureAwait(false);
                }
                finally
                {
                    gate.Release();
                }
            });
            await Task.WhenAll(tasks).ConfigureAwait(false);
        }

        var entries = new List<SftpDirectoryEntry>(rawItems.Count);
        for (int i = 0; i < rawItems.Count; i++)
        {
            var file = rawItems[i];
            string fullPath = SftpPath.Join(normalizedDir, file.Name);
            SftpEntryKind kind = file.IsDirectory
                ? SftpEntryKind.Directory
                : file.IsSymbolicLink
                    ? SftpEntryKind.Symlink
                    : file.IsRegularFile
                        ? SftpEntryKind.RegularFile
                        : SftpEntryKind.Other;

            bool targetIsDir = false;
            ulong? resolvedSize = file.Length >= 0 ? (ulong)file.Length : null;
            if (symlinkTargets.TryGetValue(i, out var resolved))
            {
                targetIsDir = resolved.IsDir;
                if (resolved.Size.HasValue)
                {
                    resolvedSize = resolved.Size;
                }
            }

            entries.Add(new SftpDirectoryEntry(
                Name: file.Name,
                Path: fullPath,
                Kind: kind,
                TargetIsDirectory: targetIsDir,
                Size: resolvedSize,
                Permissions: ExtractPermissions(file.Attributes, kind),
                ModifiedAt: file.LastWriteTimeUtc == default ? null : new DateTimeOffset(DateTime.SpecifyKind(file.LastWriteTimeUtc, DateTimeKind.Utc))));
        }

        return entries;
    }

    public async Task CreateDirectoryAsync(
        string remotePath,
        uint permissions = 0x1ED,
        CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string norm = SftpPath.Normalize(remotePath);
        await Task.Run(() =>
        {
            _client.CreateDirectory(norm);
            try
            {
                _client.ChangePermissions(norm, ToSshNetOctalMode(permissions));
            }
            catch
            {
                // Non-fatal on servers that restrict chmod
            }
        }, cancellationToken).ConfigureAwait(false);
    }

    public async Task RenameAsync(
        string oldPath,
        string newPath,
        bool overwrite = false,
        CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string src = SftpPath.Normalize(oldPath);
        string dst = SftpPath.Normalize(newPath);
        if (string.Equals(src, dst, StringComparison.Ordinal))
        {
            return;
        }

        await Task.Run(() =>
        {
            if (overwrite && _client.Exists(dst))
            {
                try
                {
                    _client.RenameFile(src, dst, isPosix: true);
                    return;
                }
                catch (Exception ex) when (IsPosixRenameUnsupported(ex) && _client.IsConnected && _client.Exists(src))
                {
                    _client.DeleteFile(dst);
                    _client.RenameFile(src, dst, isPosix: false);
                    return;
                }
            }

            _client.RenameFile(src, dst, isPosix: false);
        }, cancellationToken).ConfigureAwait(false);
    }

    public async Task SetPermissionsAsync(
        string remotePath,
        uint permissions,
        CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string norm = SftpPath.Normalize(remotePath);
        await Task.Run(() => _client.ChangePermissions(norm, ToSshNetOctalMode(permissions)), cancellationToken).ConfigureAwait(false);
    }

    public async Task DeleteFileAsync(string remotePath, CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string norm = SftpPath.Normalize(remotePath);
        await Task.Run(() => _client.DeleteFile(norm), cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Recursively deletes a remote directory without EVER following symbolic links (including the root path itself).
    /// Lists children directly without the UI 20,000-entry cap or per-symlink stat RPCs.
    /// </summary>
    public async Task DeleteDirectoryRecursiveAsync(
        string remotePath,
        int maxDepth = 32,
        CancellationToken cancellationToken = default)
    {
        if (maxDepth < 0)
        {
            throw SftpException.RemoteFailure("目录层级过深，已中止递归删除。");
        }

        cancellationToken.ThrowIfCancellationRequested();
        EnsureConnected();
        string norm = SftpPath.Normalize(remotePath);
        if (norm == "/")
        {
            throw SftpException.RemoteFailure("不允许递归删除根目录「/」。");
        }

        await Task.Run(() =>
        {
            // Inspect root without following symlinks so deleting a symlink-to-directory only unlinks the symlink!
            if (IsPathSymlinkOrNonDirectory(norm))
            {
                _client.DeleteFile(norm);
                return;
            }

            DeleteDirectoryRecursiveSync(norm, maxDepth, cancellationToken);
        }, cancellationToken).ConfigureAwait(false);
    }

    private bool IsPathSymlinkOrNonDirectory(string normalizedPath)
    {
        string parent = SftpPath.Parent(normalizedPath);
        string name = SftpPath.FileName(normalizedPath);
        try
        {
            foreach (var entry in _client.ListDirectory(parent))
            {
                if (string.Equals(entry.Name, name, StringComparison.Ordinal))
                {
                    return entry.IsSymbolicLink || !entry.IsDirectory;
                }
            }
        }
        catch
        {
            // Fall back to GetAttributes if parent directory cannot be enumerated
        }

        try
        {
            var attrs = _client.GetAttributes(normalizedPath);
            return attrs.IsSymbolicLink || !attrs.IsDirectory;
        }
        catch
        {
            return false;
        }
    }

    private void DeleteDirectoryRecursiveSync(string normalizedDir, int remainingDepth, CancellationToken ct)
    {
        if (remainingDepth < 0)
        {
            throw SftpException.RemoteFailure("目录层级过深，已中止递归删除。");
        }

        ct.ThrowIfCancellationRequested();
        EnsureConnected();

        foreach (var file in _client.ListDirectory(normalizedDir))
        {
            ct.ThrowIfCancellationRequested();
            if (file.Name is "." or ".." || string.IsNullOrEmpty(file.Name))
            {
                continue;
            }

            string childPath = SftpPath.Join(normalizedDir, file.Name);
            // Never follow symlinks when deleting recursively!
            if (!file.IsSymbolicLink && file.IsDirectory)
            {
                DeleteDirectoryRecursiveSync(childPath, remainingDepth - 1, ct);
            }
            else
            {
                _client.DeleteFile(childPath);
            }
        }

        _client.DeleteDirectory(normalizedDir);
    }

    /// <summary>
    /// Reads a UTF-8 text file for online editing (≤ 512 KiB). Rejects NUL bytes and invalid UTF-8.
    /// </summary>
    public async Task<(string Text, uint? Permissions)> ReadTextFileAsync(
        string remotePath,
        ulong maxBytes = MaxEditableTextBytes,
        CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string norm = SftpPath.Normalize(remotePath);

        return await Task.Run(() =>
        {
            var attrs = _client.GetAttributes(norm);
            if (attrs.Size > 0 && (ulong)attrs.Size > maxBytes)
            {
                throw SftpException.FileTooLarge(maxBytes);
            }

            using var stream = _client.OpenRead(norm);
            using var ms = new MemoryStream();
            byte[] buf = new byte[32_768];
            int read;
            while ((read = stream.Read(buf, 0, buf.Length)) > 0)
            {
                cancellationToken.ThrowIfCancellationRequested();
                if ((ulong)(ms.Length + read) > maxBytes)
                {
                    throw SftpException.FileTooLarge(maxBytes);
                }

                if (Array.IndexOf(buf, (byte)0, 0, read) >= 0)
                {
                    throw SftpException.BinaryNotEditable();
                }

                ms.Write(buf, 0, read);
            }

            string decoded;
            try
            {
                decoded = StrictUtf8.GetString(ms.ToArray());
            }
            catch (DecoderFallbackException)
            {
                throw SftpException.BinaryNotEditable();
            }

            return (decoded, ExtractPermissions(attrs, SftpEntryKind.RegularFile));
        }, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Writes UTF-8 text atomically using a hidden temp sibling file + POSIX rename,
    /// falling back to direct write ONLY when still connected and temp creation or rename is
    /// restricted by permissions/bind-mount/unsupported posix-rename (never on disconnect or disk-full/quota errors).
    /// </summary>
    public async Task WriteTextFileAsync(
        string text,
        string remotePath,
        uint? permissions = null,
        CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string norm = SftpPath.Normalize(remotePath);
        byte[] payload = new UTF8Encoding(false).GetBytes(text);
        uint perms = (permissions ?? 0x1A4u) & 0x0FFFu;

        string parent = SftpPath.Parent(norm);
        string baseName = SftpPath.FileName(norm);
        string tempRemote = SftpPath.Join(parent, $".{baseName}.sshmon-tmp-{Guid.NewGuid().ToString("N")[..8]}");

        await Task.Run(() =>
        {
            bool tempOpened = false;
            bool tempWriteCompleted = false;
            try
            {
                using (var stream = _client.Open(tempRemote, FileMode.Create, FileAccess.Write))
                {
                    tempOpened = true;
                    int offset = 0;
                    while (offset < payload.Length)
                    {
                        cancellationToken.ThrowIfCancellationRequested();
                        int chunk = Math.Min(TransferBufferBytes, payload.Length - offset);
                        stream.Write(payload, offset, chunk);
                        offset += chunk;
                    }

                    stream.Flush();
                    tempWriteCompleted = true;
                }

                try
                {
                    _client.ChangePermissions(tempRemote, ToSshNetOctalMode(perms));
                }
                catch
                {
                    // Ignore chmod errors on restricted filesystems
                }

                _client.RenameFile(tempRemote, norm, isPosix: true);
                return;
            }
            catch (OperationCanceledException)
            {
                try { if (_client.IsConnected) _client.DeleteFile(tempRemote); } catch { }
                throw SftpException.Cancelled();
            }
            catch (Exception ex) when (CanFallbackToDirectWrite(ex, tempOpened, tempWriteCompleted))
            {
                try { if (_client.IsConnected) _client.DeleteFile(tempRemote); } catch { }
            }
            catch
            {
                try { if (_client.IsConnected) _client.DeleteFile(tempRemote); } catch { }
                throw;
            }

            // Fallback to direct in-place write only when connection is intact and failure wasn't space/quota/mid-write
            EnsureConnected();
            WriteBytesDirect(norm, payload, perms, cancellationToken);
        }, cancellationToken).ConfigureAwait(false);
    }

    private bool CanFallbackToDirectWrite(Exception ex, bool tempOpened, bool tempWriteCompleted)
    {
        if (!IsConnected)
        {
            return false;
        }

        // If temp file opened and failed mid-write (likely ENOSPC / quota / transport failure),
        // NEVER truncate the original target file via FileMode.Create!
        if (tempOpened && !tempWriteCompleted)
        {
            return false;
        }

        if (ex is Renci.SshNet.Common.SshConnectionException
            or Renci.SshNet.Common.SshOperationTimeoutException
            or TimeoutException
            or IOException
            or ObjectDisposedException)
        {
            return false;
        }

        string combined = $"{ex.Message} {ex.InnerException?.Message}";
        if (combined.Contains("no space", StringComparison.OrdinalIgnoreCase)
            || combined.Contains("enospc", StringComparison.OrdinalIgnoreCase)
            || combined.Contains("disk full", StringComparison.OrdinalIgnoreCase)
            || combined.Contains("quota", StringComparison.OrdinalIgnoreCase)
            || combined.Contains("edquot", StringComparison.OrdinalIgnoreCase)
            || combined.Contains("file too large", StringComparison.OrdinalIgnoreCase)
            || combined.Contains("efbig", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        return true;
    }

    private static bool IsPosixRenameUnsupported(Exception ex)
    {
        if (ex is NotSupportedException)
        {
            return true;
        }

        if (ex is Renci.SshNet.Common.SftpPermissionDeniedException
            or Renci.SshNet.Common.SftpPathNotFoundException
            or Renci.SshNet.Common.SshConnectionException
            or ObjectDisposedException)
        {
            return false;
        }

        string msg = ex.Message ?? string.Empty;
        return msg.Contains("posix-rename", StringComparison.OrdinalIgnoreCase)
            || msg.Contains("unsupported", StringComparison.OrdinalIgnoreCase)
            || msg.Contains("not supported", StringComparison.OrdinalIgnoreCase)
            || msg.Contains("operation unsupported", StringComparison.OrdinalIgnoreCase);
    }

    private void WriteBytesDirect(string remotePath, byte[] payload, uint perms, CancellationToken ct)
    {
        using (var stream = _client.Open(remotePath, FileMode.Create, FileAccess.Write))
        {
            int offset = 0;
            while (offset < payload.Length)
            {
                ct.ThrowIfCancellationRequested();
                int chunk = Math.Min(TransferBufferBytes, payload.Length - offset);
                stream.Write(payload, offset, chunk);
                offset += chunk;
            }

            stream.Flush();
        }

        try
        {
            _client.ChangePermissions(remotePath, ToSshNetOctalMode(perms));
        }
        catch
        {
            // Ignore chmod errors on restricted filesystems
        }
    }

    /// <summary>
    /// Enqueues an upload into the 8-concurrency transfer scheduler, applying the requested conflict policy.
    /// </summary>
    public Task<Guid> EnqueueUploadAsync(
        string localPath,
        string remoteDirectory,
        UploadConflictResolution conflictResolution = UploadConflictResolution.Overwrite,
        Action<SftpTransferProgress>? onProgress = null,
        CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string normalizedDir = SftpPath.Normalize(remoteDirectory);
        string fileName = SftpPath.ValidateSingleName(Path.GetFileName(localPath));
        string initialRemote = SftpPath.Join(normalizedDir, fileName);

        var taskId = Guid.NewGuid();
        var taskCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        _activeTransfers[taskId] = taskCts;

        onProgress?.Invoke(new SftpTransferProgress(
            taskId, SftpTransferDirection.Upload, localPath, initialRemote, SftpTransferStatus.Queued, 0, null));

        var transferTask = RunTransferAsync(taskId, async ct =>
        {
            var localInfo = new FileInfo(localPath);
            if (!localInfo.Exists)
            {
                throw SftpException.LocalFile("本地文件不存在。");
            }

            ulong totalBytes = (ulong)localInfo.Length;
            string targetRemote = await ResolveUploadTargetAsync(normalizedDir, fileName, conflictResolution, ct).ConfigureAwait(false);
            if (targetRemote == string.Empty)
            {
                onProgress?.Invoke(new SftpTransferProgress(
                    taskId, SftpTransferDirection.Upload, localPath, initialRemote, SftpTransferStatus.Skipped, 0, totalBytes));
                return;
            }

            onProgress?.Invoke(new SftpTransferProgress(
                taskId, SftpTransferDirection.Upload, localPath, targetRemote, SftpTransferStatus.Running, 0, totalBytes));

            ulong sent = 0;
            var sw = Stopwatch.StartNew();
            await Task.Run(() =>
            {
                using var localStream = File.OpenRead(localPath);
                using var remoteStream = _client.Open(targetRemote, FileMode.Create, FileAccess.Write);
                byte[] buffer = new byte[TransferBufferBytes];
                int read;
                while ((read = localStream.Read(buffer, 0, buffer.Length)) > 0)
                {
                    ct.ThrowIfCancellationRequested();
                    remoteStream.Write(buffer, 0, read);
                    sent += (ulong)read;
                    double? speed = sw.Elapsed.TotalSeconds >= 0.05 ? sent / sw.Elapsed.TotalSeconds : null;
                    onProgress?.Invoke(new SftpTransferProgress(
                        taskId, SftpTransferDirection.Upload, localPath, targetRemote, SftpTransferStatus.Running, sent, totalBytes, BytesPerSecond: speed));
                }

                remoteStream.Flush();
            }, ct).ConfigureAwait(false);

            double? finalSpeed = sw.Elapsed.TotalSeconds > 0 ? sent / sw.Elapsed.TotalSeconds : null;
            onProgress?.Invoke(new SftpTransferProgress(
                taskId, SftpTransferDirection.Upload, localPath, targetRemote, SftpTransferStatus.Completed, sent, totalBytes, BytesPerSecond: finalSpeed));
        }, SftpTransferDirection.Upload, localPath, initialRemote, onProgress, taskCts);
        _activeTransferTasks[taskId] = transferTask;

        return Task.FromResult(taskId);
    }

    /// <summary>
    /// Enqueues a download into the 8-concurrency transfer scheduler using atomic part-file write + move.
    /// </summary>
    public Task<Guid> EnqueueDownloadAsync(
        string remotePath,
        string localPath,
        Action<SftpTransferProgress>? onProgress = null,
        CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string normalizedRemote = SftpPath.Normalize(remotePath);

        var taskId = Guid.NewGuid();
        var taskCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        _activeTransfers[taskId] = taskCts;

        onProgress?.Invoke(new SftpTransferProgress(
            taskId, SftpTransferDirection.Download, localPath, normalizedRemote, SftpTransferStatus.Queued, 0, null));

        var transferTask = RunTransferAsync(taskId, async ct =>
        {
            ulong? totalBytes = null;
            ulong received = 0;
            string? localParent = Path.GetDirectoryName(localPath);
            if (!string.IsNullOrEmpty(localParent))
            {
                Directory.CreateDirectory(localParent);
            }

            string tempPath = Path.Combine(
                localParent ?? ".",
                $".{Path.GetFileName(localPath)}.sshmon-part-{Guid.NewGuid().ToString("N")[..8]}");

            var sw = Stopwatch.StartNew();
            try
            {
                await Task.Run(() =>
                {
                    try
                    {
                        var attrs = _client.GetAttributes(normalizedRemote);
                        if (attrs.Size >= 0)
                        {
                            totalBytes = (ulong)attrs.Size;
                        }
                    }
                    catch
                    {
                    }

                    onProgress?.Invoke(new SftpTransferProgress(
                        taskId, SftpTransferDirection.Download, localPath, normalizedRemote, SftpTransferStatus.Running, 0, totalBytes));

                    using var remoteStream = _client.OpenRead(normalizedRemote);
                    using var localStream = File.Create(tempPath);
                    byte[] buffer = new byte[TransferBufferBytes];
                    int read;
                    while ((read = remoteStream.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        ct.ThrowIfCancellationRequested();
                        localStream.Write(buffer, 0, read);
                        received += (ulong)read;
                        double? speed = sw.Elapsed.TotalSeconds >= 0.05 ? received / sw.Elapsed.TotalSeconds : null;
                        onProgress?.Invoke(new SftpTransferProgress(
                            taskId, SftpTransferDirection.Download, localPath, normalizedRemote, SftpTransferStatus.Running, received, totalBytes, BytesPerSecond: speed));
                    }

                    localStream.Flush();
                }, ct).ConfigureAwait(false);

                File.Move(tempPath, localPath, overwrite: true);
                double? finalSpeed = sw.Elapsed.TotalSeconds > 0 ? received / sw.Elapsed.TotalSeconds : null;
                onProgress?.Invoke(new SftpTransferProgress(
                    taskId, SftpTransferDirection.Download, localPath, normalizedRemote, SftpTransferStatus.Completed, received, totalBytes ?? received, BytesPerSecond: finalSpeed));
            }
            catch
            {
                try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
                throw;
            }
        }, SftpTransferDirection.Download, localPath, normalizedRemote, onProgress, taskCts);
        _activeTransferTasks[taskId] = transferTask;

        return Task.FromResult(taskId);
    }

    /// <summary>
    /// Recursively creates remote subdirectories and enqueues all regular files inside a local directory.
    /// Reparse points / symlinks are skipped to avoid directory traversal loops.
    /// </summary>
    public async Task<IReadOnlyList<Guid>> EnqueueUploadDirectoryAsync(
        string localDirectoryPath,
        string remoteParentDirectory,
        UploadConflictResolution conflictResolution = UploadConflictResolution.Overwrite,
        Action<SftpTransferProgress>? onProgress = null,
        CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        if (string.IsNullOrWhiteSpace(localDirectoryPath) || !Directory.Exists(localDirectoryPath))
        {
            throw SftpException.LocalFile("本地目录不存在。");
        }

        string trimmedLocal = localDirectoryPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        string dirName = SftpPath.ValidateSingleName(Path.GetFileName(trimmedLocal));
        string remoteRoot = SftpPath.Join(SftpPath.Normalize(remoteParentDirectory), dirName);

        var taskIds = new List<Guid>();
        await EnqueueUploadDirectoryCoreAsync(
            new DirectoryInfo(trimmedLocal),
            remoteRoot,
            conflictResolution,
            onProgress,
            taskIds,
            remainingDepth: 32,
            cancellationToken).ConfigureAwait(false);
        return taskIds;
    }

    private async Task EnqueueUploadDirectoryCoreAsync(
        DirectoryInfo localDir,
        string remoteDir,
        UploadConflictResolution conflictResolution,
        Action<SftpTransferProgress>? onProgress,
        List<Guid> taskIds,
        int remainingDepth,
        CancellationToken ct)
    {
        if (remainingDepth < 0)
        {
            throw SftpException.LocalFile("本地目录层级过深，已中止递归上传。");
        }

        ct.ThrowIfCancellationRequested();
        EnsureConnected();
        await EnsureRemoteDirectoryExistsAsync(remoteDir, ct).ConfigureAwait(false);

        foreach (var file in localDir.EnumerateFiles())
        {
            ct.ThrowIfCancellationRequested();
            if ((file.Attributes & FileAttributes.ReparsePoint) != 0)
            {
                continue;
            }

            Guid id = await EnqueueUploadAsync(file.FullName, remoteDir, conflictResolution, onProgress, ct).ConfigureAwait(false);
            taskIds.Add(id);
        }

        foreach (var subDir in localDir.EnumerateDirectories())
        {
            ct.ThrowIfCancellationRequested();
            if ((subDir.Attributes & FileAttributes.ReparsePoint) != 0)
            {
                continue;
            }

            string validSub = SftpPath.ValidateSingleName(subDir.Name);
            string remoteSub = SftpPath.Join(remoteDir, validSub);
            await EnqueueUploadDirectoryCoreAsync(subDir, remoteSub, conflictResolution, onProgress, taskIds, remainingDepth - 1, ct).ConfigureAwait(false);
        }
    }

    private async Task EnsureRemoteDirectoryExistsAsync(string remotePath, CancellationToken ct)
    {
        string norm = SftpPath.Normalize(remotePath);
        await Task.Run(() =>
        {
            if (!_client.Exists(norm))
            {
                _client.CreateDirectory(norm);
                try
                {
                    _client.ChangePermissions(norm, ToSshNetOctalMode(0x1EDu));
                }
                catch
                {
                }
            }
        }, ct).ConfigureAwait(false);
    }

    /// <summary>
    /// Recursively creates local subdirectories and enqueues all regular files inside a remote directory.
    /// Symbolic links are skipped and every local target path is verified to remain inside the destination root.
    /// </summary>
    public async Task<IReadOnlyList<Guid>> EnqueueDownloadDirectoryAsync(
        string remoteDirectoryPath,
        string localParentDirectory,
        Action<SftpTransferProgress>? onProgress = null,
        CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string normRemote = SftpPath.Normalize(remoteDirectoryPath);
        string folderName = normRemote == "/"
            ? "root"
            : SftpPath.ValidateSingleName(SftpPath.FileName(normRemote));

        string localRoot = Path.GetFullPath(Path.Combine(localParentDirectory, folderName));
        Directory.CreateDirectory(localRoot);

        var taskIds = new List<Guid>();
        await EnqueueDownloadDirectoryCoreAsync(
            normRemote,
            localRoot,
            localRoot,
            onProgress,
            taskIds,
            remainingDepth: 32,
            cancellationToken).ConfigureAwait(false);
        return taskIds;
    }

    private async Task EnqueueDownloadDirectoryCoreAsync(
        string remoteDir,
        string localDir,
        string localRootFull,
        Action<SftpTransferProgress>? onProgress,
        List<Guid> taskIds,
        int remainingDepth,
        CancellationToken ct)
    {
        if (remainingDepth < 0)
        {
            throw SftpException.RemoteFailure("远端目录层级过深，已中止递归下载。");
        }

        ct.ThrowIfCancellationRequested();
        EnsureConnected();

        var children = await Task.Run(() =>
        {
            var list = new List<(string Name, bool IsDirectory, bool IsRegularFile)>();
            foreach (var file in _client.ListDirectory(remoteDir))
            {
                ct.ThrowIfCancellationRequested();
                if (file.Name is "." or ".." || string.IsNullOrEmpty(file.Name) || file.IsSymbolicLink)
                {
                    continue;
                }

                list.Add((file.Name, file.IsDirectory, file.IsRegularFile));
            }

            return list;
        }, ct).ConfigureAwait(false);

        foreach (var (name, isDirectory, isRegularFile) in children)
        {
            ct.ThrowIfCancellationRequested();
            string safeName = SftpPath.ValidateSingleName(name);
            string childRemote = SftpPath.Join(remoteDir, safeName);
            string childLocal = EnsurePathInsideRoot(localRootFull, Path.Combine(localDir, safeName));

            if (isDirectory)
            {
                Directory.CreateDirectory(childLocal);
                await EnqueueDownloadDirectoryCoreAsync(childRemote, childLocal, localRootFull, onProgress, taskIds, remainingDepth - 1, ct).ConfigureAwait(false);
            }
            else if (isRegularFile)
            {
                Guid id = await EnqueueDownloadAsync(childRemote, childLocal, onProgress, ct).ConfigureAwait(false);
                taskIds.Add(id);
            }
        }
    }

    internal static string EnsurePathInsideRoot(string rootFullPath, string candidatePath)
    {
        string normalizedRoot = Path.GetFullPath(rootFullPath).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        string fullCandidate = Path.GetFullPath(candidatePath);
        string prefix = normalizedRoot + Path.DirectorySeparatorChar;
        if (!fullCandidate.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
        {
            throw SftpException.InvalidFileName($"检测到不安全的路径穿越名称：{candidatePath}");
        }

        return fullCandidate;
    }

    public bool CancelTransfer(Guid taskId)
    {
        if (_activeTransfers.TryGetValue(taskId, out var cts))
        {
            try { cts.Cancel(); } catch { }
            return true;
        }

        return false;
    }

    private async Task<string> ResolveUploadTargetAsync(
        string remoteDir,
        string fileName,
        UploadConflictResolution strategy,
        CancellationToken ct)
    {
        string candidate = SftpPath.Join(remoteDir, fileName);
        bool exists = await Task.Run(() => _client.Exists(candidate), ct).ConfigureAwait(false);
        if (!exists || strategy == UploadConflictResolution.Overwrite)
        {
            return candidate;
        }

        if (strategy == UploadConflictResolution.Skip)
        {
            return string.Empty;
        }

        // KeepBoth
        var entries = await ListDirectoryAsync(remoteDir, ct).ConfigureAwait(false);
        var existingNames = new HashSet<string>(entries.Select(e => e.Name), StringComparer.Ordinal);
        string unique = SftpDirectoryEntry.UniqueNonConflictingName(fileName, existingNames);
        return SftpPath.Join(remoteDir, unique);
    }

    private async Task RunTransferAsync(
        Guid taskId,
        Func<CancellationToken, Task> work,
        SftpTransferDirection direction,
        string localPath,
        string remotePath,
        Action<SftpTransferProgress>? onProgress,
        CancellationTokenSource cts)
    {
        bool acquired = false;
        try
        {
            await _transferSlots.WaitAsync(cts.Token).ConfigureAwait(false);
            acquired = true;
            await work(cts.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            onProgress?.Invoke(new SftpTransferProgress(
                taskId, direction, localPath, remotePath, SftpTransferStatus.Cancelled, 0, null));
        }
        catch (ObjectDisposedException)
        {
            onProgress?.Invoke(new SftpTransferProgress(
                taskId, direction, localPath, remotePath, SftpTransferStatus.Cancelled, 0, null));
        }
        catch (Exception ex)
        {
            onProgress?.Invoke(new SftpTransferProgress(
                taskId, direction, localPath, remotePath, SftpTransferStatus.Failed, 0, null, ex.Message));
        }
        finally
        {
            if (acquired)
            {
                try { _transferSlots.Release(); } catch (ObjectDisposedException) { }
            }

            _activeTransfers.TryRemove(taskId, out _);
            _activeTransferTasks.TryRemove(taskId, out _);
            cts.Dispose();
        }
    }

    private void EnsureConnected()
    {
        if (!IsConnected)
        {
            throw SftpException.Disconnected();
        }
    }

    private static uint ExtractPermissions(SftpFileAttributes attrs, SftpEntryKind kind)
    {
        uint perms = 0;
        if (attrs.OwnerCanRead) perms |= 0x0100;
        if (attrs.OwnerCanWrite) perms |= 0x0080;
        if (attrs.OwnerCanExecute) perms |= 0x0040;
        if (attrs.GroupCanRead) perms |= 0x0020;
        if (attrs.GroupCanWrite) perms |= 0x0010;
        if (attrs.GroupCanExecute) perms |= 0x0008;
        if (attrs.OthersCanRead) perms |= 0x0004;
        if (attrs.OthersCanWrite) perms |= 0x0002;
        if (attrs.OthersCanExecute) perms |= 0x0001;

        uint typeBits = kind switch
        {
            SftpEntryKind.Directory => 0x4000u,
            SftpEntryKind.Symlink => 0xA000u,
            _ => 0x8000u
        };

        return typeBits | perms;
    }

    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }

        foreach (var kv in _activeTransfers)
        {
            try { kv.Value.Cancel(); } catch { }
        }

        Task[] inFlight = _activeTransferTasks.Values.ToArray();

        // Disconnect first to unblock any synchronous SFTP stream reads/writes in active transfers
        try { _client.Disconnect(); } catch { }

        if (inFlight.Length > 0)
        {
            try
            {
                await Task.WhenAll(inFlight).WaitAsync(TimeSpan.FromSeconds(3)).ConfigureAwait(false);
            }
            catch
            {
            }
        }

        try { _client.Dispose(); } catch { }

        if (_ownedMultiplexed is not null)
        {
            await _ownedMultiplexed.DisposeAsync().ConfigureAwait(false);
        }

        _transferSlots.Dispose();
    }
}
