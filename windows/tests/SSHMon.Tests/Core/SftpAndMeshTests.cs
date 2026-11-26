using System.IO;
using System.Net;
using System.Net.Http;
using System.Text;
using SSHMon.Core.Demo;
using SSHMon.Core.Mesh;
using SSHMon.Core.Sftp;
using Xunit;

namespace SSHMon.Tests.Core;

public sealed class SftpAndMeshTests
{
    [Fact]
    public void SftpPath_NormalizesPosixAndWindowsDrivePathsAndValidatesNames()
    {
        Assert.Equal("/", SftpPath.Normalize(""));
        Assert.Equal("/var/log", SftpPath.Normalize("/var/www/../log/./"));
        Assert.Equal("/C:/Users/Admin/Documents", SftpPath.Normalize(@"C:\Users\Admin\Documents"));
        Assert.Equal("/C:/srv/app", SftpPath.Normalize(@"/C:/srv\work\..\app"));
        Assert.Equal("/etc/nginx/nginx.conf", SftpPath.Join("/etc/nginx/", "nginx.conf"));
        Assert.Equal("/etc/nginx", SftpPath.Parent("/etc/nginx/nginx.conf"));
        Assert.Equal("/", SftpPath.Parent("/etc"));

        var crumbs = SftpPath.Breadcrumbs("/var/log/app");
        Assert.Equal(4, crumbs.Count);
        Assert.Equal(("/", "/"), crumbs[0]);
        Assert.Equal(("app", "/var/log/app"), crumbs[3]);

        Assert.Equal("file.txt", SftpPath.ValidateSingleName(" file.txt "));
        Assert.Throws<SftpException>(() => SftpPath.ValidateSingleName(".."));
        Assert.Throws<SftpException>(() => SftpPath.ValidateSingleName("a/b"));

        var existing = new HashSet<string> { "report.pdf", "report-2.pdf" };
        Assert.Equal("report-3.pdf", SftpDirectoryEntry.UniqueNonConflictingName("report.pdf", existing));
        Assert.Equal(0x1EDu, SftpDirectoryEntry.ParseOctalPermissions("755"));
        Assert.Null(SftpDirectoryEntry.ParseOctalPermissions("999"));

        var entry = new SftpDirectoryEntry("app", "/srv/app", SftpEntryKind.Directory, Permissions: 0x41ED);
        Assert.Equal("drwxr-xr-x", entry.PermissionText);
        Assert.Equal("755", entry.OctalPermissions);
    }

    [Theory]
    [InlineData(0x1A4u, (short)644)]
    [InlineData(0x1EDu, (short)755)]
    [InlineData(0x3FFu, (short)1777)]
    [InlineData(0x1B4u, (short)664)]
    [InlineData(0x81A4u, (short)644)]
    [InlineData(0x41EDu, (short)755)]
    public void SftpService_ToSshNetOctalMode_ConvertsPosixBitmasksAccurately(uint posixMode, short expectedOctal)
    {
        Assert.Equal(expectedOctal, SftpService.ToSshNetOctalMode(posixMode));
    }

    [Fact]
    public async Task DemoVirtualSftp_SupportsRecursiveDirectoryUploadAndDownload()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), "sshmon-sftp-dir-" + Guid.NewGuid().ToString("N")[..8]);
        string uploadRoot = Path.Combine(tempDir, "bundle");
        string downloadParent = Path.Combine(tempDir, "out");
        Directory.CreateDirectory(Path.Combine(uploadRoot, "sub"));
        Directory.CreateDirectory(downloadParent);
        File.WriteAllText(Path.Combine(uploadRoot, "a.txt"), "alpha");
        File.WriteAllText(Path.Combine(uploadRoot, "sub", "b.txt"), "beta");

        try
        {
            var fs = new DemoVirtualSftp("demo-01");
            var uploadedIds = await fs.EnqueueUploadDirectoryAsync(uploadRoot, "/srv/app");
            Assert.Equal(2, uploadedIds.Count);

            var (aText, _) = await fs.ReadTextFileAsync("/srv/app/bundle/a.txt");
            var (bText, _) = await fs.ReadTextFileAsync("/srv/app/bundle/sub/b.txt");
            Assert.Equal("alpha", aText);
            Assert.Equal("beta", bText);

            var downloadedIds = await fs.EnqueueDownloadDirectoryAsync("/srv/app/bundle", downloadParent);
            Assert.Equal(2, downloadedIds.Count);
            Assert.Equal("alpha", File.ReadAllText(Path.Combine(downloadParent, "bundle", "a.txt")));
            Assert.Equal("beta", File.ReadAllText(Path.Combine(downloadParent, "bundle", "sub", "b.txt")));
        }
        finally
        {
            try { Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }

    [Fact]
    public void MeshDaemonController_AreStatusesEqual_ComparesNestedListsStructurally()
    {
        static MeshDaemonStatus MakeStatus(long rtt = 12) => new()
        {
            Running = true,
            Version = "0.8.0",
            Pid = 100,
            LoggedIn = true,
            ServerUrl = "https://mesh.sshmon.app",
            SignalConnected = true,
            SelfNodeId = "node-1",
            SelfPolicy = new MeshNodeSelfPolicy
            {
                AllowHostMetrics = true,
                ActAsConnector = true,
                SubnetPolicy = new MeshSubnetPolicy { Mode = MeshSubnetMode.CustomList, AllowedRules = ["10.0.0.0/24"] }
            },
            NetPrefs = new MeshNetPreferences { EnablePortMap = true, PublicStunServers = ["stun.example.com:3478"] },
            Peers =
            [
                new MeshPeerRuntimeStatus
                {
                    LinkType = MeshLinkType.Direct,
                    RttMillis = rtt,
                    Node = new MeshNodeInfo
                    {
                        Id = "peer-1",
                        Name = "Lab",
                        Online = true,
                        LanSubnets = ["192.168.1.0/24"],
                        Endpoints = [new MeshCandidateEndpoint { Addr = "1.2.3.4:51820", Kind = "srflx" }]
                    }
                }
            ]
        };

        // Two distinct instances with separate List<T> allocations must be structurally equal
        Assert.True(MeshDaemonController.AreStatusesEqual(MakeStatus(12), MakeStatus(12)));
        Assert.False(MeshDaemonController.AreStatusesEqual(MakeStatus(12), MakeStatus(25)));
    }

    [Fact]
    public void MeshShareLinkParser_ParsesValidCodesAndDeepLinksAndRejectsUnsafeUrls()
    {
        var raw = MeshShareLinkParser.Parse("sm-8k2p-9x4a");
        Assert.NotNull(raw);
        Assert.Equal("SM-8K2P-9X4A", raw!.Code);
        Assert.Null(raw.ServerUrl);

        var deep = MeshShareLinkParser.Parse("sshmon://share/SM-8K2P-9X4A?server=https://mesh.sshmon.app/");
        Assert.NotNull(deep);
        Assert.Equal("SM-8K2P-9X4A", deep!.Code);
        Assert.Equal("https://mesh.sshmon.app", deep.ServerUrl);

        var queryForm = MeshShareLinkParser.Parse("sshmon://share?code=SM-ABCD-1234&server=http://127.0.0.1:8090/");
        Assert.NotNull(queryForm);
        Assert.Equal("SM-ABCD-1234", queryForm!.Code);
        Assert.Equal("http://127.0.0.1:8090", queryForm.ServerUrl);

        // Plain HTTP on non-loopback public host MUST be rejected
        Assert.Null(MeshShareLinkParser.Parse("sshmon://share/SM-8K2P-9X4A?server=http://evil.example.com"));
        // Invalid share code rejected
        Assert.Null(MeshShareLinkParser.Parse("INVALID-CODE"));
        // Fragment or userinfo rejected
        Assert.Null(MeshShareLinkParser.Parse("sshmon://user@share/SM-8K2P-9X4A"));

        // Subnet rules preserve port lists
        var rules = MeshSubnetPolicy.ParseRules("10.0.0.0/24:80,443, 192.168.1.10:22");
        Assert.Equal(["10.0.0.0/24:80,443", "192.168.1.10:22"], rules);

        // Daemon version comparison
        Assert.True(MeshDaemonStatus.IsVersionCompatible("0.8.0"));
        Assert.True(MeshDaemonStatus.IsVersionCompatible("v0.7.6"));
        Assert.False(MeshDaemonStatus.IsVersionCompatible("0.7.5"));
    }

    [Fact]
    public async Task DemoFleetService_ProvidesSixServersMetricsHistoryAndVirtualSftp()
    {
        using var demo = new DemoFleetService();
        Assert.Equal(6, demo.Servers.Count);
        Assert.Equal(
            ["production-01", "production-02", "mysql-01", "cache-01", "worker-01", "staging"],
            demo.Servers.Select(s => s.Name).ToArray());

        var firstId = demo.Servers[0].Id;
        int updates = 0;
        demo.SnapshotUpdated += (id, _) => { if (id == firstId) updates++; };
        demo.StepOnce(DateTimeOffset.UtcNow);
        Assert.Equal(1, updates);

        var history = demo.GenerateHistorySamples(firstId, TimeSpan.FromHours(1));
        Assert.True(history.Count > 100);
        // Verify disconnect gap exists between sessions
        Assert.True(history.Select(h => h.SessionId).Distinct().Count() >= 2);

        // Virtual SFTP operations
        var sftp = demo.GetVirtualSftp(firstId);
        var entries = await sftp.ListDirectoryAsync("/srv/app");
        Assert.Contains(entries, e => e.Name == "docker-compose.yml");

        await sftp.WriteTextFileAsync("hello demo\n", "/srv/app/note.txt");
        var (text, _) = await sftp.ReadTextFileAsync("/srv/app/note.txt");
        Assert.Equal("hello demo\n", text);
        await sftp.DeleteFileAsync("/srv/app/note.txt");
    }

    [Fact]
    public async Task MeshIpcClient_SupportsTcpFallbackEndpointAndControlTokenHeader()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), "sshmon-ipc-test-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(tempDir);
        try
        {
            string sockFile = Path.Combine(tempDir, "control.sock");
            string tokenFile = Path.Combine(tempDir, "control.token");
            File.WriteAllText(sockFile, "tcp://127.0.0.1:45123\n");
            File.WriteAllText(tokenFile, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n");

            Assert.True(MeshIpcClient.TryParseTcpFallbackEndpoint(sockFile, out var ep));
            Assert.Equal(IPAddress.Loopback, ep.Address);
            Assert.Equal(45123, ep.Port);

            // Reject non-loopback TCP target
            File.WriteAllText(sockFile, "tcp://192.168.1.50:45123\n");
            Assert.False(MeshIpcClient.TryParseTcpFallbackEndpoint(sockFile, out _));

            // Verify X-SSHMon-Control-Token header is attached to HTTP requests
            string? capturedToken = null;
            using var stubHandler = new StubHttpHandler(req =>
            {
                if (req.Headers.TryGetValues("X-SSHMon-Control-Token", out var values))
                {
                    capturedToken = values.FirstOrDefault();
                }

                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"running":true,"version":"0.8.0","pid":123,"loggedIn":false}""", Encoding.UTF8, "application/json")
                };
            });
            using var http = new HttpClient(stubHandler) { BaseAddress = new Uri("http://localhost") };
            using var client = new MeshIpcClient(http, sockFile, tempDir);

            var status = await client.GetStatusAsync();
            Assert.True(status.Running);
            Assert.Equal("0.8.0", status.Version);
            Assert.Equal("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", capturedToken);
        }
        finally
        {
            try { Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }

    private sealed class StubHttpHandler(Func<HttpRequestMessage, HttpResponseMessage> responder) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(responder(request));
    }
}
