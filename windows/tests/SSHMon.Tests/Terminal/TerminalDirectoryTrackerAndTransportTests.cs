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

        // Underscore hostname & unescaped `#`/`?` in path (System.Uri would reject underscore host or truncate at `#`/`?`)
        Assert.Equal("/var/log", TerminalDirectoryTracker.ParseOsc7Path("file://web_01/var/log"));
        Assert.Equal("/srv/c#/app?v1", TerminalDirectoryTracker.ParseOsc7Path("file://web_01/srv/c#/app?v1"));
        Assert.True(tracker.HandleOsc7("file://web_01/var/log/app"));
        Assert.Equal("/var/log/app", tracker.CurrentDirectory);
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

        // Dynamic shell variable target and `cd -` are safely ignored
        Assert.Null(TerminalDirectoryTracker.ExtractCdTarget("$ cd $TARGET_DIR"));
        Assert.Null(TerminalDirectoryTracker.ExtractCdTarget("deploy@host:/var/log$ cd -"));
        Assert.Null(TerminalDirectoryTracker.ExtractCdTarget("deploy@host:/var/log$ cd /tmp && cd -"));
        Assert.False(tracker.HandleCommandSubmitted("deploy@host:/var/log$ cd -"));
        Assert.Equal("/var/log", tracker.CurrentDirectory);
    }

    [Fact]
    public void BuiltInThemes_ExposeCalibratedThemesWith16AnsiColors_AndResolveAdaptiveTheme()
    {
        Assert.Equal(9, TerminalThemes.All.Count);
        foreach (var theme in TerminalThemes.All)
        {
            Assert.Equal(16, theme.AnsiPalette.Length);
            Assert.False(string.IsNullOrWhiteSpace(theme.Name));
        }

        Assert.Equal("adaptive", TerminalThemes.Adaptive.Id);
        Assert.Equal("自适应 (跟随外观)", TerminalThemes.Adaptive.Name);

        // Adaptive resolves to Graphite Dark in dark app mode and Quartz Light (#F8F9FB / #1C232B) in light mode
        var darkResolved = TerminalThemes.Resolve("adaptive", isAppDark: true);
        Assert.True(darkResolved.IsDark);
        Assert.Same(TerminalThemes.SshMonGraphite, darkResolved);

        var lightResolved = TerminalThemes.Resolve("adaptive", isAppDark: false);
        Assert.False(lightResolved.IsDark);
        Assert.Equal(0xF8F9FBu, lightResolved.BackgroundRgb);
        Assert.Equal(0x1C232Bu, lightResolved.ForegroundRgb);

        // Explicit non-adaptive themes stay fixed regardless of app appearance
        Assert.Same(TerminalThemes.TokyoNight, TerminalThemes.Resolve("tokyo_night", isAppDark: false));

        Assert.False(TerminalThemes.CatppuccinLatte.IsDark);
        Assert.True(TerminalThemes.SshMonGraphite.IsDark);
        Assert.Same(TerminalThemes.TokyoNight, TerminalThemes.GetById("tokyo_night"));
    }

    [Fact]
    public void SshShellTerminalTransport_FormatsHostPort_RouteLabels_AndDefaultsFailClosedHostKey()
    {
        Assert.Equal("[::1]:22", SshShellTerminalTransport.FormatHostPort("::1", 22));
        Assert.Equal("[fe80::1]:2222", SshShellTerminalTransport.FormatHostPort("[fe80::1]", 2222));
        Assert.Equal("10.0.0.5:22", SshShellTerminalTransport.FormatHostPort("10.0.0.5", 22));

        var directOpts = new SshConnectionOptions { Host = "10.0.0.5", Username = "deploy" };
        Assert.False(directOpts.AllowUntrustedHostKeyFallback);
        Assert.True(directOpts.KeepAliveEnabled);
        Assert.Equal("SSH 直连", new SshShellTerminalTransport(directOpts).RouteLabel);

        var bypassOpts = directOpts with { BypassTun = true };
        Assert.Equal("直连绕过 TUN", new SshShellTerminalTransport(bypassOpts).RouteLabel);

        var jumpOpts = directOpts with { JumpHost = new SshConnectionOptions { Host = "bastion", Username = "jump" } };
        Assert.Equal("跳板 SSH", new SshShellTerminalTransport(jumpOpts).RouteLabel);

        var meshOpts = directOpts with { MeshPeerNodeId = "peer-1", MeshControlSocketPath = "control.sock" };
        Assert.Equal("Mesh 穿透 SSH", new SshShellTerminalTransport(meshOpts).RouteLabel);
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

        // Unhandled CSI sequences (Right arrow `\x1b[C`, Delete `\x1b[3~`) must be consumed without echoing `[C` / `[3~`
        received.Clear();
        await demo.SendAsync("\x1b[C\x1b[3~echo ok\r"u8.ToArray());
        await Task.Delay(50);
        string outText = received.ToString();
        Assert.DoesNotContain("[C", outText, StringComparison.Ordinal);
        Assert.DoesNotContain("[3~", outText, StringComparison.Ordinal);
        Assert.Contains("ok", outText, StringComparison.Ordinal);
    }
}
