using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using SSHMon.Core.Security;
using SSHMon.Core.Ssh;
using Xunit;

namespace SSHMon.Tests.Core;

public sealed class SecurityTests : IDisposable
{
    private readonly string _tempDir;

    public SecurityTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "sshmon-sec-test-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(_tempDir);
    }

    [Fact]
    public void KnownHostsStore_HandlesTrustChangeResetHashedAndAliasIsolation()
    {
        string file = Path.Combine(_tempDir, "known_hosts");
        var store = new KnownHostsStore(file, includeUserKnownHosts: false);
        byte[] keyA = Encoding.UTF8.GetBytes("ssh-ed25519-key-material-A");
        byte[] keyB = Encoding.UTF8.GetBytes("ssh-ed25519-key-material-B");

        // Unknown initially
        var v1 = store.Verify("10.0.0.10", 2222, "ssh-ed25519", keyA);
        Assert.Equal(HostKeyVerificationStatus.Unknown, v1.Status);
        Assert.StartsWith("SHA256:", v1.FingerprintSha256);

        // Trust -> Matched
        store.TrustHostKey("10.0.0.10", 2222, "ssh-ed25519", keyA);
        var v2 = store.Verify("10.0.0.10", 2222, "ssh-ed25519", keyA);
        Assert.Equal(HostKeyVerificationStatus.Matched, v2.Status);

        // Different key -> Changed (blocked)
        var v3 = store.Verify("10.0.0.10", 2222, "ssh-ed25519", keyB);
        Assert.Equal(HostKeyVerificationStatus.Changed, v3.Status);
        Assert.Equal(v1.FingerprintSha256, v3.ExpectedFingerprintSha256);

        // Alias isolation for same private IP behind two different jump channels
        string alias1 = KnownHostsStore.ComputeHostKeyAlias("10.0.0.10", 22, jumpChannelId: Guid.NewGuid());
        string alias2 = KnownHostsStore.ComputeHostKeyAlias("10.0.0.10", 22, jumpChannelId: Guid.NewGuid());
        Assert.NotEqual(alias1, alias2);
        store.TrustHostKey("10.0.0.10", 22, "ssh-ed25519", keyA, alias1);
        Assert.Equal(HostKeyVerificationStatus.Matched, store.Verify("10.0.0.10", 22, "ssh-ed25519", keyA, alias1).Status);
        Assert.Equal(HostKeyVerificationStatus.Unknown, store.Verify("10.0.0.10", 22, "ssh-ed25519", keyB, alias2).Status);

        // Hashed OpenSSH |1|salt|hmac entry matching
        byte[] salt = RandomNumberGenerator.GetBytes(20);
        using var hmac = new HMACSHA1(salt);
        byte[] digest = hmac.ComputeHash(Encoding.UTF8.GetBytes("hashed.example.com"));
        string hashedLine = $"|1|{Convert.ToBase64String(salt)}|{Convert.ToBase64String(digest)} ssh-ed25519 {Convert.ToBase64String(keyA)}\n";
        File.AppendAllText(file, hashedLine);
        Assert.Equal(HostKeyVerificationStatus.Matched, store.Verify("hashed.example.com", 22, "ssh-ed25519", keyA).Status);

        // One-click reset removes entry -> Unknown again
        int removed = store.ResetHostTrust("10.0.0.10", 2222);
        Assert.True(removed >= 1);
        Assert.Equal(HostKeyVerificationStatus.Unknown, store.Verify("10.0.0.10", 2222, "ssh-ed25519", keyB).Status);
    }

    [Fact]
    public async Task HandshakeLimiter_EnforcesGlobalPerScopeAndSpacing()
    {
        var limiter = new HandshakeLimiter(maxGlobal: 3, maxPerScope: 2, minimumSpacing: TimeSpan.FromMilliseconds(80));
        int currentGlobal = 0;
        int maxObservedGlobal = 0;
        int currentScopeA = 0;
        int maxObservedScopeA = 0;

        var sw = Stopwatch.StartNew();
        var tasks = Enumerable.Range(0, 6).Select(async i =>
        {
            string scope = i < 4 ? "bastion-A" : "bastion-B";
            using var lease = await limiter.AcquireAsync(scope);
            int g = Interlocked.Increment(ref currentGlobal);
            UpdateMax(ref maxObservedGlobal, g);
            if (scope == "bastion-A")
            {
                int s = Interlocked.Increment(ref currentScopeA);
                UpdateMax(ref maxObservedScopeA, s);
            }

            await Task.Delay(35);

            if (scope == "bastion-A")
            {
                Interlocked.Decrement(ref currentScopeA);
            }

            Interlocked.Decrement(ref currentGlobal);
        });

        await Task.WhenAll(tasks);
        sw.Stop();

        Assert.True(maxObservedGlobal <= 3, $"Observed global concurrency {maxObservedGlobal} > 3");
        Assert.True(maxObservedScopeA <= 2, $"Observed per-scope concurrency {maxObservedScopeA} > 2");
        Assert.True(sw.ElapsedMilliseconds >= 180, $"Expected spacing across 4 bastion-A handshakes, elapsed={sw.ElapsedMilliseconds}ms");
    }

    [Fact]
    public void ReconnectPolicy_BackoffJitterCapStabilityAndNonRetryables()
    {
        // Deterministic jitter factor 1.0
        var policy = new ReconnectPolicy(v2Enabled: true, jitterProvider: (_, _) => 1.0);
        policy.StartManually();

        double[] expected = [1, 2, 4, 8, 16, 32, 60, 60];
        foreach (double exp in expected)
        {
            var delay = policy.NextDelay(SshErrorCode.ConnectionFailed);
            Assert.NotNull(delay);
            Assert.Equal(exp, delay!.Value.TotalSeconds, precision: 2);
        }

        // Stability reset after 30s connected
        var t0 = DateTimeOffset.UtcNow;
        policy.MarkConnected(t0);
        var afterStable = policy.NextDelay(SshErrorCode.TimedOut, now: t0.AddSeconds(31));
        Assert.Equal(1.0, afterStable!.Value.TotalSeconds, precision: 2);

        // Wake/network recovery settle delay in [1s, 2s]
        var wakeDelay = policy.ResumeAfterNetworkOrWake();
        Assert.NotNull(wakeDelay);
        Assert.InRange(wakeDelay!.Value.TotalSeconds, 1.0, 2.0);

        // Non-retryable errors MUST return null and clear Desired
        foreach (var fatal in new[] { SshErrorCode.AuthenticationFailed, SshErrorCode.HostKeyChanged, SshErrorCode.InvalidConfiguration, SshErrorCode.Cancelled })
        {
            var p = new ReconnectPolicy(v2Enabled: true);
            p.StartManually();
            Assert.Null(p.NextDelay(fatal));
            Assert.False(p.Desired);
        }
    }

    [Fact]
    public void RedactorAndDpapiStoreAndPrivateNetworkDiagnosticsWork()
    {
        var redactor = new CredentialRedactor();
        redactor.RegisterSecret("MySuperSecret123!");
        string sanitized = redactor.Redact("Auth failed for MySuperSecret123! with Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.abcdef");
        Assert.DoesNotContain("MySuperSecret123!", sanitized);
        Assert.DoesNotContain("eyJhbGci", sanitized);

        var dpapi = new DpapiCredentialStore(Path.Combine(_tempDir, "creds.dpapi"));
        Assert.True(dpapi.Save("SSHMon:abc:pwd", "secret-val"));
        Assert.Equal("secret-val", dpapi.Read("SSHMon:abc:pwd"));
        dpapi.DeleteAllWithPrefix("SSHMon:abc:");
        Assert.Null(dpapi.Read("SSHMon:abc:pwd"));

        Assert.True(LocalNetworkDiagnostics.IsPrivateOrLocalAddress("192.168.1.50"));
        Assert.True(LocalNetworkDiagnostics.IsPrivateOrLocalAddress("10.0.0.1"));
        Assert.True(LocalNetworkDiagnostics.IsPrivateOrLocalAddress("100.64.0.2"));
        Assert.False(LocalNetworkDiagnostics.IsPrivateOrLocalAddress("8.8.8.8"));
        Assert.NotNull(LocalNetworkDiagnostics.BuildHintForFailure("192.168.1.50"));
        Assert.Null(LocalNetworkDiagnostics.BuildHintForFailure("8.8.8.8"));
    }

    private static void UpdateMax(ref int target, int candidate)
    {
        int current;
        while (candidate > (current = Volatile.Read(ref target)))
        {
            if (Interlocked.CompareExchange(ref target, candidate, current) == current)
            {
                break;
            }
        }
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }
}
