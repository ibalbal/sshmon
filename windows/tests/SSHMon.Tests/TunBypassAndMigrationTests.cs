using System.Text.Json;
using SSHMon.Core.Mesh;
using SSHMon.Core.Models;
using SSHMon.Core.Security;
using SSHMon.Terminal.Transport;
using Xunit;

namespace SSHMon.Tests;

public sealed class TunBypassAndMigrationTests
{
    [Fact]
    public void PtyFrameMigrate_MatchesGoProtoConstantAndRoundTrips()
    {
        Assert.Equal((byte)7, MeshPtyFrameCodec.FrameMigrate);
        byte[] encoded = MeshPtyFrameCodec.EncodeFrame(MeshPtyFrameCodec.FrameMigrate, ReadOnlySpan<byte>.Empty);
        Assert.Equal(5, encoded.Length);
        Assert.Equal((byte)7, encoded[0]);
    }

    [Fact]
    public void ServerDefinition_TunBypassPolicy_MatchesMacOsJsonAndResolutionRules()
    {
        var server = new ServerDefinition
        {
            Name = "prod-01",
            Host = "139.224.194.32",
            Username = "root",
            TunBypassPolicy = SshTunBypassPolicy.FollowSystem
        };

        string json = JsonSerializer.Serialize(server);
        Assert.Contains("\"tunBypassPolicy\":\"followSystem\"", json, StringComparison.Ordinal);

        var decoded = JsonSerializer.Deserialize<ServerDefinition>(json);
        Assert.NotNull(decoded);
        Assert.Equal(SshTunBypassPolicy.FollowSystem, decoded!.TunBypassPolicy);
        Assert.False(decoded.ShouldBypassTun(globalSshDirectBypassTun: true));

        var inheritSrv = server with { TunBypassPolicy = SshTunBypassPolicy.Inherit };
        Assert.True(inheritSrv.ShouldBypassTun(globalSshDirectBypassTun: true));
        Assert.False(inheritSrv.ShouldBypassTun(globalSshDirectBypassTun: false));

        var forceBypass = server with { TunBypassPolicy = SshTunBypassPolicy.Bypass };
        Assert.True(forceBypass.ShouldBypassTun(globalSshDirectBypassTun: false));

        // Jump and Mesh routes never inject direct-dial TUN bypass.
        var viaJump = forceBypass with { JumpChannelId = Guid.NewGuid() };
        Assert.False(viaJump.ShouldBypassTun(globalSshDirectBypassTun: true));

        var viaMesh = forceBypass with { PeerNodeId = "node-123" };
        Assert.False(viaMesh.ShouldBypassTun(globalSshDirectBypassTun: true));
    }

    [Fact]
    public void SshUserConfigProxyProbe_DetectsActiveProxyCommandOrProxyJump()
    {
        string noProxy = """
            hostname 139.224.194.32
            proxycommand none
            proxyjump none
            """;
        Assert.False(SshUserConfigProxyProbe.OutputDefinesProxy(noProxy));

        string withCmd = """
            hostname corp.internal
            proxycommand ncat --proxy 127.0.0.1:7890 %h %p
            proxyjump none
            """;
        Assert.True(SshUserConfigProxyProbe.OutputDefinesProxy(withCmd));

        string withJump = """
            hostname db.internal
            proxycommand none
            proxyjump bastion.corp.com
            """;
        Assert.True(SshUserConfigProxyProbe.OutputDefinesProxy(withJump));
    }

    [Fact]
    public void MeshDaemonStatus_DeserializesNetPrefsPortMapAndUdpRelay()
    {
        const string json = """
            {
              "version": "0.7.9",
              "loggedIn": true,
              "signalConnected": true,
              "portMapStatus": "UPnP :51820",
              "udpRelayActive": true,
              "netPrefs": {
                "enablePortMap": true,
                "enablePublicStun": false,
                "directOnly": true,
                "bypassTun": true
              }
            }
            """;
        var status = JsonSerializer.Deserialize<MeshDaemonStatus>(json);
        Assert.NotNull(status);
        Assert.Equal("0.7.9", status!.Version);
        Assert.Equal("UPnP :51820", status.PortMapStatus);
        Assert.True(status.UdpRelayActive);
        Assert.True(status.NetPrefs.EnablePortMap);
        Assert.False(status.NetPrefs.EnablePublicStun);
        Assert.True(status.NetPrefs.DirectOnly);
        Assert.True(status.NetPrefs.BypassTun);
    }
}
