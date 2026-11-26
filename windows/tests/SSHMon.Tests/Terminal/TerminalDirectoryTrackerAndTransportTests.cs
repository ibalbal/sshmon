using System.IO;
using System.Text;
using SSHMon.Terminal.State;
using SSHMon.Terminal.Transport;
using Xunit;

namespace SSHMon.Tests.Terminal;

public sealed class TerminalDirectoryTrackerAndTransportTests
{
    [Fact]
    public void DirectoryTracker_Tier1Osc7_UnescapesPosixAndWindowsFileUris()
    {
        var tracker = new TerminalDirectoryTracker { Username = "deploy" };
        var events = new List<TerminalDirectoryChangedEventArgs>();
        tracker.DirectoryChanged += (_, e) => events.Add(e);

        Assert.True(tracker.HandleOsc7("file://prod-01/var/log/nginx"));
        Assert.Equal("/var/log/nginx", tracker.CurrentDirectory);
        Assert.Equal(TerminalDirectorySource.Osc7, events[^1].Source);

        // Duplicate report does not fire redundant event
        Assert.False(tracker.HandleOsc7("file://prod-01/var/log/nginx"));
        Assert.Single(events);

        // URL-encoded spaces
        Assert.True(tracker.HandleOsc7("file://prod-01/home/deploy/my%20project"));
        Assert.Equal("/home/deploy/my project", tracker.CurrentDirectory);
        Assert.Equal("~/my project", tracker.CompactDirectory);

        // Windows file URI
        Assert.Equal("C:/Users/Admin/Code", TerminalDirectoryTracker.ParseOsc7Path("file:///C:/Users/Admin/Code"));
    }

    [Theory]
    [InlineData("deploy@prod:/var/log/app$", "/var/log/app")]
    [InlineData("[root@db ~/backups]#", "~/backups")]
    [InlineData("dev@mac ~/Downloads %", "~/Downloads")]
    [InlineData("~/projects/sshmon git:(main) ❯", "~/projects/sshmon")]
    [InlineData(@"PS C:\Users\Admin\Downloads>", @"C:\Users\Admin\Downloads")]
    [InlineData(@"C:\Windows\System32>", @"C:\Windows\System32")]
    public void DirectoryTracker_Tier2PromptRegex_ParsesBashZshP10kPowerShellAndCmd(string prompt, string expectedDir)
    {
        Assert.Equal(expectedDir, TerminalDirectoryTracker.ExtractDirectoryFromPromptPrefix(prompt));
    }

    [Fact]
    public void DirectoryTracker_Tier3CdHeuristic_TracksRelativeAndChainedCommands()
    {
        var tracker = new TerminalDirectoryTracker();
        tracker.HandleOsc7("file://host/srv/sshmon");

        Assert.True(tracker.HandleCommandSubmitted("deploy@host:/srv/sshmon$ cd ../nginx"));
        Assert.Equal("/srv/nginx", tracker.CurrentDirectory);

        Assert.True(tracker.HandleCommandSubmitted("deploy@host:/srv/nginx$ ls -la && cd -P -- /var/log"));
        Assert.Equal("/var/log", tracker.CurrentDirectory);

        // Dynamic shell variable target is safely ignored
        Assert.Null(TerminalDirectoryTracker.ExtractCdTarget("$ cd $TARGET_DIR"));
    }

    [Fact]
    public void BuiltInThemes_ExposeAll7CalibratedThemesWith16AnsiColors()
    {
        Assert.Equal(7, TerminalThemes.All.Count);
        foreach (var theme in TerminalThemes.All)
        {
            Assert.Equal(16, theme.AnsiPalette.Length);
            Assert.False(string.IsNullOrWhiteSpace(theme.Name));
        }

        Assert.False(TerminalThemes.CatppuccinLatte.IsDark);
        Assert.True(TerminalThemes.SshMonGraphite.IsDark);
        Assert.Same(TerminalThemes.TokyoNight, TerminalThemes.GetById("tokyo_night"));
    }

    [Fact]
    public async Task MeshPtyFrameCodec_RoundTripsAllFrameTypes()
    {
        using var ms = new MemoryStream();
        byte[] dataFrame = MeshPtyFrameCodec.EncodeFrame(MeshPtyFrameCodec.FrameData, "hello mesh"u8);
        byte[] resizeFrame = MeshPtyFrameCodec.EncodeResize(120, 40);
        byte[] exitFrame = MeshPtyFrameCodec.EncodeFrame(MeshPtyFrameCodec.FrameExit, "{\"exitCode\":42}"u8);
        byte[] pingFrame = MeshPtyFrameCodec.EncodeFrame(MeshPtyFrameCodec.FramePing, ReadOnlySpan<byte>.Empty);

        await ms.WriteAsync(dataFrame);
        await ms.WriteAsync(resizeFrame);
        await ms.WriteAsync(exitFrame);
        await ms.WriteAsync(pingFrame);
        ms.Position = 0;

        var f1 = await MeshPtyFrameCodec.ReadFrameAsync(ms, CancellationToken.None);
        Assert.NotNull(f1);
        Assert.Equal(MeshPtyFrameCodec.FrameData, f1!.Value.FrameType);
        Assert.Equal("hello mesh", Encoding.UTF8.GetString(f1.Value.Payload));

        var f2 = await MeshPtyFrameCodec.ReadFrameAsync(ms, CancellationToken.None);
        Assert.Equal(MeshPtyFrameCodec.FrameResize, f2!.Value.FrameType);
        Assert.Contains("\"cols\":120", Encoding.UTF8.GetString(f2.Value.Payload));

        var f3 = await MeshPtyFrameCodec.ReadFrameAsync(ms, CancellationToken.None);
        Assert.Equal(MeshPtyFrameCodec.FrameExit, f3!.Value.FrameType);
        Assert.Equal(42, MeshPtyFrameCodec.ParseExitCode(f3.Value.Payload));

        var f4 = await MeshPtyFrameCodec.ReadFrameAsync(ms, CancellationToken.None);
        Assert.Equal(MeshPtyFrameCodec.FramePing, f4!.Value.FrameType);
        Assert.Empty(f4.Value.Payload);
    }

    [Fact]
    public void MeshPeerPtyTransport_ResolvesTcpPointerFile_ControlToken_AndUpgradeHeaders()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), "sshmon-pty-test-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(tempDir);
        try
        {
            string sockFile = Path.Combine(tempDir, "control.sock");
            string tokenFile = Path.Combine(tempDir, "control.token");
            File.WriteAllText(sockFile, "tcp://127.0.0.1:48291\n");
            File.WriteAllText(tokenFile, "secret-local-token-xyz\n");

            Assert.Equal("tcp://127.0.0.1:48291", MeshPeerPtyTransport.ResolveControlEndpoint(sockFile));

            var opts = new MeshPeerPtyOptions
            {
                ControlEndpoint = sockFile,
                PeerNodeId = "node-abc"
            };
            string? resolvedToken = MeshPeerPtyTransport.ResolveControlToken(opts);
            Assert.Equal("secret-local-token-xyz", resolvedToken);

            string req = MeshPeerPtyTransport.BuildUpgradeRequest(
                peerNodeId: "node-abc",
                cols: 120,
                rows: 36,
                termType: "xterm-256color",
                sessionId: "sess-1",
                resumeOffset: 8192,
                controlToken: resolvedToken);

            Assert.Contains("POST /v1/bridge/pty?peer=node-abc&cols=120&rows=36&term=xterm-256color&sessionId=sess-1&resumeOffset=8192 HTTP/1.1", req);
            Assert.Contains("Connection: Upgrade", req);
            Assert.Contains("Upgrade: sshmon-bridge", req);
            Assert.Contains("X-SSHMon-Control-Token: secret-local-token-xyz", req);
        }
        finally
        {
            try { Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }

    [Fact]
    public async Task DemoTerminalTransport_RespondsToCdWithOsc7AndSupportsTopAltScreen()
    {
        await using var demo = new DemoTerminalTransport();
        var received = new StringBuilder();
        demo.DataReceived += (_, mem) => received.Append(Encoding.UTF8.GetString(mem.Span));

        await demo.ConnectAsync(80, 24);
        Assert.True(demo.IsConnected);
        Assert.Contains("\x1b]7;file://prod-web-01/srv/sshmon\x07", received.ToString());

        received.Clear();
        await demo.SendAsync("cd /var/log\r"u8.ToArray());
        await Task.Delay(50);
        Assert.Contains("\x1b]7;file://prod-web-01/var/log\x07", received.ToString());

        received.Clear();
        await demo.SendAsync("top\r"u8.ToArray());
        await Task.Delay(50);
        Assert.Contains("\x1b[?1049h", received.ToString());

        received.Clear();
        await demo.SendAsync("q"u8.ToArray());
        await Task.Delay(50);
        Assert.Contains("\x1b[?1049l", received.ToString());
    }
}
