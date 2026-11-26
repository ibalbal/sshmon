using System.IO;
using SSHMon.Core.Models;
using SSHMon.Core.Persistence;
using Xunit;

namespace SSHMon.Tests.Core;

public sealed class ConfigurationArchiveTests : IDisposable
{
    private readonly string _tempDir;

    public ConfigurationArchiveTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "sshmon-cfg-test-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(_tempDir);
    }

    [Fact]
    public void DecodesRealMacOsArchiveJsonAndMergesWithoutLoss()
    {
        // Exact JSON structure exported by macOS SSHMonConfigurationArchive
        string macJson = """
        {
          "app": "SSH Mon",
          "defaultPanelPreferences": {
            "allSpaces": true,
            "alwaysOnTop": true,
            "appearance": "dark",
            "clickThrough": false,
            "compact": false,
            "hiddenModules": ["processes"],
            "moduleOrder": ["cpu", "memory", "network", "disks", "containers", "processes"],
            "opacity": 0.94,
            "width": 340,
            "workspaceColumnOrder": ["monitor", "sftp", "terminal"]
          },
          "dockPreferences": {
            "carouselEnabled": true,
            "carouselInterval": 6,
            "expanded": true,
            "favorites": ["11111111-1111-1111-1111-111111111111"],
            "hoverPreview": true,
            "order": ["11111111-1111-1111-1111-111111111111"],
            "rotationExcluded": []
          },
          "exportedAt": "2026-11-20T08:30:00Z",
          "jumpChannels": [
            {
              "authentication": "privateKey",
              "host": "bastion.corp.example",
              "id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
              "identityFile": "~/.ssh/id_ed25519",
              "name": "Corp Bastion",
              "port": 2222,
              "username": "ops"
            }
          ],
          "schemaVersion": 1,
          "servers": [
            {
              "authentication": "agent",
              "connectionTimeoutSeconds": 25,
              "host": "10.0.1.50",
              "id": "11111111-1111-1111-1111-111111111111",
              "isPeerSelfHost": false,
              "jumpChannelID": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
              "name": "prod-api-01",
              "port": 22,
              "privateKeyPath": "",
              "username": "ubuntu",
              "usesSSHConfig": false
            }
          ]
        }
        """;

        var archive = ConfigurationArchive.Decode(macJson);
        Assert.Equal(1, archive.SchemaVersion);
        Assert.Single(archive.JumpChannels);
        Assert.Single(archive.Servers);
        Assert.Equal("Corp Bastion", archive.JumpChannels[0].Name);
        Assert.Equal(SshAuthenticationMethod.PrivateKey, archive.JumpChannels[0].Authentication);
        Assert.Equal("prod-api-01", archive.Servers[0].Name);
        Assert.Equal(archive.JumpChannels[0].Id, archive.Servers[0].JumpChannelId);
        Assert.Equal(AppThemeMode.Dark, archive.DefaultPanelPreferences.Appearance);
        Assert.Equal([WorkspaceColumn.Monitor, WorkspaceColumn.Sftp, WorkspaceColumn.Terminal], archive.DefaultPanelPreferences.WorkspaceColumnOrderList);

        // Merge into existing fleet that already has the same bastion (different UUID)
        var existingJumpId = Guid.NewGuid();
        var existingJump = new JumpChannel
        {
            Id = existingJumpId,
            Name = "Existing Bastion",
            Host = "bastion.corp.example",
            Port = 2222,
            Username = "ops",
            Authentication = SshAuthenticationMethod.PrivateKey,
            IdentityFile = "~/.ssh/id_ed25519"
        };

        var merge1 = archive.MergeInto([], [existingJump]);
        Assert.Equal(0, merge1.AddedChannels);
        Assert.Equal(1, merge1.AddedServers);
        // Jump reference must be remapped to existingJumpId
        Assert.Equal(existingJumpId, merge1.Servers[0].JumpChannelId);

        // Re-importing the exact same archive adds 0 duplicates
        var merge2 = archive.MergeInto(merge1.Servers, merge1.JumpChannels);
        Assert.Equal(0, merge2.AddedChannels);
        Assert.Equal(0, merge2.AddedServers);

        // Round-trip re-encode
        byte[] reencoded = archive.Encode();
        var decodedAgain = ConfigurationArchive.Decode(reencoded);
        Assert.Equal(archive.Servers[0].Host, decodedAgain.Servers[0].Host);
    }

    [Fact]
    public void RejectsOversizedUnsupportedVersionAndDanglingJumpReference()
    {
        byte[] tooBig = new byte[ConfigurationArchive.MaximumBytes + 1];
        var exBig = Assert.Throws<ConfigurationArchiveException>(() => ConfigurationArchive.Decode(tooBig));
        Assert.Equal(ConfigurationArchiveErrorCode.FileTooLarge, exBig.Code);

        string badVer = """{"schemaVersion":99,"app":"SSH Mon","exportedAt":"2026-11-20T00:00:00Z","jumpChannels":[],"servers":[],"defaultPanelPreferences":{},"dockPreferences":{}}""";
        var exVer = Assert.Throws<ConfigurationArchiveException>(() => ConfigurationArchive.Decode(badVer));
        Assert.Equal(ConfigurationArchiveErrorCode.UnsupportedVersion, exVer.Code);

        var dangling = new ConfigurationArchive
        {
            JumpChannels = [],
            Servers =
            [
                new ServerDefinition
                {
                    Host = "10.0.0.5",
                    Username = "root",
                    UsesSshConfig = false,
                    JumpChannelId = Guid.NewGuid()
                }
            ]
        };
        var exDangling = Assert.Throws<ConfigurationArchiveException>(() => ConfigurationArchive.Decode(dangling.Encode()));
        Assert.Equal(ConfigurationArchiveErrorCode.InvalidEntry, exDangling.Code);
    }

    [Fact]
    public void WatchCatalogAndAppSettingsStoreRoundTrip()
    {
        var hostId = Guid.NewGuid();
        var now = DateTimeOffset.UtcNow;
        var catalog = new WatchCatalog
        {
            GeneratedAt = now,
            Hosts =
            [
                new HostSnapshot
                {
                    HostId = hostId,
                    Name = "prod\x07-01",
                    Status = SnapshotConnectionStatus.Connected,
                    SampledAt = now,
                    CpuPercent = 42.5,
                    MemoryPercent = 64.0,
                    CpuHistory = [new SnapshotPoint(now, 42.5)]
                }
            ]
        };

        byte[] wire = catalog.Encode();
        var decoded = WatchCatalog.Decode(wire);
        Assert.Single(decoded.Hosts);
        Assert.Equal("prod-01", decoded.Hosts[0].Name);
        Assert.Equal(42.5, decoded.Hosts[0].CpuPercent);

        string settingsPath = Path.Combine(_tempDir, "settings.json");
        var store = new AppSettingsStore(settingsPath);
        var widgetHostId = Guid.NewGuid();
        store.Save(new AppSettings
        {
            Servers = [new ServerDefinition { Name = "srv1", Host = "192.168.1.10", Username = "root", UsesSshConfig = false }],
            AlertRules = new AlertRulesConfig { ToastNotificationsEnabled = false },
            TerminalThemeId = "midnight",
            TerminalFontFamily = "Cascadia Code",
            TerminalFontSize = 14.5,
            CopyOnSelect = false,
            AntiIdleEnabled = false,
            WorkspaceWidth = 1440,
            WorkspaceHeight = 900,
            LeftSidebarWidth = 240,
            SftpPaneOpen = true,
            DetachedWidgetStates = new Dictionary<Guid, DetachedWidgetPlacement>
            {
                [widgetHostId] = new DetachedWidgetPlacement { Left = 120, Top = 80, IsMicroMode = true, Opacity = 0.9, Topmost = false }
            }
        });

        var loaded = store.Load();
        Assert.Single(loaded.Servers);
        Assert.Equal("srv1", loaded.Servers[0].Name);
        Assert.False(loaded.AlertRules.ToastNotificationsEnabled);
        Assert.Equal("midnight", loaded.TerminalThemeId);
        Assert.Equal("Cascadia Code", loaded.TerminalFontFamily);
        Assert.Equal(14.5, loaded.TerminalFontSize);
        Assert.False(loaded.CopyOnSelect);
        Assert.False(loaded.AntiIdleEnabled);
        Assert.Equal(1440, loaded.WorkspaceWidth);
        Assert.Equal(240, loaded.LeftSidebarWidth);
        Assert.True(loaded.SftpPaneOpen);
        Assert.True(loaded.DetachedWidgetStates.TryGetValue(widgetHostId, out var placement));
        Assert.True(placement!.IsMicroMode);
        Assert.Equal(120, placement.Left);
    }

    [Fact]
    public void AppSettingsStore_PreservesCorruptAndLockedFilesAndCreatesBackupInsteadOfWiping()
    {
        string corruptPath = Path.Combine(_tempDir, "corrupt-settings.json");
        const string corruptJson = "{ \"servers\": [ BROKEN JSON ";
        File.WriteAllText(corruptPath, corruptJson);

        var store = new AppSettingsStore(corruptPath);

        // Load degrades safely to default in-memory settings, sets LastLoadFailed, preserves original file, and backs up once
        var fallback = store.Load();
        Assert.Empty(fallback.Servers);
        Assert.True(store.LastLoadFailed);
        Assert.Equal(corruptJson, File.ReadAllText(corruptPath));
        string[] backups = Directory.GetFiles(_tempDir, "corrupt-settings.json.corrupt-*");
        Assert.Single(backups);
        Assert.Equal(corruptJson, File.ReadAllText(backups[0]));

        // Subsequent Save and Update MUST throw instead of silently wiping the user's file!
        Assert.Throws<IOException>(() => store.Save(new AppSettings()));
        Assert.Throws<InvalidDataException>(() => store.Update(s => s with { StripVisible = false }));
        Assert.Equal(corruptJson, File.ReadAllText(corruptPath));
        Assert.Single(Directory.GetFiles(_tempDir, "corrupt-settings.json.corrupt-*"));

        // Sanitize safely skips null HostPanelOverrides values
        var withNullOverride = new AppSettings
        {
            HostPanelOverrides = new Dictionary<Guid, PanelPreferences> { [Guid.NewGuid()] = null! }
        }.Sanitize();
        Assert.Empty(withNullOverride.HostPanelOverrides);
    }

    [Fact]
    public void ArchiveAndWatchCatalog_HandleAppleReferenceDateNullElementsAndExtremeTimestamps()
    {
        // Apple reference date 0 => 2001-01-01T00:00:00Z (Unix 978307200)
        const string appleDateJson = """
        {
          "schemaVersion": 1,
          "app": "SSH Mon",
          "exportedAt": 0,
          "jumpChannels": [],
          "servers": [],
          "defaultPanelPreferences": {},
          "dockPreferences": {}
        }
        """;
        var decoded = ConfigurationArchive.Decode(appleDateJson);
        Assert.Equal(new DateTimeOffset(2001, 1, 1, 0, 0, 0, TimeSpan.Zero), decoded.ExportedAt);

        // Null server entry in JSON array rejected cleanly without NullReferenceException
        const string nullElemJson = """
        {
          "schemaVersion": 1,
          "app": "SSH Mon",
          "exportedAt": "2026-11-20T00:00:00Z",
          "jumpChannels": [],
          "servers": [null],
          "defaultPanelPreferences": {},
          "dockPreferences": {}
        }
        """;
        var ex = Assert.Throws<ConfigurationArchiveException>(() => ConfigurationArchive.Decode(nullElemJson));
        Assert.Equal(ConfigurationArchiveErrorCode.InvalidFormat, ex.Code);

        // WatchCatalog clamps extreme finite double timestamps instead of throwing ArgumentOutOfRangeException
        string extremeCatalogJson = $$"""
        {
          "schemaVersion": 1,
          "generatedAt": 1e30,
          "hosts": [
            {
              "schemaVersion": 1,
              "hostID": "{{Guid.NewGuid()}}",
              "name": "node-a",
              "status": "connected",
              "sampledAt": -1e30,
              "cpuHistory": [null]
            }
          ]
        }
        """;
        var catalog = WatchCatalog.Decode(System.Text.Encoding.UTF8.GetBytes(extremeCatalogJson));
        Assert.Single(catalog.Hosts);
        Assert.Empty(catalog.Hosts[0].CpuHistory);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }
}
