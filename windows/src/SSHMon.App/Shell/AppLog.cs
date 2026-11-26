using System;
using System.IO;
using System.Text;

namespace SSHMon.App.Shell;

/// <summary>Minimal always-on startup/crash log (%LOCALAPPDATA%\SSHMon\logs\app.log).</summary>
public static class AppLog
{
    private static readonly object Gate = new();
    private static readonly UTF8Encoding Utf8NoBom = new(encoderShouldEmitUTF8Identifier: false);
    private static bool _dirEnsured;

    public static string LogPath { get; } = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SSHMon", "logs", "app.log");

    public static void Info(string message) => Write("INFO", message);

    public static void Error(string message, Exception? ex = null) =>
        Write("ERROR", ex == null ? message : $"{message}\n{ex}");

    private static void Write(string level, string message)
    {
        try
        {
            string line = $"{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss.fff zzz} [T{Environment.CurrentManagedThreadId}] [{level}] {message}{Environment.NewLine}";
            byte[] bytes = Utf8NoBom.GetBytes(line);

            lock (Gate)
            {
                EnsureDirectory();
                RotateIfNeeded();
                AppendShared(bytes);
            }
        }
        catch { /* logging must never crash the app */ }
    }

    private static void EnsureDirectory()
    {
        if (_dirEnsured) return;
        string? dir = Path.GetDirectoryName(LogPath);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }
        _dirEnsured = true;
    }

    private static void RotateIfNeeded()
    {
        try
        {
            var info = new FileInfo(LogPath);
            if (info.Exists && info.Length > 1_000_000)
            {
                File.Move(LogPath, LogPath + ".old", overwrite: true);
            }
        }
        catch
        {
            // Another concurrent instance may hold the file open during rotation; keep appending.
        }
    }

    private static void AppendShared(byte[] bytes)
    {
        try
        {
            using var fs = new FileStream(LogPath, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
            fs.Write(bytes, 0, bytes.Length);
        }
        catch (DirectoryNotFoundException)
        {
            _dirEnsured = false;
            EnsureDirectory();
            using var fs = new FileStream(LogPath, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
            fs.Write(bytes, 0, bytes.Length);
        }
    }
}
