using SSHMon.Terminal.Engine;
using SSHMon.Terminal.State;
using Xunit;

namespace SSHMon.Tests.Terminal;

public sealed class TerminalActivityStateMachineTests
{
    [Fact]
    public void AiCliBusyAndIdleOscTitle_SetsBackgroundUnreadCompletionAndExpiresBusyLease()
    {
        var now = new DateTimeOffset(2026, 11, 25, 12, 0, 0, TimeSpan.Zero);
        var sm = new TerminalActivityStateMachine(() => now);

        sm.SetStatus(TerminalSessionStatus.Connected);
        sm.SetPresented(false); // Background tab

        // Claude Code emits busy spinner title
        sm.HandleOscTitle(0, "⠋ Refactoring WPF Terminal");
        Assert.Equal(ForegroundContextMode.InteractiveCli, sm.ForegroundMode);
        Assert.Equal(OscTitleActivityHint.Busy, sm.OscTitleHint);
        Assert.Equal(TerminalTabActivityState.RunningCommand, sm.ActivityState);
        Assert.Equal("Refactoring WPF Terminal", sm.ActiveCommand);
        Assert.False(sm.HasCompletedUnreadTask);

        // Claude Code finishes and emits idle glyph `✳`
        now += TimeSpan.FromSeconds(1);
        sm.HandleOscTitle(0, "✳ Refactoring WPF Terminal");
        Assert.Equal(OscTitleActivityHint.Idle, sm.OscTitleHint);
        Assert.Equal(TerminalTabActivityState.InteractiveIdle, sm.ActivityState);
        Assert.True(sm.HasCompletedUnreadTask); // Green checkmark for background completion!

        // Switching to the tab clears unread completion
        sm.SetPresented(true);
        Assert.False(sm.HasCompletedUnreadTask);

        // Verify 2.2s busy lease expires automatically if no idle title arrives
        sm.HandleOscTitle(0, "⠙ Running tests");
        Assert.Equal(TerminalTabActivityState.RunningCommand, sm.ActivityState);
        now += TimeSpan.FromMilliseconds(2300);
        sm.CheckTimers();
        Assert.Equal(OscTitleActivityHint.None, sm.OscTitleHint);
        Assert.Equal(TerminalTabActivityState.InteractiveIdle, sm.ActivityState);
    }

    [Fact]
    public void Osc9Progress_SetsBusyAndAutoClearsAfter15SecondWatchdog()
    {
        var now = new DateTimeOffset(2026, 11, 25, 12, 0, 0, TimeSpan.Zero);
        var sm = new TerminalActivityStateMachine(() => now);
        sm.SetStatus(TerminalSessionStatus.Connected);

        sm.HandleOsc9Progress(new TerminalProgressReport(ProgressReportState.Set, 40));
        Assert.True(sm.OscProgressBusy);
        Assert.Equal(TerminalTabActivityState.RunningCommand, sm.ActivityState);

        // Still busy at 14s
        now += TimeSpan.FromSeconds(14);
        sm.CheckTimers();
        Assert.True(sm.OscProgressBusy);

        // Watchdog triggers at 15s to prevent stuck spinner
        now += TimeSpan.FromSeconds(2);
        sm.CheckTimers();
        Assert.False(sm.OscProgressBusy);
        Assert.Equal(TerminalTabActivityState.IdlePrompt, sm.ActivityState);
    }

    [Fact]
    public void Osc133AndDec2026AndAlternateScreen_TransitionStatesAccurately()
    {
        var now = new DateTimeOffset(2026, 11, 25, 12, 0, 0, TimeSpan.Zero);
        var sm = new TerminalActivityStateMachine(() => now);
        sm.SetStatus(TerminalSessionStatus.Connected);

        // OSC 133;C starts batch command
        sm.HandleOsc133("C");
        Assert.Equal(ForegroundContextMode.BatchCommand, sm.ForegroundMode);
        Assert.Equal(TerminalTabActivityState.RunningCommand, sm.ActivityState);

        // DEC 2026 promotes to InteractiveCli
        sm.HandleSynchronizedOutputChanged(true);
        Assert.Equal(ForegroundContextMode.InteractiveCli, sm.ForegroundMode);

        // Enter Alternate Screen -> InteractiveTui
        sm.HandleAlternateScreenChanged(true);
        Assert.Equal(TerminalTabActivityState.InteractiveTui, sm.ActivityState);

        // Exit Alternate Screen -> ShellPrompt
        sm.HandleAlternateScreenChanged(false);
        Assert.Equal(TerminalTabActivityState.IdlePrompt, sm.ActivityState);

        // OSC 133;D resets back to IdlePrompt
        sm.HandleOsc133("C");
        sm.HandleOsc133("D;0");
        Assert.Equal(TerminalTabActivityState.IdlePrompt, sm.ActivityState);
    }

    [Theory]
    [InlineData("Enter password for root:")]
    [InlineData("export API_KEY=12345")]
    [InlineData("sk-proj-secretkeyvalue")]
    [InlineData("Bearer token=abc")]
    [InlineData("client_secret=xyz")]
    [InlineData("OTP code: 482910")]
    [InlineData("请输入密码: 123456")]
    [InlineData("验证码: 998877")]
    public void SensitiveWordBlocker_PreventsLeakingSecretsIntoActiveCommand(string sensitiveInput)
    {
        Assert.True(TerminalTitleResolver.ContainsSensitiveContent(sensitiveInput));

        var sm = new TerminalActivityStateMachine();
        sm.SetStatus(TerminalSessionStatus.Connected);

        // Neither OSC titles nor submitted command rows may leak sensitive strings into ActiveCommand
        sm.HandleOscTitle(0, sensitiveInput);
        Assert.Equal(string.Empty, sm.ActiveCommand);

        sm.HandleCommandSubmitted($"$ {sensitiveInput}");
        Assert.Equal(string.Empty, sm.ActiveCommand);

        var (topic, _) = TerminalTitleResolver.ExtractInteractiveCliPromptTopic($"❯ {sensitiveInput}");
        Assert.Null(topic);
    }

    [Fact]
    public void BellInBackground_MarksUnreadOutputAndFlashesBell()
    {
        var now = new DateTimeOffset(2026, 11, 25, 12, 0, 0, TimeSpan.Zero);
        var sm = new TerminalActivityStateMachine(() => now);
        sm.SetStatus(TerminalSessionStatus.Connected);
        sm.SetPresented(false);

        bool bellEventFired = false;
        sm.BellTriggered += (_, _) => bellEventFired = true;

        sm.HandleBell();
        Assert.True(bellEventFired);
        Assert.True(sm.BellActive);
        Assert.True(sm.HasUnreadOutput);

        now += TimeSpan.FromMilliseconds(300);
        sm.CheckTimers();
        Assert.False(sm.BellActive);
    }

    [Fact]
    public void RuntimeVersionNoise_AndAiTitleClassifiers_MatchMacOSBehavior()
    {
        Assert.True(TerminalTitleResolver.IsRuntimeOrVersionNoise("2.1.76"));
        Assert.True(TerminalTitleResolver.IsRuntimeOrVersionNoise("node"));
        Assert.True(TerminalTitleResolver.IsRuntimeOrVersionNoise("zsh (sshmon)"));
        Assert.False(TerminalTitleResolver.IsRuntimeOrVersionNoise("Fix WebSocket reconnect"));

        Assert.Equal(OscTitleActivityHint.Idle, TerminalTitleResolver.ClassifyAiOscTitle("✳ Ready"));
        Assert.Equal(OscTitleActivityHint.Idle, TerminalTitleResolver.ClassifyAiOscTitle("◇ Gemini - Ready"));
        Assert.Equal(OscTitleActivityHint.Idle, TerminalTitleResolver.ClassifyAiOscTitle("✋ Action Required"));
        Assert.Equal(OscTitleActivityHint.Busy, TerminalTitleResolver.ClassifyAiOscTitle("⠹ Working..."));
        Assert.Equal("Implement Mesh PTY", TerminalTitleResolver.StripLeadingCliSpinnerPrefix("OC | Implement Mesh PTY"));

        // Truncate must never split UTF-16 surrogate pairs
        string emoji = "abc🚀def"; // '🚀' occupies indices 3 and 4
        Assert.Equal("abc", TerminalTitleResolver.Truncate(emoji, 4));
        Assert.Equal("abc🚀", TerminalTitleResolver.Truncate(emoji, 5));
    }
}
