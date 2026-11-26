using System.Text;
using System.Text.Json;

namespace SSHMon.Core.Collectors;

public enum Sm2FrameErrorKind
{
    OversizedFrame,
    InvalidFrame,
    IncompleteFrame
}

public sealed class Sm2FrameException : Exception
{
    public Sm2FrameErrorKind Kind { get; }

    public Sm2FrameException(Sm2FrameErrorKind kind, string message, Exception? inner = null)
        : base(message, inner)
    {
        Kind = kind;
    }
}

/// <summary>
/// Incremental bounded decoder for <c>SM2\t{json}\n</c> frames.
/// Single frame cap: 2 MiB. Filters up to 8 KiB of leading shell/MOTD preamble noise.
/// 100% parity with macOS <c>LinuxFrameDecoder</c>.
/// </summary>
public sealed class Sm2FrameDecoder
{
    public const int MaximumFrameBytes = 2 * 1024 * 1024;
    public const int MaximumIgnoredPreambleBytes = 8_192;

    private static readonly byte[] Sm2Prefix = "SM2\t"u8.ToArray();
    private static readonly HashSet<string> ValidKinds = new(StringComparer.Ordinal)
    {
        "basic", "temperatures", "volumes", "processes", "containers"
    };

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = false
    };

    private static readonly UTF8Encoding ReplacementUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: false);

    private readonly MemoryStream _buffer = new();
    private int _ignoredPreamble;

    public IReadOnlyList<RawMetricsFrame> Append(ReadOnlySpan<byte> data)
    {
        var frames = new List<RawMetricsFrame>();
        int cursor = 0;

        while (cursor < data.Length)
        {
            int relNewline = data[cursor..].IndexOf((byte)'\n');
            if (relNewline >= 0)
            {
                if (_buffer.Length + relNewline > MaximumFrameBytes)
                {
                    throw new Sm2FrameException(Sm2FrameErrorKind.OversizedFrame, "SM2 采集帧超过 2 MiB 上限。");
                }

                if (relNewline > 0)
                {
                    _buffer.Write(data.Slice(cursor, relNewline));
                }

                cursor += relNewline + 1;

                ReadOnlySpan<byte> line = GetBufferedSpan();
                bool shouldTrimCapacity = _buffer.Length > 262_144;

                try
                {
                    if (!StartsWithPrefix(line))
                    {
                        _ignoredPreamble += line.Length + 1;
                        if (_ignoredPreamble > MaximumIgnoredPreambleBytes)
                        {
                            throw new Sm2FrameException(Sm2FrameErrorKind.InvalidFrame, "前置非 SM2 输出超过 8 KiB 限制。");
                        }

                        continue;
                    }

                    ReadOnlySpan<byte> payload = line[Sm2Prefix.Length..];
                    RawMetricsFrame frame = DecodePayload(payload);

                    if (!double.IsFinite(frame.Uptime)
                        || frame.Uptime < 0
                        || frame.Sequence < 0
                        || string.IsNullOrEmpty(frame.BootId)
                        || Encoding.UTF8.GetByteCount(frame.BootId) > 128
                        || !ValidKinds.Contains(frame.Kind))
                    {
                        throw new Sm2FrameException(Sm2FrameErrorKind.InvalidFrame, "SM2 帧元数据校验失败。");
                    }

                    frames.Add(frame);
                }
                finally
                {
                    _buffer.SetLength(0);
                    if (shouldTrimCapacity)
                    {
                        _buffer.Capacity = 0;
                    }
                }
            }
            else
            {
                int remaining = data.Length - cursor;
                if (_buffer.Length + remaining > MaximumFrameBytes)
                {
                    throw new Sm2FrameException(Sm2FrameErrorKind.OversizedFrame, "SM2 采集帧超过 2 MiB 上限。");
                }

                _buffer.Write(data[cursor..]);
                break;
            }
        }

        return frames;
    }

    public IReadOnlyList<RawMetricsFrame> Append(byte[] data, int offset, int count) =>
        Append(data.AsSpan(offset, count));

    public IReadOnlyList<RawMetricsFrame> Append(string utf8Text) =>
        Append(Encoding.UTF8.GetBytes(utf8Text));

    public void Finish()
    {
        if (_buffer.Length > 0)
        {
            throw new Sm2FrameException(Sm2FrameErrorKind.IncompleteFrame, "流结束时存在未完整的 SM2 采集帧。");
        }
    }

    private ReadOnlySpan<byte> GetBufferedSpan()
    {
        if (_buffer.TryGetBuffer(out var segment))
        {
            return segment.AsSpan(0, (int)_buffer.Length);
        }

        return _buffer.ToArray();
    }

    private static bool StartsWithPrefix(ReadOnlySpan<byte> line) =>
        line.Length >= Sm2Prefix.Length && line[..Sm2Prefix.Length].SequenceEqual(Sm2Prefix);

    private static RawMetricsFrame DecodePayload(ReadOnlySpan<byte> payload)
    {
        try
        {
            var direct = JsonSerializer.Deserialize<RawMetricsFrame>(payload, JsonOptions);
            if (direct is not null)
            {
                return direct;
            }
        }
        catch (JsonException)
        {
            // Fall through to UTF-8 repair path for malformed non-UTF8 Linux process/mount names
        }

        try
        {
            string repaired = ReplacementUtf8.GetString(payload);
            var fallback = JsonSerializer.Deserialize<RawMetricsFrame>(repaired, JsonOptions);
            if (fallback is not null)
            {
                return fallback;
            }
        }
        catch (Exception ex)
        {
            throw new Sm2FrameException(Sm2FrameErrorKind.InvalidFrame, "无法解析 SM2 JSON 帧。", ex);
        }

        throw new Sm2FrameException(Sm2FrameErrorKind.InvalidFrame, "SM2 JSON 帧为空。");
    }
}
