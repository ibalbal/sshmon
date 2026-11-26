using System.Collections.Concurrent;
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
    private int _disposed;

    public bool IsConnected => _disposed == 0 && _client.IsConnected;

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
                _client.ChangePermissions(norm, (short)(permissions & 0x0FFFu));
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
        await Task.Run(() =>
        {
            if (overwrite && _client.Exists(dst))
            {
                try
                {
                    _client.RenameFile(src, dst, isPosix: true);
                    return;
                }
                catch
                {
                    _client.DeleteFile(dst);
                }
            }

            _client.RenameFile(src, dst, isPosix: overwrite);
        }, cancellationToken).ConfigureAwait(false);
    }

    public async Task SetPermissionsAsync(
        string remotePath,
        uint permissions,
        CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string norm = SftpPath.Normalize(remotePath);
        await Task.Run(() => _client.ChangePermissions(norm, (short)(permissions & 0x0FFFu)), cancellationToken).ConfigureAwait(false);
    }

    public async Task DeleteFileAsync(string remotePath, CancellationToken cancellationToken = default)
    {
        EnsureConnected();
        string norm = SftpPath.Normalize(remotePath);
        await Task.Run(() => _client.DeleteFile(norm), cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Recursively deletes a remote directory without EVER following symbolic links.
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

        var children = await ListDirectoryAsync(norm, cancellationToken).ConfigureAwait(false);
        foreach (var child in children)
        {
            cancellationToken.ThrowIfCancellationRequested();
            // Never follow symlinks when deleting recursively!
            if (child.Kind == SftpEntryKind.Directory)
            {
                await DeleteDirectoryRecursiveAsync(child.Path, maxDepth - 1, cancellationToken).ConfigureAwait(false);
            }
            else
            {
                await DeleteFileAsync(child.Path, cancellationToken).ConfigureAwait(false);
            }
        }

        await Task.Run(() => _client.DeleteDirectory(norm), cancellationToken).ConfigureAwait(false);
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
    /// falling back to direct write if parent directory is restricted or target is bind-mounted.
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
            try
            {
                WriteBytesDirect(tempRemote, payload, perms, cancellationToken);
                _client.RenameFile(tempRemote, norm, isPosix: true);
                return;
            }
            catch (OperationCanceledException)
            {
                try { _client.DeleteFile(tempRemote); } catch { }
                throw SftpException.Cancelled();
            }
            catch
            {
                try { _client.DeleteFile(tempRemote); } catch { }
            }

            // Fallback to direct in-place write
            WriteBytesDirect(norm, payload, perms, cancellationToken);
        }, cancellationToken).ConfigureAwait(false);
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
            _client.ChangePermissions(remotePath, (short)perms);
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
        var taskId = Guid.NewGuid();
        var taskCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        _activeTransfers[taskId] = taskCts;

        string normalizedDir = SftpPath.Normalize(remoteDirectory);
        string fileName = SftpPath.ValidateSingleName(Path.GetFileName(localPath));
        string initialRemote = SftpPath.Join(normalizedDir, fileName);

        onProgress?.Invoke(new SftpTransferProgress(
            taskId, SftpTransferDirection.Upload, localPath, initialRemote, SftpTransferStatus.Queued, 0, null));

        _ = RunTransferAsync(taskId, async ct =>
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

            await Task.Run(() =>
            {
                using var localStream = File.OpenRead(localPath);
                using var remoteStream = _client.Open(targetRemote, FileMode.Create, FileAccess.Write);
                byte[] buffer = new byte[TransferBufferBytes];
                ulong sent = 0;
                int read;
                while ((read = localStream.Read(buffer, 0, buffer.Length)) > 0)
                {
                    ct.ThrowIfCancellationRequested();
                    remoteStream.Write(buffer, 0, read);
                    sent += (ulong)read;
                    onProgress?.Invoke(new SftpTransferProgress(
                        taskId, SftpTransferDirection.Upload, localPath, targetRemote, SftpTransferStatus.Running, sent, totalBytes));
                }

                remoteStream.Flush();
            }, ct).ConfigureAwait(false);

            onProgress?.Invoke(new SftpTransferProgress(
                taskId, SftpTransferDirection.Upload, localPath, targetRemote, SftpTransferStatus.Completed, totalBytes, totalBytes));
        }, SftpTransferDirection.Upload, localPath, initialRemote, onProgress, taskCts);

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
        var taskId = Guid.NewGuid();
        var taskCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        _activeTransfers[taskId] = taskCts;

        string normalizedRemote = SftpPath.Normalize(remotePath);
        onProgress?.Invoke(new SftpTransferProgress(
            taskId, SftpTransferDirection.Download, localPath, normalizedRemote, SftpTransferStatus.Queued, 0, null));

        _ = RunTransferAsync(taskId, async ct =>
        {
            ulong? totalBytes = null;
            string? localParent = Path.GetDirectoryName(localPath);
            if (!string.IsNullOrEmpty(localParent))
            {
                Directory.CreateDirectory(localParent);
            }

            string tempPath = Path.Combine(
                localParent ?? ".",
                $".{Path.GetFileName(localPath)}.sshmon-part-{Guid.NewGuid().ToString("N")[..8]}");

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
                    ulong received = 0;
                    int read;
                    while ((read = remoteStream.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        ct.ThrowIfCancellationRequested();
                        localStream.Write(buffer, 0, read);
                        received += (ulong)read;
                        onProgress?.Invoke(new SftpTransferProgress(
                            taskId, SftpTransferDirection.Download, localPath, normalizedRemote, SftpTransferStatus.Running, received, totalBytes));
                    }

                    localStream.Flush();
                }, ct).ConfigureAwait(false);

                File.Move(tempPath, localPath, overwrite: true);
                onProgress?.Invoke(new SftpTransferProgress(
                    taskId, SftpTransferDirection.Download, localPath, normalizedRemote, SftpTransferStatus.Completed, totalBytes ?? 0, totalBytes));
            }
            catch
            {
                try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
                throw;
            }
        }, SftpTransferDirection.Download, localPath, normalizedRemote, onProgress, taskCts);

        return Task.FromResult(taskId);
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
        catch (Exception ex)
        {
            onProgress?.Invoke(new SftpTransferProgress(
                taskId, direction, localPath, remotePath, SftpTransferStatus.Failed, 0, null, ex.Message));
        }
        finally
        {
            if (acquired)
            {
                _transferSlots.Release();
            }

            _activeTransfers.TryRemove(taskId, out _);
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

        try { _client.Disconnect(); } catch { }
        try { _client.Dispose(); } catch { }

        if (_ownedMultiplexed is not null)
        {
            await _ownedMultiplexed.DisposeAsync().ConfigureAwait(false);
        }

        _transferSlots.Dispose();
    }
}
