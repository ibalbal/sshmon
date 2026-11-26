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
    public void KnownHostsStore_HandlesRsaSha2RevokedCertAuthorityAliasIsolatedResetAndAppPrecedence()
    {
        string appFile = Path.Combine(_tempDir, "app_known_hosts");
        string userFile = Path.Combine(_tempDir, "user_known_hosts");
        byte[] rsaKey = Encoding.UTF8.GetBytes("ssh-rsa-key-material-1");
        byte[] oldKey = Encoding.UTF8.GetBytes("ssh-ed25519-old-stale-key");
        byte[] newKey = Encoding.UTF8.GetBytes("ssh-ed25519-new-rotated-key");
        byte[] revokedKey = Encoding.UTF8.GetBytes("ssh-ed25519-compromised-key");
        byte[] caKey = Encoding.UTF8.GetBytes("ssh-ed25519-ca-key");

        // Pre-populate user known_hosts with ssh-rsa, @cert-authority, @revoked, and a stale entry
        File.WriteAllLines(userFile, [
            $"rsa.example.com ssh-rsa {Convert.ToBase64String(rsaKey)}",
            $"@cert-authority *.ca.example.com ssh-ed25519 {Convert.ToBase64String(caKey)}",
            $"@revoked revoked.example.com ssh-ed25519 {Convert.ToBase64String(revokedKey)}",
            $"rotated.example.com ssh-ed25519 {Convert.ToBase64String(oldKey)}"
        ]);

        var store = new KnownHostsStore(appFile, includeUserKnownHosts: true, userKnownHostsPath: userFile);

        // rsa-sha2-512 and rsa-sha2-256 MUST match stored ssh-rsa cleanly
        Assert.Equal(HostKeyVerificationStatus.Matched, store.Verify("rsa.example.com", 22, "rsa-sha2-512", rsaKey).Status);
        Assert.Equal(HostKeyVerificationStatus.Matched, store.Verify("rsa.example.com", 22, "rsa-sha2-256", rsaKey).Status);

        // Trusting via rsa-sha2-512 normalizes stored algorithm to ssh-rsa
        store.TrustHostKey("rsa2.example.com", 22, "rsa-sha2-512", rsaKey);
        Assert.Equal(HostKeyVerificationStatus.Matched, store.Verify("rsa2.example.com", 22, "ssh-rsa", rsaKey).Status);

        // @cert-authority line MUST be skipped (not treated as regular host key -> Unknown, not Changed!)
        Assert.Equal(HostKeyVerificationStatus.Unknown, store.Verify("web.ca.example.com", 22, "ssh-ed25519", newKey).Status);
        Assert.Equal(HostKeyVerificationStatus.Unknown, store.Verify("web.ca.example.com", 22, "ssh-ed25519", caKey).Status);

        // @revoked MUST block matching key even if also trusted in app known_hosts
        store.TrustHostKey("revoked.example.com", 22, "ssh-ed25519", revokedKey);
        var revokedResult = store.Verify("revoked.example.com", 22, "ssh-ed25519", revokedKey);
        Assert.Equal(HostKeyVerificationStatus.Changed, revokedResult.Status);
        Assert.Equal("REVOKED", revokedResult.ExpectedFingerprintSha256);

        // Stale entry in user known_hosts triggers Changed before app re-trust;
        // after explicit TrustHostKey in app known_hosts, app entry takes precedence!
        Assert.Equal(HostKeyVerificationStatus.Changed, store.Verify("rotated.example.com", 22, "ssh-ed25519", newKey).Status);
        store.TrustHostKey("rotated.example.com", 22, "ssh-ed25519", newKey);
        Assert.Equal(HostKeyVerificationStatus.Matched, store.Verify("rotated.example.com", 22, "ssh-ed25519", newKey).Status);

        // Alias-isolated reset MUST NOT delete direct-host trust for the same private IP
        string alias = KnownHostsStore.ComputeHostKeyAlias("10.0.0.10", 22, jumpChannelId: Guid.NewGuid());
        store.TrustHostKey("10.0.0.10", 22, "ssh-ed25519", oldKey); // direct host
        store.TrustHostKey("10.0.0.10", 22, "ssh-ed25519", newKey, alias); // behind jump
        int removedAlias = store.ResetHostTrust("10.0.0.10", 22, alias);
        Assert.Equal(1, removedAlias);
        Assert.Equal(HostKeyVerificationStatus.Unknown, store.Verify("10.0.0.10", 22, "ssh-ed25519", newKey, alias).Status);
        Assert.Equal(HostKeyVerificationStatus.Matched, store.Verify("10.0.0.10", 22, "ssh-ed25519", oldKey).Status);

        // IPv6 bracket normalization in TrustHostKey & ResetHostTrust
        store.TrustHostKey("[fe80::1]", 2222, "ssh-ed25519", newKey);
        Assert.Equal(HostKeyVerificationStatus.Matched, store.Verify("fe80::1", 2222, "ssh-ed25519", newKey).Status);
        Assert.Equal(1, store.ResetHostTrust("[fe80::1]", 2222));
        Assert.Equal(HostKeyVerificationStatus.Unknown, store.Verify("fe80::1", 2222, "ssh-ed25519", newKey).Status);
    }

    [Fact]
    public async Task HandshakeLimiter_PreventsHeadOfLineBlockingAcrossScopesAndSpacesSameScope()
    {
        var limiter = new HandshakeLimiter(maxGlobal: 3, maxPerScope: 1, minimumSpacing: TimeSpan.FromMilliseconds(90));

        // Saturate scope A and enqueue a waiter for scope A
        using var leaseA1 = await limiter.AcquireAsync("scope-A");
        var waiterA2 = limiter.AcquireAsync("scope-A");

        // Scope B MUST enter immediately despite queued waiter on saturated scope A!
        var swB = Stopwatch.StartNew();
        using (var leaseB = await limiter.AcquireAsync("scope-B").WaitAsync(TimeSpan.FromMilliseconds(500)))
        {
            swB.Stop();
            Assert.True(swB.ElapsedMilliseconds < 250, $"Scope B was head-of-line blocked for {swB.ElapsedMilliseconds}ms");
        }

        // Release A1 so A2 completes cleanly
        leaseA1.Dispose();
        using var leaseA2 = await waiterA2.WaitAsync(TimeSpan.FromSeconds(1));
        Assert.NotNull(leaseA2);

        // Atomic spacing test for 2 concurrent acquisitions in a single scope with maxPerScope=2
        var spacingLimiter = new HandshakeLimiter(maxGlobal: 4, maxPerScope: 2, minimumSpacing: TimeSpan.FromMilliseconds(100));
        var startSw = Stopwatch.StartNew();
        var t1 = Task.Run(async () =>
        {
            using var l = await spacingLimiter.AcquireAsync("burst-scope");
            return startSw.ElapsedMilliseconds;
        });
        var t2 = Task.Run(async () =>
        {
            using var l = await spacingLimiter.AcquireAsync("burst-scope");
            return startSw.ElapsedMilliseconds;
        });
        long[] times = await Task.WhenAll(t1, t2);
        Array.Sort(times);
        Assert.True(times[1] - times[0] >= 70, $"Concurrent slots bypassed minimumSpacing: t0={times[0]}ms, t1={times[1]}ms");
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

        // Canonical passphrase key matches BuildKey(prefix, "passphrase")
        string prefix = CredentialKeyBuilder.BuildPrefix("srv-1", "10.0.0.1", 22, "root");
        Assert.Equal(
            CredentialKeyBuilder.BuildKey(prefix, "passphrase"),
            CredentialKeyBuilder.BuildPassphraseKey(prefix, "/home/user/.ssh/id_ed25519"));

        Assert.True(LocalNetworkDiagnostics.IsPrivateOrLocalAddress("192.168.1.50"));
        Assert.True(LocalNetworkDiagnostics.IsPrivateOrLocalAddress("10.0.0.1"));
        Assert.True(LocalNetworkDiagnostics.IsPrivateOrLocalAddress("100.64.0.2"));
        Assert.False(LocalNetworkDiagnostics.IsPrivateOrLocalAddress("8.8.8.8"));
        Assert.NotNull(LocalNetworkDiagnostics.BuildHintForFailure("192.168.1.50"));
        Assert.Null(LocalNetworkDiagnostics.BuildHintForFailure("8.8.8.8"));
    }

    [Fact]
    public void DpapiCredentialStore_PreservesCorruptFileAndCreatesBackupInsteadOfWiping()
    {
        string path = Path.Combine(_tempDir, "corrupt-creds.dpapi");
        byte[] corruptPayload = Encoding.UTF8.GetBytes("not-valid-dpapi-or-json!!!");
        File.WriteAllBytes(path, corruptPayload);

        var store = new DpapiCredentialStore(path);

        // Read returns null without destroying file and creates a .corrupt-* backup once
        Assert.Null(store.Read("SSHMon:any:key"));
        Assert.Equal(corruptPayload, File.ReadAllBytes(path));
        string[] backups = Directory.GetFiles(_tempDir, "corrupt-creds.dpapi.corrupt-*");
        Assert.Single(backups);
        Assert.Equal(corruptPayload, File.ReadAllBytes(backups[0]));

        // Save MUST fail safely (return false) and preserve original corrupt file instead of wiping
        Assert.False(store.Save("SSHMon:new:key", "new-secret"));
        Assert.Equal(corruptPayload, File.ReadAllBytes(path));
        // Still only 1 backup created (not spammed on repeated operations)
        Assert.Single(Directory.GetFiles(_tempDir, "corrupt-creds.dpapi.corrupt-*"));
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
