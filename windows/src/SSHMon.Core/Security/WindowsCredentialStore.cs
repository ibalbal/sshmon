using System.ComponentModel;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace SSHMon.Core.Security;

public interface ICredentialStore
{
    string? Read(string account);
    bool Save(string account, string secret);
    void Delete(string account);
    void DeleteAllWithPrefix(string prefix);
}

/// <summary>
/// Builds deterministic, isolated credential keys so target hosts, jump hosts, and mesh peers
/// never share saved passwords or passphrases.
/// </summary>
public static class CredentialKeyBuilder
{
    public static string BuildPrefix(
        string identifier,
        string host,
        int port,
        string? username,
        Guid? jumpChannelId = null,
        string? peerNodeId = null)
    {
        var parts = new[]
        {
            identifier ?? string.Empty,
            (host ?? string.Empty).Trim(),
            port.ToString(),
            (username ?? string.Empty).Trim(),
            jumpChannelId?.ToString("D") ?? string.Empty,
            peerNodeId ?? string.Empty
        };
        string raw = string.Join("\0", parts);
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(raw));
        return "SSHMon:" + Convert.ToHexString(hash).ToLowerInvariant() + ":";
    }

    public static string BuildKey(string prefix, string kind)
    {
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(kind));
        return prefix + Convert.ToHexString(hash).ToLowerInvariant()[..16];
    }

    /// <summary>
    /// Builds the canonical private-key passphrase credential key (<c>"passphrase"</c>) so UI dialogs,
    /// <c>AppViewModel</c>, and <c>SshMultiplexedClient</c> always agree on the same key.
    /// </summary>
    public static string BuildPassphraseKey(string prefix, string? keyPath = null) =>
        BuildKey(prefix, "passphrase");

    internal static string BuildLegacyPassphraseKey(string prefix, string expandedKeyPath) =>
        BuildKey(prefix, $"passphrase:{expandedKeyPath}");
}

/// <summary>
/// Persists SSH passwords and private key passphrases in Windows Credential Manager
/// via Win32 <c>advapi32.dll</c> (<c>CredReadW</c>/<c>CredWriteW</c>/<c>CredDeleteW</c>),
/// with an optional DPAPI fallback store if Credential Manager is unavailable.
/// </summary>
public sealed class WindowsCredentialStore : ICredentialStore
{
    private const uint CredTypeGeneric = 1;
    private const uint CredPersistLocalMachine = 2;
    private const int ErrorNotFound = 1168;

    private readonly ICredentialStore? _fallbackStore;

    public WindowsCredentialStore(ICredentialStore? fallbackStore = null)
    {
        _fallbackStore = fallbackStore;
    }

    public string? Read(string account)
    {
        if (string.IsNullOrWhiteSpace(account))
        {
            return null;
        }

        if (OperatingSystem.IsWindows())
        {
            try
            {
                if (CredReadW(account, CredTypeGeneric, 0, out IntPtr credPtr))
                {
                    try
                    {
                        var cred = Marshal.PtrToStructure<NativeCredential>(credPtr);
                        if (cred.CredentialBlob != IntPtr.Zero && cred.CredentialBlobSize > 0)
                        {
                            byte[] bytes = new byte[cred.CredentialBlobSize];
                            Marshal.Copy(cred.CredentialBlob, bytes, 0, bytes.Length);
                            return Encoding.UTF8.GetString(bytes);
                        }

                        return string.Empty;
                    }
                    finally
                    {
                        CredFree(credPtr);
                    }
                }

                int err = Marshal.GetLastWin32Error();
                if (err == ErrorNotFound)
                {
                    return _fallbackStore?.Read(account);
                }
            }
            catch
            {
                // Fall back safely if Credential Manager is unavailable in restricted contexts
            }
        }

        return _fallbackStore?.Read(account);
    }

    public bool Save(string account, string secret)
    {
        if (string.IsNullOrWhiteSpace(account))
        {
            return false;
        }

        if (OperatingSystem.IsWindows())
        {
            byte[] secretBytes = Encoding.UTF8.GetBytes(secret ?? string.Empty);
            int allocatedBytes = Math.Max(1, secretBytes.Length);
            IntPtr blobPtr = IntPtr.Zero;
            try
            {
                blobPtr = Marshal.AllocCoTaskMem(allocatedBytes);
                if (secretBytes.Length > 0)
                {
                    Marshal.Copy(secretBytes, 0, blobPtr, secretBytes.Length);
                }

                var cred = new NativeCredential
                {
                    Flags = 0,
                    Type = CredTypeGeneric,
                    TargetName = account,
                    Comment = "SSH Mon saved credential",
                    CredentialBlobSize = (uint)secretBytes.Length,
                    CredentialBlob = blobPtr,
                    Persist = CredPersistLocalMachine,
                    AttributeCount = 0,
                    Attributes = IntPtr.Zero,
                    TargetAlias = null,
                    UserName = "SSHMon"
                };

                if (CredWriteW(ref cred, 0))
                {
                    return true;
                }
            }
            catch
            {
                // Fall back below
            }
            finally
            {
                Array.Clear(secretBytes, 0, secretBytes.Length);
                if (blobPtr != IntPtr.Zero)
                {
                    for (int i = 0; i < allocatedBytes; i++)
                    {
                        Marshal.WriteByte(blobPtr, i, 0);
                    }

                    Marshal.FreeCoTaskMem(blobPtr);
                }
            }
        }

        return _fallbackStore?.Save(account, secret ?? string.Empty) ?? false;
    }

    public void Delete(string account)
    {
        if (string.IsNullOrWhiteSpace(account))
        {
            return;
        }

        if (OperatingSystem.IsWindows())
        {
            try
            {
                CredDeleteW(account, CredTypeGeneric, 0);
            }
            catch
            {
                // Best effort
            }
        }

        _fallbackStore?.Delete(account);
    }

    public void DeleteAllWithPrefix(string prefix)
    {
        if (string.IsNullOrWhiteSpace(prefix))
        {
            return;
        }

        if (OperatingSystem.IsWindows())
        {
            try
            {
                string filter = prefix.EndsWith('*') ? prefix : prefix + "*";
                if (CredEnumerateW(filter, 0, out uint count, out IntPtr credsPtr))
                {
                    try
                    {
                        for (int i = 0; i < count; i++)
                        {
                            IntPtr itemPtr = Marshal.ReadIntPtr(credsPtr, i * IntPtr.Size);
                            var cred = Marshal.PtrToStructure<NativeCredential>(itemPtr);
                            if (!string.IsNullOrEmpty(cred.TargetName))
                            {
                                CredDeleteW(cred.TargetName, CredTypeGeneric, 0);
                            }
                        }
                    }
                    finally
                    {
                        CredFree(credsPtr);
                    }
                }
            }
            catch
            {
                // Best effort
            }
        }

        _fallbackStore?.DeleteAllWithPrefix(prefix);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NativeCredential
    {
        public uint Flags;
        public uint Type;
        public string? TargetName;
        public string? Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize;
        public IntPtr CredentialBlob;
        public uint Persist;
        public uint AttributeCount;
        public IntPtr Attributes;
        public string? TargetAlias;
        public string? UserName;
    }

    [DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredReadW(string target, uint type, uint reservedFlag, out IntPtr credentialPtr);

    [DllImport("advapi32.dll", EntryPoint = "CredWriteW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredWriteW([In] ref NativeCredential userCredential, [In] uint flags);

    [DllImport("advapi32.dll", EntryPoint = "CredDeleteW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredDeleteW(string target, uint type, uint flags);

    [DllImport("advapi32.dll", EntryPoint = "CredEnumerateW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredEnumerateW(string? filter, uint flags, out uint count, out IntPtr credentialsPtr);

    [DllImport("advapi32.dll", EntryPoint = "CredFree", SetLastError = true)]
    private static extern void CredFree([In] IntPtr buffer);
}

/// <summary>
/// DPAPI-encrypted file-backed credential store (<c>DataProtectionScope.CurrentUser</c>)
/// used as a secure Windows fallback when Credential Manager is restricted.
/// </summary>
public sealed class DpapiCredentialStore : ICredentialStore
{
    private const int ReadRetryCount = 3;
    private const int ReadRetryBackoffMs = 40;

    private static readonly byte[] Entropy = "SSHMon.Windows.DPAPI.v1"u8.ToArray();
    private readonly string _filePath;
    private readonly object _lock = new();
    private bool _corruptBackedUp;

    public DpapiCredentialStore(string? filePath = null)
    {
        _filePath = filePath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            "SSHMon",
            "credentials.dpapi");
    }

    public string? Read(string account)
    {
        lock (_lock)
        {
            try
            {
                var dict = LoadLocked();
                return dict.TryGetValue(account, out string? value) ? value : null;
            }
            catch
            {
                return null;
            }
        }
    }

    public bool Save(string account, string secret)
    {
        lock (_lock)
        {
            try
            {
                // Strict load: throws on transient IO or corrupt DPAPI/JSON instead of silently wiping existing credentials!
                var dict = LoadLocked();
                dict[account] = secret;
                SaveLocked(dict);
                return true;
            }
            catch
            {
                return false;
            }
        }
    }

    public void Delete(string account)
    {
        lock (_lock)
        {
            try
            {
                var dict = LoadLocked();
                if (dict.Remove(account))
                {
                    SaveLocked(dict);
                }
            }
            catch
            {
                // Preserve existing file on transient IO / corruption instead of wiping
            }
        }
    }

    public void DeleteAllWithPrefix(string prefix)
    {
        lock (_lock)
        {
            try
            {
                var dict = LoadLocked();
                var keys = dict.Keys.Where(k => k.StartsWith(prefix, StringComparison.Ordinal)).ToList();
                if (keys.Count == 0)
                {
                    return;
                }

                foreach (string key in keys)
                {
                    dict.Remove(key);
                }

                SaveLocked(dict);
            }
            catch
            {
                // Preserve existing file on transient IO / corruption instead of wiping
            }
        }
    }

    private Dictionary<string, string> LoadLocked()
    {
        byte[] encrypted;
        try
        {
            encrypted = ReadAllBytesWithRetry(_filePath);
        }
        catch (FileNotFoundException)
        {
            return new Dictionary<string, string>(StringComparer.Ordinal);
        }
        catch (DirectoryNotFoundException)
        {
            return new Dictionary<string, string>(StringComparer.Ordinal);
        }

        if (encrypted.Length == 0)
        {
            BackupCorruptFileLocked(_filePath);
            throw new InvalidDataException("DPAPI 凭据文件为空或已截断，已保留备份。");
        }

        byte[] plain;
        try
        {
            plain = OperatingSystem.IsWindows()
                ? ProtectedData.Unprotect(encrypted, Entropy, DataProtectionScope.CurrentUser)
                : encrypted;
        }
        catch (CryptographicException ex)
        {
            BackupCorruptFileLocked(_filePath);
            throw new InvalidDataException($"DPAPI 凭据解密失败：{ex.Message}", ex);
        }

        try
        {
            var dict = JsonSerializer.Deserialize<Dictionary<string, string>>(plain);
            if (dict is null)
            {
                BackupCorruptFileLocked(_filePath);
                throw new InvalidDataException("DPAPI 凭据 JSON 内容为空。");
            }

            return new Dictionary<string, string>(dict, StringComparer.Ordinal);
        }
        catch (JsonException ex)
        {
            BackupCorruptFileLocked(_filePath);
            throw new InvalidDataException($"DPAPI 凭据 JSON 已损坏：{ex.Message}", ex);
        }
        finally
        {
            Array.Clear(plain, 0, plain.Length);
        }
    }

    private static byte[] ReadAllBytesWithRetry(string path)
    {
        IOException? lastIo = null;
        for (int attempt = 0; attempt < ReadRetryCount; attempt++)
        {
            try
            {
                using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                using var ms = new MemoryStream();
                fs.CopyTo(ms);
                return ms.ToArray();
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

        throw lastIo ?? new IOException($"无法读取凭据存储文件：{path}");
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
            // Best effort backup; still refuse to overwrite original file
        }
    }

    private void SaveLocked(Dictionary<string, string> dict)
    {
        string? dir = Path.GetDirectoryName(_filePath);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }

        byte[] plain = JsonSerializer.SerializeToUtf8Bytes(dict);
        string tempPath = _filePath + ".tmp-" + Guid.NewGuid().ToString("N")[..8];
        try
        {
            byte[] encrypted = OperatingSystem.IsWindows()
                ? ProtectedData.Protect(plain, Entropy, DataProtectionScope.CurrentUser)
                : plain;

            using (var fs = new FileStream(tempPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 4096, FileOptions.WriteThrough))
            {
                fs.Write(encrypted, 0, encrypted.Length);
                fs.Flush(flushToDisk: true);
            }

            File.Move(tempPath, _filePath, overwrite: true);
        }
        catch
        {
            try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
            throw;
        }
        finally
        {
            Array.Clear(plain, 0, plain.Length);
        }
    }
}

/// <summary>
/// Thread-safe in-memory credential store for unit tests and ephemeral sessions.
/// </summary>
public sealed class InMemoryCredentialStore : ICredentialStore
{
    private readonly object _lock = new();
    private readonly Dictionary<string, string> _entries = new(StringComparer.Ordinal);

    public string? Read(string account)
    {
        lock (_lock)
        {
            return _entries.TryGetValue(account, out string? value) ? value : null;
        }
    }

    public bool Save(string account, string secret)
    {
        lock (_lock)
        {
            _entries[account] = secret;
            return true;
        }
    }

    public void Delete(string account)
    {
        lock (_lock)
        {
            _entries.Remove(account);
        }
    }

    public void DeleteAllWithPrefix(string prefix)
    {
        lock (_lock)
        {
            foreach (string key in _entries.Keys.Where(k => k.StartsWith(prefix, StringComparison.Ordinal)).ToList())
            {
                _entries.Remove(key);
            }
        }
    }
}
