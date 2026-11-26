using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.IO;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Threading;
using SSHMon.Core.Collectors;
using SSHMon.Core.Sftp;
using SSHMon.Core.Ssh;
using CoreSshOptions = SSHMon.Core.Ssh.SshConnectionOptions;

namespace SSHMon.App.ViewModels;

public sealed record SftpBreadcrumbItem(string Title, string Path, bool IsLast);

public sealed class SftpFileItemViewModel
{
    public SftpDirectoryEntry Entry { get; }
    public string Name => Entry.Name;
    public string Path => Entry.Path;
    public bool IsDirectory => Entry.NavigatesAsDirectory;
    public bool IsSymlink => Entry.Kind == SftpEntryKind.Symlink;
    public string IconGlyph => IsDirectory ? "📁" : IsSymlink ? "🔗" : "📄";
    public string SizeText => IsDirectory ? "目录" : (Entry.Size.HasValue ? HostItemViewModel.FormatBytes(Entry.Size.Value) : "--");
    public string PermissionText => Entry.OctalPermissions;
    public string ModifiedText => Entry.ModifiedAt.HasValue ? Entry.ModifiedAt.Value.ToLocalTime().ToString("MM-dd HH:mm") : string.Empty;
    public string MetaSummary => IsDirectory ? PermissionText : $"{SizeText} · {PermissionText}";

    public SftpFileItemViewModel(SftpDirectoryEntry entry) => Entry = entry;
}

public sealed class SftpTransferItemViewModel : INotifyPropertyChanged
{
    private SftpTransferStatus _status;
    private ulong _bytesTransferred;
    private ulong? _totalBytes;
    private string? _errorMessage;

    public event PropertyChangedEventHandler? PropertyChanged;

    public Guid TaskId { get; }
    public SftpTransferDirection Direction { get; }
    public string FileName { get; }
    public string LocalPath { get; }
    public string RemotePath { get; }
    public string DirectionGlyph => Direction == SftpTransferDirection.Upload ? "↑" : "↓";

    public SftpTransferItemViewModel(SftpTransferProgress initial)
    {
        TaskId = initial.TaskId;
        Direction = initial.Direction;
        LocalPath = initial.LocalPath;
        RemotePath = initial.RemotePath;
        FileName = Direction == SftpTransferDirection.Upload
            ? Path.GetFileName(initial.LocalPath)
            : SftpPath.FileName(initial.RemotePath);
        Update(initial);
    }

    public SftpTransferStatus Status
    {
        get => _status;
        private set
        {
            if (_status != value)
            {
                _status = value;
                OnPropertyChanged();
                OnPropertyChanged(nameof(IsActive));
                OnPropertyChanged(nameof(StatusText));
            }
        }
    }

    public bool IsActive => _status is SftpTransferStatus.Queued or SftpTransferStatus.Running;

    public double ProgressPercent
    {
        get
        {
            if (_status == SftpTransferStatus.Completed) return 100.0;
            if (!_totalBytes.HasValue || _totalBytes.Value == 0) return _status == SftpTransferStatus.Running ? 15.0 : 0.0;
            return Math.Clamp((double)_bytesTransferred / _totalBytes.Value * 100.0, 0.0, 100.0);
        }
    }

    public string StatusText => _status switch
    {
        SftpTransferStatus.Queued => "排队中",
        SftpTransferStatus.Running => $"{Math.Round(ProgressPercent):0}%",
        SftpTransferStatus.Completed => "已完成",
        SftpTransferStatus.Skipped => "已跳过",
        SftpTransferStatus.Cancelled => "已取消",
        SftpTransferStatus.Failed => string.IsNullOrWhiteSpace(_errorMessage) ? "失败" : _errorMessage!,
        _ => string.Empty
    };

    public void Update(SftpTransferProgress progress)
    {
        _bytesTransferred = progress.BytesTransferred;
        _totalBytes = progress.TotalBytes;
        _errorMessage = progress.ErrorMessage;
        Status = progress.Status;
        OnPropertyChanged(nameof(ProgressPercent));
        OnPropertyChanged(nameof(StatusText));
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
}

/// <summary>
/// Manages SFTP browsing, breadcrumbs, hidden files toggle, terminal CWD following,
/// 8-depth concurrent transfer queue, conflict strategy, and inline UTF-8 text editor.
/// </summary>
public sealed class SftpPaneViewModel : INotifyPropertyChanged, IAsyncDisposable
{
    private readonly Dispatcher _dispatcher;
    private readonly SemaphoreSlim _connectLock = new(1, 1);

    private ISftpFileSystem? _fs;
    private SftpService? _ownedService;
    private HostItemViewModel? _activeHost;
    private IReadOnlyList<SftpDirectoryEntry> _allEntries = Array.Empty<SftpDirectoryEntry>();

    private string _currentPath = "/";
    private bool _isConnected;
    private bool _isBusy;
    private bool _showHiddenFiles;
    private bool _followTerminalDirectory = true;
    private UploadConflictResolution _conflictResolution = UploadConflictResolution.Overwrite;
    private string _statusMessage = "选择服务器以浏览远端文件";
    private string _errorMessage = string.Empty;

    // Inline UTF-8 Text Editor state
    private bool _isEditorOpen;
    private string _editorFilePath = string.Empty;
    private string _editorFileName = string.Empty;
    private string _editorContent = string.Empty;
    private string _editorOriginalContent = string.Empty;
    private uint? _editorPermissions;
    private bool _editorIsSaving;
    private string _editorStatusText = string.Empty;

    public event PropertyChangedEventHandler? PropertyChanged;

    public SftpPaneViewModel()
    {
        _dispatcher = Application.Current?.Dispatcher ?? Dispatcher.CurrentDispatcher;
    }

    public ObservableCollection<SftpBreadcrumbItem> Breadcrumbs { get; } = [];
    public ObservableCollection<SftpFileItemViewModel> Entries { get; } = [];
    public ObservableCollection<SftpTransferItemViewModel> Transfers { get; } = [];

    public HostItemViewModel? ActiveHost
    {
        get => _activeHost;
        private set
        {
            if (SetField(ref _activeHost, value))
            {
                OnPropertyChanged(nameof(ActiveHostName));
            }
        }
    }

    public string ActiveHostName => _activeHost?.DisplayName ?? "未选择主机";

    public string CurrentPath
    {
        get => _currentPath;
        private set
        {
            if (SetField(ref _currentPath, value))
            {
                RebuildBreadcrumbs();
            }
        }
    }

    public bool IsConnected
    {
        get => _isConnected;
        private set => SetField(ref _isConnected, value);
    }

    public bool IsBusy
    {
        get => _isBusy;
        private set => SetField(ref _isBusy, value);
    }

    public bool ShowHiddenFiles
    {
        get => _showHiddenFiles;
        set
        {
            if (SetField(ref _showHiddenFiles, value))
            {
                ApplyEntryFilter();
            }
        }
    }

    public bool FollowTerminalDirectory
    {
        get => _followTerminalDirectory;
        set => SetField(ref _followTerminalDirectory, value);
    }

    public UploadConflictResolution ConflictResolution
    {
        get => _conflictResolution;
        set
        {
            if (SetField(ref _conflictResolution, value))
            {
                OnPropertyChanged(nameof(ConflictResolutionIndex));
            }
        }
    }

    public int ConflictResolutionIndex
    {
        get => (int)_conflictResolution;
        set => ConflictResolution = value switch
        {
            1 => UploadConflictResolution.KeepBoth,
            2 => UploadConflictResolution.Skip,
            _ => UploadConflictResolution.Overwrite
        };
    }

    public string StatusMessage
    {
        get => _statusMessage;
        private set => SetField(ref _statusMessage, value);
    }

    public string ErrorMessage
    {
        get => _errorMessage;
        private set
        {
            if (SetField(ref _errorMessage, value))
            {
                OnPropertyChanged(nameof(HasError));
            }
        }
    }

    public bool HasError => !string.IsNullOrEmpty(_errorMessage);
    public bool HasTransfers => Transfers.Count > 0;

    // Inline Editor properties
    public bool IsEditorOpen
    {
        get => _isEditorOpen;
        private set => SetField(ref _isEditorOpen, value);
    }

    public string EditorFilePath
    {
        get => _editorFilePath;
        private set => SetField(ref _editorFilePath, value);
    }

    public string EditorFileName
    {
        get => _editorFileName;
        private set => SetField(ref _editorFileName, value);
    }

    public string EditorContent
    {
        get => _editorContent;
        set
        {
            if (SetField(ref _editorContent, value))
            {
                OnPropertyChanged(nameof(EditorIsDirty));
            }
        }
    }

    public bool EditorIsDirty => !string.Equals(_editorContent, _editorOriginalContent, StringComparison.Ordinal);

    public bool EditorIsSaving
    {
        get => _editorIsSaving;
        private set => SetField(ref _editorIsSaving, value);
    }

    public string EditorStatusText
    {
        get => _editorStatusText;
        private set => SetField(ref _editorStatusText, value);
    }

    public async Task BindDemoHostAsync(HostItemViewModel host, ISftpFileSystem virtualFs, string? initialPath = null)
    {
        await _connectLock.WaitAsync().ConfigureAwait(false);
        try
        {
            await DisposeOwnedServiceLockedAsync().ConfigureAwait(false);
            _fs = virtualFs;
            Dispatch(() =>
            {
                ActiveHost = host;
                IsConnected = true;
                ErrorMessage = string.Empty;
                StatusMessage = $"已连接 {host.DisplayName} (Demo SFTP)";
            });

            string start = !string.IsNullOrWhiteSpace(initialPath) && initialPath != "~"
                ? initialPath
                : await virtualFs.GetRealPathAsync(".").ConfigureAwait(false);
            await LoadDirectoryInternalAsync(start).ConfigureAwait(false);
        }
        finally
        {
            _connectLock.Release();
        }
    }

    public async Task BindRealHostAsync(
        HostItemViewModel host,
        SshConnectionFactory factory,
        CoreSshOptions options,
        SshInteractionHandler? interaction,
        string? initialPath = null,
        CancellationToken ct = default)
    {
        if (host.Server.IsPeerSelfHost)
        {
            await _connectLock.WaitAsync(ct).ConfigureAwait(false);
            try
            {
                await DisposeOwnedServiceLockedAsync().ConfigureAwait(false);
                _fs = null;
                Dispatch(() =>
                {
                    ActiveHost = host;
                    IsConnected = false;
                    Entries.Clear();
                    ErrorMessage = "Mesh 对端本机直连模式暂不支持 SFTP 文件浏览（可通过 SSH 路由访问）。";
                    StatusMessage = "不可用";
                });
            }
            finally
            {
                _connectLock.Release();
            }
            return;
        }

        await _connectLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            if (_activeHost?.Id == host.Id && _fs is { IsConnected: true })
            {
                if (!string.IsNullOrWhiteSpace(initialPath) && FollowTerminalDirectory)
                {
                    await LoadDirectoryInternalAsync(initialPath, silentError: true).ConfigureAwait(false);
                }
                return;
            }

            await DisposeOwnedServiceLockedAsync().ConfigureAwait(false);
            Dispatch(() =>
            {
                ActiveHost = host;
                IsConnected = false;
                IsBusy = true;
                ErrorMessage = string.Empty;
                StatusMessage = $"正在建立 SFTP 通道 ({host.DisplayName})…";
            });

            var service = await SftpService.ConnectAsync(factory, options, interaction, ct).ConfigureAwait(false);
            _ownedService = service;
            _fs = service;

            string home = await service.GetRealPathAsync(".", ct).ConfigureAwait(false);
            string target = !string.IsNullOrWhiteSpace(initialPath) && initialPath != "~" ? initialPath : home;

            Dispatch(() =>
            {
                IsConnected = true;
                StatusMessage = $"已连接 {host.DisplayName}";
            });

            await LoadDirectoryInternalAsync(target).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            string msg = SshOutputSanitizer.CleanSingleLine(ex.Message);
            Dispatch(() =>
            {
                IsConnected = false;
                IsBusy = false;
                ErrorMessage = msg;
                StatusMessage = "SFTP 连接失败";
            });
        }
        finally
        {
            _connectLock.Release();
        }
    }

    public async Task NavigateToAsync(string path)
    {
        if (_fs is null || !_fs.IsConnected) return;
        await LoadDirectoryInternalAsync(path).ConfigureAwait(false);
    }

    public Task NavigateUpAsync()
    {
        string parent = SftpPath.Parent(CurrentPath);
        return NavigateToAsync(parent);
    }

    public Task RefreshAsync() => NavigateToAsync(CurrentPath);

    public async Task FollowDirectoryIfEnabledAsync(string remoteDir)
    {
        if (!FollowTerminalDirectory || _fs is null || !_fs.IsConnected) return;
        if (string.IsNullOrWhiteSpace(remoteDir)) return;

        string target = remoteDir.Trim();
        if (target == "~")
        {
            try
            {
                target = await _fs.GetRealPathAsync(".").ConfigureAwait(false);
            }
            catch
            {
                return;
            }
        }
        else if (target.StartsWith("~/", StringComparison.Ordinal))
        {
            try
            {
                string home = await _fs.GetRealPathAsync(".").ConfigureAwait(false);
                target = SftpPath.Join(home, target[2..]);
            }
            catch
            {
                return;
            }
        }

        string norm = SftpPath.Normalize(target);
        if (string.Equals(norm, CurrentPath, StringComparison.Ordinal)) return;

        await LoadDirectoryInternalAsync(norm, silentError: true).ConfigureAwait(false);
    }

    public async Task CreateDirectoryAsync(string folderName)
    {
        if (_fs is null || !_fs.IsConnected) return;
        try
        {
            string validName = SftpPath.ValidateSingleName(folderName);
            string target = SftpPath.Join(CurrentPath, validName);
            await _fs.CreateDirectoryAsync(target).ConfigureAwait(false);
            await LoadDirectoryInternalAsync(CurrentPath).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            Dispatch(() => ErrorMessage = SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task RenameEntryAsync(SftpDirectoryEntry entry, string newName)
    {
        if (_fs is null || !_fs.IsConnected) return;
        try
        {
            string validName = SftpPath.ValidateSingleName(newName);
            string dst = SftpPath.Join(SftpPath.Parent(entry.Path), validName);
            await _fs.RenameAsync(entry.Path, dst, overwrite: false).ConfigureAwait(false);
            await LoadDirectoryInternalAsync(CurrentPath).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            Dispatch(() => ErrorMessage = SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task ChangePermissionsAsync(SftpDirectoryEntry entry, string octalText)
    {
        if (_fs is null || !_fs.IsConnected) return;
        uint? parsed = SftpDirectoryEntry.ParseOctalPermissions(octalText);
        if (!parsed.HasValue)
        {
            Dispatch(() => ErrorMessage = "权限格式无效，请输入 3~4 位八进制权限（如 644 / 755）。");
            return;
        }

        try
        {
            await _fs.SetPermissionsAsync(entry.Path, parsed.Value).ConfigureAwait(false);
            await LoadDirectoryInternalAsync(CurrentPath).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            Dispatch(() => ErrorMessage = SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task DeleteEntryAsync(SftpDirectoryEntry entry)
    {
        if (_fs is null || !_fs.IsConnected) return;
        try
        {
            if (entry.Kind == SftpEntryKind.Directory)
            {
                await _fs.DeleteDirectoryRecursiveAsync(entry.Path).ConfigureAwait(false);
            }
            else
            {
                await _fs.DeleteFileAsync(entry.Path).ConfigureAwait(false);
            }
            await LoadDirectoryInternalAsync(CurrentPath).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            Dispatch(() => ErrorMessage = SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task UploadFilesAsync(IEnumerable<string> localPaths)
    {
        if (_fs is null || !_fs.IsConnected) return;

        foreach (string path in localPaths)
        {
            if (!File.Exists(path)) continue;
            try
            {
                await _fs.EnqueueUploadAsync(
                    path,
                    CurrentPath,
                    ConflictResolution,
                    progress => HandleTransferProgress(progress, refreshOnDone: true)).ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                Dispatch(() => ErrorMessage = SshOutputSanitizer.CleanSingleLine(ex.Message));
            }
        }
    }

    public async Task DownloadEntryAsync(SftpDirectoryEntry entry, string localPath)
    {
        if (_fs is null || !_fs.IsConnected) return;
        try
        {
            await _fs.EnqueueDownloadAsync(
                entry.Path,
                localPath,
                progress => HandleTransferProgress(progress, refreshOnDone: false)).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            Dispatch(() => ErrorMessage = SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public void CancelTransfer(Guid taskId)
    {
        _ownedService?.CancelTransfer(taskId);
    }

    public void ClearCompletedTransfers()
    {
        Dispatch(() =>
        {
            for (int i = Transfers.Count - 1; i >= 0; i--)
            {
                if (!Transfers[i].IsActive)
                {
                    Transfers.RemoveAt(i);
                }
            }
            OnPropertyChanged(nameof(HasTransfers));
        });
    }

    public async Task OpenTextEditorAsync(SftpDirectoryEntry entry)
    {
        if (_fs is null || !_fs.IsConnected || entry.NavigatesAsDirectory) return;

        Dispatch(() =>
        {
            ErrorMessage = string.Empty;
            EditorStatusText = "正在读取 UTF-8 文本…";
        });

        try
        {
            var (text, perms) = await _fs.ReadTextFileAsync(entry.Path).ConfigureAwait(false);
            Dispatch(() =>
            {
                _editorOriginalContent = text;
                _editorPermissions = perms;
                EditorFilePath = entry.Path;
                EditorFileName = entry.Name;
                EditorContent = text;
                EditorStatusText = $"UTF-8 · {HostItemViewModel.FormatBytes((ulong)System.Text.Encoding.UTF8.GetByteCount(text))} · Ctrl+S 保存";
                IsEditorOpen = true;
            });
        }
        catch (Exception ex)
        {
            Dispatch(() => ErrorMessage = SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task SaveEditorAsync()
    {
        if (!IsEditorOpen || _fs is null || !_fs.IsConnected || EditorIsSaving) return;

        Dispatch(() =>
        {
            EditorIsSaving = true;
            EditorStatusText = "正在原子写回远端文件…";
        });

        try
        {
            string content = EditorContent;
            await _fs.WriteTextFileAsync(content, EditorFilePath, _editorPermissions).ConfigureAwait(false);
            Dispatch(() =>
            {
                _editorOriginalContent = content;
                OnPropertyChanged(nameof(EditorIsDirty));
                EditorIsSaving = false;
                EditorStatusText = $"已保存 {DateTime.Now:HH:mm:ss}";
            });
            await LoadDirectoryInternalAsync(CurrentPath, silentError: true).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            string msg = SshOutputSanitizer.CleanSingleLine(ex.Message);
            Dispatch(() =>
            {
                EditorIsSaving = false;
                EditorStatusText = $"保存失败：{msg}";
            });
        }
    }

    public void CloseEditor()
    {
        Dispatch(() =>
        {
            IsEditorOpen = false;
            EditorFilePath = string.Empty;
            EditorFileName = string.Empty;
            _editorOriginalContent = string.Empty;
            EditorContent = string.Empty;
            EditorStatusText = string.Empty;
        });
    }

    private async Task LoadDirectoryInternalAsync(string path, bool silentError = false)
    {
        var fs = _fs;
        if (fs is null || !fs.IsConnected) return;

        string norm = SftpPath.Normalize(path);
        Dispatch(() =>
        {
            IsBusy = true;
            if (!silentError) ErrorMessage = string.Empty;
        });

        try
        {
            var items = await fs.ListDirectoryAsync(norm).ConfigureAwait(false);
            _allEntries = items;
            Dispatch(() =>
            {
                CurrentPath = norm;
                ApplyEntryFilter();
                IsBusy = false;
                StatusMessage = $"{Entries.Count} 项";
            });
        }
        catch (Exception ex)
        {
            Dispatch(() =>
            {
                IsBusy = false;
                if (!silentError)
                {
                    ErrorMessage = SshOutputSanitizer.CleanSingleLine(ex.Message);
                }
            });
        }
    }

    private void ApplyEntryFilter()
    {
        Entries.Clear();
        var ordered = _allEntries
            .Where(e => ShowHiddenFiles || !e.IsHidden)
            .OrderByDescending(e => e.NavigatesAsDirectory)
            .ThenBy(e => e.Name, StringComparer.OrdinalIgnoreCase);

        foreach (var entry in ordered)
        {
            Entries.Add(new SftpFileItemViewModel(entry));
        }
    }

    private void RebuildBreadcrumbs()
    {
        Breadcrumbs.Clear();
        var crumbs = SftpPath.Breadcrumbs(_currentPath);
        for (int i = 0; i < crumbs.Count; i++)
        {
            Breadcrumbs.Add(new SftpBreadcrumbItem(crumbs[i].Title, crumbs[i].Path, i == crumbs.Count - 1));
        }
    }

    private void HandleTransferProgress(SftpTransferProgress progress, bool refreshOnDone)
    {
        Dispatch(() =>
        {
            var existing = Transfers.FirstOrDefault(t => t.TaskId == progress.TaskId);
            if (existing is null)
            {
                Transfers.Insert(0, new SftpTransferItemViewModel(progress));
                while (Transfers.Count > 12)
                {
                    Transfers.RemoveAt(Transfers.Count - 1);
                }
                OnPropertyChanged(nameof(HasTransfers));
            }
            else
            {
                existing.Update(progress);
            }
        });

        if (refreshOnDone && progress.Status == SftpTransferStatus.Completed)
        {
            _ = LoadDirectoryInternalAsync(CurrentPath, silentError: true);
        }
    }

    private async Task DisposeOwnedServiceLockedAsync()
    {
        if (_ownedService is not null)
        {
            try { await _ownedService.DisposeAsync().ConfigureAwait(false); } catch { }
            _ownedService = null;
        }
    }

    private void Dispatch(Action action)
    {
        if (_dispatcher.CheckAccess())
        {
            action();
        }
        else
        {
            _dispatcher.BeginInvoke(action);
        }
    }

    public async ValueTask DisposeAsync()
    {
        await _connectLock.WaitAsync().ConfigureAwait(false);
        try
        {
            await DisposeOwnedServiceLockedAsync().ConfigureAwait(false);
            _fs = null;
        }
        finally
        {
            _connectLock.Release();
            _connectLock.Dispose();
        }
    }

    private bool SetField<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return false;
        field = value;
        OnPropertyChanged(propertyName);
        return true;
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
}
