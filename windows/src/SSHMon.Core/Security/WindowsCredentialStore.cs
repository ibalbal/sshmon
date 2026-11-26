using System.ComponentModel;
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
            IntPtr blobPtr = IntPtr.Zero;
            try
            {
                blobPtr = Marshal.AllocCoTaskMem(Math.Max(1, secretBytes.Length));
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
    private static readonly byte[] Entropy = "SSHMon.Windows.DPAPI.v1"u8.ToArray();
    private readonly string _filePath;
    private readonly object _lock = new();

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
            var dict = LoadLocked();
            return dict.TryGetValue(account, out string? value) ? value : null;
        }
    }

    public bool Save(string account, string secret)
    {
        lock (_lock)
        {
            try
            {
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
                // Ignore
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
                // Ignore
            }
        }
    }

    private Dictionary<string, string> LoadLocked()
    {
        if (!File.Exists(_filePath))
        {
            return new Dictionary<string, string>(StringComparer.Ordinal);
        }

        try
        {
            byte[] encrypted = File.ReadAllBytes(_filePath);
            if (encrypted.Length == 0)
            {
                return new Dictionary<string, string>(StringComparer.Ordinal);
            }

            byte[] plain = OperatingSystem.IsWindows()
                ? ProtectedData.Unprotect(encrypted, Entropy, DataProtectionScope.CurrentUser)
                : encrypted;

            try
            {
                return JsonSerializer.Deserialize<Dictionary<string, string>>(plain)
                    ?? new Dictionary<string, string>(StringComparer.Ordinal);
            }
            finally
            {
                Array.Clear(plain, 0, plain.Length);
            }
        }
        catch
        {
            return new Dictionary<string, string>(StringComparer.Ordinal);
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
        try
        {
            byte[] encrypted = OperatingSystem.IsWindows()
                ? ProtectedData.Protect(plain, Entropy, DataProtectionScope.CurrentUser)
                : plain;

            string tempPath = _filePath + ".tmp-" + Guid.NewGuid().ToString("N")[..8];
            File.WriteAllBytes(tempPath, encrypted);
            File.Move(tempPath, _filePath, overwrite: true);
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
