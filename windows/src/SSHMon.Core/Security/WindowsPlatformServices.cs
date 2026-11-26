using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32;

namespace SSHMon.Core.Security;

/// <summary>
/// Reference-counted, process-wide Windows idle sleep prevention using handle-based Win32
/// <c>PowerCreateRequest</c> / <c>PowerSetRequest</c> / <c>PowerClearRequest</c> (<c>PowerRequestSystemRequired</c>).
/// Thread-affinity-free so <see cref="Acquire"/> and <see cref="Release"/> work reliably across arbitrary threads.
/// Equivalent to macOS <c>IOPMAssertionCreateWithName</c>.
/// </summary>
public sealed class SleepInhibitor : IDisposable
{
    private const uint PowerRequestContextVersion = 0;
    private const uint PowerRequestContextSimpleString = 0x00000001;
    private static readonly IntPtr InvalidHandleValue = new(-1);

    private readonly object _lock = new();
    private IntPtr _powerRequestHandle = IntPtr.Zero;
    private int _refCount;
    private bool _disposed;

    ~SleepInhibitor()
    {
        if (OperatingSystem.IsWindows())
        {
            IntPtr handle = Interlocked.Exchange(ref _powerRequestHandle, IntPtr.Zero);
            if (IsValidHandle(handle))
            {
                try { PowerClearRequest(handle, PowerRequestType.PowerRequestSystemRequired); } catch { }
                try { CloseHandle(handle); } catch { }
            }
        }
    }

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
                if (!EnsurePowerRequestHandleLocked()
                    || !PowerSetRequest(_powerRequestHandle, PowerRequestType.PowerRequestSystemRequired))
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
            if (_refCount == 0 && OperatingSystem.IsWindows() && IsValidHandle(_powerRequestHandle))
            {
                PowerClearRequest(_powerRequestHandle, PowerRequestType.PowerRequestSystemRequired);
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
            IntPtr handle = Interlocked.Exchange(ref _powerRequestHandle, IntPtr.Zero);
            if (OperatingSystem.IsWindows() && IsValidHandle(handle))
            {
                if (_refCount > 0)
                {
                    PowerClearRequest(handle, PowerRequestType.PowerRequestSystemRequired);
                }

                CloseHandle(handle);
            }

            _refCount = 0;
        }

        GC.SuppressFinalize(this);
    }

    private bool EnsurePowerRequestHandleLocked()
    {
        if (IsValidHandle(_powerRequestHandle))
        {
            return true;
        }

        IntPtr reasonPtr = IntPtr.Zero;
        try
        {
            reasonPtr = Marshal.StringToHGlobalUni("SSH Mon active connector / monitoring session");
            var context = new ReasonContext
            {
                Version = PowerRequestContextVersion,
                Flags = PowerRequestContextSimpleString,
                Reason = new ReasonUnion { SimpleReasonString = reasonPtr }
            };

            IntPtr handle = PowerCreateRequest(ref context);
            if (!IsValidHandle(handle))
            {
                return false;
            }

            _powerRequestHandle = handle;
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            if (reasonPtr != IntPtr.Zero)
            {
                Marshal.FreeHGlobal(reasonPtr);
            }
        }
    }

    private static bool IsValidHandle(IntPtr handle) =>
        handle != IntPtr.Zero && handle != InvalidHandleValue;

    private enum PowerRequestType
    {
        PowerRequestDisplayRequired = 0,
        PowerRequestSystemRequired = 1,
        PowerRequestAwayModeRequired = 2,
        PowerRequestExecutionRequired = 3
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DetailedReason
    {
        public IntPtr LocalizedReasonModule;
        public uint LocalizedReasonId;
        public uint ReasonStringCount;
        public IntPtr ReasonStrings;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct ReasonUnion
    {
        [FieldOffset(0)]
        public DetailedReason Detailed;

        [FieldOffset(0)]
        public IntPtr SimpleReasonString;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ReasonContext
    {
        public uint Version;
        public uint Flags;
        public ReasonUnion Reason;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr PowerCreateRequest(ref ReasonContext context);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PowerSetRequest(IntPtr powerRequest, PowerRequestType requestType);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PowerClearRequest(IntPtr powerRequest, PowerRequestType requestType);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr hObject);
}

public interface IOwnerVerifier
{
    Task<bool> VerifyOwnerAsync(string reason, CancellationToken cancellationToken = default);
}

/// <summary>
/// Verifies the local Windows device owner using Windows Security credential prompt
/// (<c>CredUIPromptForWindowsCredentialsW</c>), unpacking the credentials via
/// <c>CredUnPackAuthenticationBufferW</c>, authenticating via <c>LogonUserW</c>,
/// and verifying the resulting logon token's user SID matches the current process owner's SID.
/// </summary>
public sealed class WindowsHelloVerifier : IOwnerVerifier
{
    private const uint CredUiWinGeneric = 0x00000001;
    private const uint CredUiWinEnumerateCurrentUser = 0x00000200;
    private const int ErrorInsufficientBuffer = 122;
    private const uint Logon32LogonInteractive = 2;
    private const uint Logon32LogonNetwork = 3;
    private const uint Logon32ProviderDefault = 0;
    private const uint TokenQuery = 0x0008;
    private const int TokenInformationClassTokenUser = 1;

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

        return Task.Run(() => PromptAndVerifyWindowsCredentials(reason), cancellationToken);
    }

    private static bool PromptAndVerifyWindowsCredentials(string reason)
    {
        IntPtr outAuthBuffer = IntPtr.Zero;
        uint outAuthBufferSize = 0;
        char[]? userBuf = null;
        char[]? domainBuf = null;
        char[]? passBuf = null;
        IntPtr logonToken = IntPtr.Zero;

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

            if (result != 0 || outAuthBuffer == IntPtr.Zero || outAuthBufferSize == 0)
            {
                return false;
            }

            uint userLen = 0;
            uint domainLen = 0;
            uint passLen = 0;
            bool probeOk = CredUnPackAuthenticationBufferW(
                0,
                outAuthBuffer,
                outAuthBufferSize,
                null,
                ref userLen,
                null,
                ref domainLen,
                null,
                ref passLen);

            if (!probeOk && Marshal.GetLastWin32Error() != ErrorInsufficientBuffer)
            {
                return false;
            }

            if (userLen == 0 || userLen > 1024 || domainLen > 1024 || passLen > 4096)
            {
                return false;
            }

            uint uCap = Math.Max(1u, userLen);
            uint dCap = Math.Max(1u, domainLen);
            uint pCap = Math.Max(1u, passLen);
            userBuf = new char[uCap];
            domainBuf = new char[dCap];
            passBuf = new char[pCap];

            if (!CredUnPackAuthenticationBufferW(
                0,
                outAuthBuffer,
                outAuthBufferSize,
                userBuf,
                ref uCap,
                domainBuf,
                ref dCap,
                passBuf,
                ref pCap))
            {
                return false;
            }

            string userName = ExtractNullTerminated(userBuf);
            string? domainName = ExtractNullTerminated(domainBuf);
            string password = ExtractNullTerminated(passBuf);

            if (string.IsNullOrWhiteSpace(userName))
            {
                return false;
            }

            if (string.IsNullOrEmpty(domainName))
            {
                int slash = userName.IndexOf('\\');
                if (slash > 0 && slash < userName.Length - 1)
                {
                    domainName = userName[..slash];
                    userName = userName[(slash + 1)..];
                }
                else if (userName.Contains('@'))
                {
                    domainName = null;
                }
                else
                {
                    domainName = string.IsNullOrWhiteSpace(Environment.UserDomainName) ? "." : Environment.UserDomainName;
                }
            }

            bool loggedOn = LogonUserW(userName, domainName, password, Logon32LogonNetwork, Logon32ProviderDefault, out logonToken);
            if (!loggedOn || logonToken == IntPtr.Zero)
            {
                logonToken = IntPtr.Zero;
                loggedOn = LogonUserW(userName, domainName, password, Logon32LogonInteractive, Logon32ProviderDefault, out logonToken);
            }

            if (!loggedOn || logonToken == IntPtr.Zero)
            {
                return false;
            }

            return TokenMatchesCurrentProcessUser(logonToken);
        }
        catch
        {
            return false;
        }
        finally
        {
            if (userBuf is not null)
            {
                Array.Clear(userBuf, 0, userBuf.Length);
            }

            if (domainBuf is not null)
            {
                Array.Clear(domainBuf, 0, domainBuf.Length);
            }

            if (passBuf is not null)
            {
                Array.Clear(passBuf, 0, passBuf.Length);
            }

            if (logonToken != IntPtr.Zero)
            {
                CloseHandle(logonToken);
            }

            if (outAuthBuffer != IntPtr.Zero)
            {
                ZeroMemory(outAuthBuffer, outAuthBufferSize);
                CoTaskMemFree(outAuthBuffer);
            }
        }
    }

    private static bool TokenMatchesCurrentProcessUser(IntPtr logonToken)
    {
        IntPtr currentToken = IntPtr.Zero;
        IntPtr logonUserBuf = IntPtr.Zero;
        IntPtr currentUserBuf = IntPtr.Zero;
        try
        {
            if (!OpenProcessToken(GetCurrentProcess(), TokenQuery, out currentToken) || currentToken == IntPtr.Zero)
            {
                return false;
            }

            if (!TryGetTokenUserBuffer(logonToken, out logonUserBuf)
                || !TryGetTokenUserBuffer(currentToken, out currentUserBuf))
            {
                return false;
            }

            IntPtr logonSid = Marshal.ReadIntPtr(logonUserBuf);
            IntPtr currentSid = Marshal.ReadIntPtr(currentUserBuf);
            if (logonSid == IntPtr.Zero || currentSid == IntPtr.Zero)
            {
                return false;
            }

            return IsValidSid(logonSid) && IsValidSid(currentSid) && EqualSid(logonSid, currentSid);
        }
        finally
        {
            if (logonUserBuf != IntPtr.Zero)
            {
                Marshal.FreeHGlobal(logonUserBuf);
            }

            if (currentUserBuf != IntPtr.Zero)
            {
                Marshal.FreeHGlobal(currentUserBuf);
            }

            if (currentToken != IntPtr.Zero)
            {
                CloseHandle(currentToken);
            }
        }
    }

    private static bool TryGetTokenUserBuffer(IntPtr tokenHandle, out IntPtr buffer)
    {
        buffer = IntPtr.Zero;
        GetTokenInformation(tokenHandle, TokenInformationClassTokenUser, IntPtr.Zero, 0, out uint needed);
        if (needed == 0 || needed > 65_536)
        {
            return false;
        }

        IntPtr allocated = Marshal.AllocHGlobal((int)needed);
        if (!GetTokenInformation(tokenHandle, TokenInformationClassTokenUser, allocated, needed, out _))
        {
            Marshal.FreeHGlobal(allocated);
            return false;
        }

        buffer = allocated;
        return true;
    }

    private static string ExtractNullTerminated(char[] buffer)
    {
        int nul = Array.IndexOf(buffer, '\0');
        return nul >= 0 ? new string(buffer, 0, nul) : new string(buffer);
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

    [DllImport("credui.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CredUnPackAuthenticationBufferW(
        uint dwFlags,
        IntPtr pAuthBuffer,
        uint cbAuthBuffer,
        [Out] char[]? pszUserName,
        ref uint pcchMaxUserName,
        [Out] char[]? pszDomainName,
        ref uint pcchMaxDomainName,
        [Out] char[]? pszPassword,
        ref uint pcchMaxPassword);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LogonUserW(
        string lpszUsername,
        string? lpszDomain,
        string lpszPassword,
        uint dwLogonType,
        uint dwLogonProvider,
        out IntPtr phToken);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool OpenProcessToken(
        IntPtr processHandle,
        uint desiredAccess,
        out IntPtr tokenHandle);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetTokenInformation(
        IntPtr tokenHandle,
        int tokenInformationClass,
        IntPtr tokenInformation,
        uint tokenInformationLength,
        out uint returnLength);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsValidSid(IntPtr pSid);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool EqualSid(IntPtr pSid1, IntPtr pSid2);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr hObject);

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
