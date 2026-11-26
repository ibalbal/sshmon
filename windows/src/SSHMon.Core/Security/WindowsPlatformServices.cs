using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32;

namespace SSHMon.Core.Security;

/// <summary>
/// Reference-counted Windows idle sleep prevention using Win32 <c>SetThreadExecutionState</c>.
/// Equivalent to macOS <c>IOPMAssertionCreateWithName</c>.
/// </summary>
public sealed class SleepInhibitor : IDisposable
{
    private const uint EsContinuous = 0x80000000;
    private const uint EsSystemRequired = 0x00000001;

    private readonly object _lock = new();
    private int _refCount;
    private bool _disposed;

    public bool IsActive
    {
        get
        {
            lock (_lock)
            {
                return _refCount > 0;
            }
        }
    }

    public bool Acquire()
    {
        lock (_lock)
        {
            if (_disposed)
            {
                return false;
            }

            _refCount++;
            if (_refCount == 1 && OperatingSystem.IsWindows())
            {
                uint prev = SetThreadExecutionState(EsContinuous | EsSystemRequired);
                if (prev == 0)
                {
                    _refCount = 0;
                    return false;
                }
            }

            return true;
        }
    }

    public void Release()
    {
        lock (_lock)
        {
            if (_refCount <= 0)
            {
                return;
            }

            _refCount--;
            if (_refCount == 0 && OperatingSystem.IsWindows())
            {
                SetThreadExecutionState(EsContinuous);
            }
        }
    }

    public void Dispose()
    {
        lock (_lock)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            if (_refCount > 0 && OperatingSystem.IsWindows())
            {
                SetThreadExecutionState(EsContinuous);
            }

            _refCount = 0;
        }
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint SetThreadExecutionState(uint esFlags);
}

public interface IOwnerVerifier
{
    Task<bool> VerifyOwnerAsync(string reason, CancellationToken cancellationToken = default);
}

/// <summary>
/// Verifies the local Windows device owner using Windows Security / Windows Hello credential prompt
/// (<c>CredUIPromptForWindowsCredentialsW</c>) with safe degradation when headless/non-interactive.
/// </summary>
public sealed class WindowsHelloVerifier : IOwnerVerifier
{
    private const uint CredUiWinGeneric = 0x00000001;
    private const uint CredUiWinEnumerateCurrentUser = 0x00000200;

    private readonly Func<string, CancellationToken, Task<bool>>? _overrideVerifier;

    public WindowsHelloVerifier(Func<string, CancellationToken, Task<bool>>? overrideVerifier = null)
    {
        _overrideVerifier = overrideVerifier;
    }

    public Task<bool> VerifyOwnerAsync(string reason, CancellationToken cancellationToken = default)
    {
        if (_overrideVerifier is not null)
        {
            return _overrideVerifier(reason, cancellationToken);
        }

        if (!OperatingSystem.IsWindows() || !Environment.UserInteractive)
        {
            return Task.FromResult(false);
        }

        return Task.Run(() => PromptWindowsCredentials(reason), cancellationToken);
    }

    private static bool PromptWindowsCredentials(string reason)
    {
        IntPtr outAuthBuffer = IntPtr.Zero;
        uint outAuthBufferSize = 0;
        try
        {
            var info = new CredUiInfo
            {
                cbSize = Marshal.SizeOf<CredUiInfo>(),
                hwndParent = IntPtr.Zero,
                pszCaptionText = "SSH Mon 安全身份验证",
                pszMessageText = string.IsNullOrWhiteSpace(reason) ? "请验证你的 Windows 账户身份以继续敏感操作。" : reason,
                hbmBanner = IntPtr.Zero
            };

            uint authPackage = 0;
            bool save = false;
            uint result = CredUIPromptForWindowsCredentialsW(
                ref info,
                0,
                ref authPackage,
                IntPtr.Zero,
                0,
                out outAuthBuffer,
                out outAuthBufferSize,
                ref save,
                CredUiWinEnumerateCurrentUser | CredUiWinGeneric);

            return result == 0;
        }
        catch
        {
            return false;
        }
        finally
        {
            if (outAuthBuffer != IntPtr.Zero)
            {
                ZeroMemory(outAuthBuffer, outAuthBufferSize);
                CoTaskMemFree(outAuthBuffer);
            }
        }
    }

    private static void ZeroMemory(IntPtr ptr, uint size)
    {
        if (ptr == IntPtr.Zero || size == 0)
        {
            return;
        }

        byte[] zeros = new byte[Math.Min(size, 4096)];
        uint offset = 0;
        while (offset < size)
        {
            int chunk = (int)Math.Min((uint)zeros.Length, size - offset);
            Marshal.Copy(zeros, 0, ptr + (int)offset, chunk);
            offset += (uint)chunk;
        }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct CredUiInfo
    {
        public int cbSize;
        public IntPtr hwndParent;
        public string? pszMessageText;
        public string? pszCaptionText;
        public IntPtr hbmBanner;
    }

    [DllImport("credui.dll", CharSet = CharSet.Unicode)]
    private static extern uint CredUIPromptForWindowsCredentialsW(
        ref CredUiInfo pUiInfo,
        uint dwAuthError,
        ref uint pulAuthPackage,
        IntPtr pvInAuthBuffer,
        uint ulInAuthBufferSize,
        out IntPtr ppvOutAuthBuffer,
        out uint pulOutAuthBufferSize,
        ref bool pfSave,
        uint dwFlags);

    [DllImport("ole32.dll")]
    private static extern void CoTaskMemFree(IntPtr pv);
}

/// <summary>
/// Manages Windows launch-at-login via <c>HKCU\Software\Microsoft\Windows\CurrentVersion\Run</c>.
/// </summary>
[SupportedOSPlatform("windows")]
public sealed class StartupRegistryService
{
    private const string RunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string ValueName = "SSHMon";

    public bool IsEnabled()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: false);
            return key?.GetValue(ValueName) is string value && !string.IsNullOrWhiteSpace(value);
        }
        catch
        {
            return false;
        }
    }

    public bool SetEnabled(bool enabled, string? executablePath = null)
    {
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(RunKeyPath, writable: true);
            if (key is null)
            {
                return false;
            }

            if (enabled)
            {
                string exe = executablePath ?? Environment.ProcessPath ?? string.Empty;
                if (string.IsNullOrWhiteSpace(exe))
                {
                    return false;
                }

                key.SetValue(ValueName, $"\"{exe}\" --minimized", RegistryValueKind.String);
            }
            else
            {
                key.DeleteValue(ValueName, throwOnMissingValue: false);
            }

            return true;
        }
        catch
        {
            return false;
        }
    }
}

/// <summary>
/// Registers the custom <c>sshmon://</c> URI scheme under <c>HKCU\Software\Classes\sshmon</c>
/// (no administrator privileges required).
/// </summary>
[SupportedOSPlatform("windows")]
public sealed class UriProtocolRegistrar
{
    private const string SchemeKeyPath = @"Software\Classes\sshmon";

    public bool Register(string? executablePath = null)
    {
        try
        {
            string exe = executablePath ?? Environment.ProcessPath ?? string.Empty;
            if (string.IsNullOrWhiteSpace(exe))
            {
                return false;
            }

            using var root = Registry.CurrentUser.CreateSubKey(SchemeKeyPath, writable: true);
            if (root is null)
            {
                return false;
            }

            root.SetValue(null, "URL:SSH Mon Protocol", RegistryValueKind.String);
            root.SetValue("URL Protocol", string.Empty, RegistryValueKind.String);

            using (var iconKey = root.CreateSubKey("DefaultIcon", writable: true))
            {
                iconKey?.SetValue(null, $"\"{exe}\",0", RegistryValueKind.String);
            }

            using (var commandKey = root.CreateSubKey(@"shell\open\command", writable: true))
            {
                commandKey?.SetValue(null, $"\"{exe}\" \"%1\"", RegistryValueKind.String);
            }

            return true;
        }
        catch
        {
            return false;
        }
    }

    public bool IsRegistered()
    {
        try
        {
            using var commandKey = Registry.CurrentUser.OpenSubKey($@"{SchemeKeyPath}\shell\open\command", writable: false);
            return commandKey?.GetValue(null) is string value && !string.IsNullOrWhiteSpace(value);
        }
        catch
        {
            return false;
        }
    }
}

/// <summary>
/// Detects RFC1918 / CGNAT / Link-Local private network addresses and produces Windows Firewall /
/// network profile diagnostic hints when local connections fail.
/// </summary>
public static class LocalNetworkDiagnostics
{
    public static bool IsPrivateOrLocalAddress(string? host)
    {
        if (string.IsNullOrWhiteSpace(host))
        {
            return false;
        }

        string clean = host.Trim().Trim('[', ']');
        if (clean.Equals("localhost", StringComparison.OrdinalIgnoreCase)
            || clean.EndsWith(".local", StringComparison.OrdinalIgnoreCase)
            || clean.EndsWith(".lan", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        if (!IPAddress.TryParse(clean, out var ip))
        {
            return false;
        }

        if (IPAddress.IsLoopback(ip))
        {
            return true;
        }

        if (ip.AddressFamily == AddressFamily.InterNetwork)
        {
            byte[] b = ip.GetAddressBytes();
            return b[0] == 10
                || (b[0] == 172 && b[1] is >= 16 and <= 31)
                || (b[0] == 192 && b[1] == 168)
                || (b[0] == 169 && b[1] == 254)
                || (b[0] == 100 && b[1] is >= 64 and <= 127);
        }

        if (ip.AddressFamily == AddressFamily.InterNetworkV6)
        {
            return ip.IsIPv6LinkLocal || ip.IsIPv6SiteLocal || (ip.GetAddressBytes()[0] & 0xFE) == 0xFC;
        }

        return false;
    }

    public static string? BuildHintForFailure(string? host, Exception? exception = null)
    {
        if (!IsPrivateOrLocalAddress(host))
        {
            return null;
        }

        if (exception is SocketException se)
        {
            if (se.SocketErrorCode is SocketError.NetworkUnreachable or SocketError.HostUnreachable or SocketError.AccessDenied or SocketError.TimedOut)
            {
                return $"目标 {host} 属于局域网/私网地址。连接受阻可能与 Windows 防火墙规则、网络配置文件设为「公用网络」或 VPN 分流有关，请在 Windows Defender 防火墙中允许 SSH Mon 访问专用网络。";
            }
        }

        return $"目标 {host} 属于局域网/私网地址。请确认本机与目标位于同一网段，且 Windows 防火墙允许 SSH Mon 的出站/入站专用网络通信。";
    }
}
