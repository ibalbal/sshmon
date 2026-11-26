using System.Threading.Channels;
using Microsoft.Data.Sqlite;
using SSHMon.Core.Models;

namespace SSHMon.Core.Persistence;

public enum HistoryResolution
{
    Raw,
    Minute,
    Automatic
}

public sealed record HistoryRetention(
    double RawIntervalSeconds = 24 * 3_600,
    double SummaryIntervalSeconds = 7 * 24 * 3_600,
    int MaximumRawRowsPerHost = 100_000,
    int MaximumSummaryRowsPerHost = 20_000)
{
    public static HistoryRetention Default { get; } = new();

    public bool IsValid =>
        double.IsFinite(RawIntervalSeconds)
        && RawIntervalSeconds > 0
        && double.IsFinite(SummaryIntervalSeconds)
        && SummaryIntervalSeconds >= RawIntervalSeconds
        && MaximumRawRowsPerHost is >= 1 and <= 1_000_000
        && MaximumSummaryRowsPerHost is >= 1 and <= 1_000_000;
}

public enum HistoryStoreErrorCode
{
    Closed,
    InvalidSample,
    InvalidQuery,
    InvalidRetention,
    Database
}

public sealed class HistoryStoreException : Exception
{
    public HistoryStoreErrorCode Code { get; }

    public HistoryStoreException(HistoryStoreErrorCode code, string message, Exception? inner = null)
        : base(message, inner)
    {
        Code = code;
    }
}

/// <summary>
/// SQLite WAL history persistence engine with 24h raw second-level (<c>samples</c>) and
/// 7d minute-aggregated (<c>minutes</c>) tables, a bounded non-blocking write mailbox,
/// automatic rolling retention cleanup, and session/source-isolated gap-preserving queries.
/// 100% parity with macOS <c>HistoryStore.swift</c>.
/// </summary>
public sealed class HistoryStore : IAsyncDisposable, IDisposable
{
    private static readonly string[] MetricColumns =
        ["cpu", "memory", "receive", "send", "read", "write", "temperature", "volume"];

    private static readonly string InsertSampleSql =
        "INSERT OR IGNORE INTO samples VALUES (" + string.Join(",", Enumerable.Repeat("$p", 13).Select((p, i) => $"{p}{i}")) + ")";

    private static readonly string UpsertMinuteSql = BuildUpsertMinuteSql();

    private readonly string _databasePath;
    private readonly HistoryRetention _retention;
    private readonly SemaphoreSlim _dbLock = new(1, 1);
    private readonly SemaphoreSlim _drainLock = new(1, 1);
    private readonly Channel<BasicHistorySample> _writeMailbox;
    private readonly CancellationTokenSource _mailboxCts = new();
    private readonly Task _mailboxConsumerTask;

    private SqliteConnection? _connection;
    private DateTimeOffset? _lastCleanup;
    private int _insertsSinceCleanup;
    private int _acceptingWrites = 1;
    private int _closed;

    public string DatabasePath => _databasePath;

    public static string DefaultDatabasePath => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
        "SSHMon",
        "history.sqlite");

    public HistoryStore(string? databasePath = null, HistoryRetention? retention = null, int mailboxCapacity = 4_096)
    {
        _retention = retention ?? HistoryRetention.Default;
        if (!_retention.IsValid)
        {
            throw new HistoryStoreException(HistoryStoreErrorCode.InvalidRetention, "历史保留设置无效。");
        }

        _databasePath = databasePath ?? DefaultDatabasePath;
        string? dir = Path.GetDirectoryName(_databasePath);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }

        var csb = new SqliteConnectionStringBuilder
        {
            DataSource = _databasePath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Private,
            Pooling = false
        };

        var conn = new SqliteConnection(csb.ToString());
        try
        {
            conn.Open();
            InitializeSchema(conn);
            _connection = conn;
        }
        catch (HistoryStoreException)
        {
            conn.Dispose();
            throw;
        }
        catch (Exception ex)
        {
            conn.Dispose();
            throw new HistoryStoreException(HistoryStoreErrorCode.Database, $"无法初始化历史数据库：{ex.Message}", ex);
        }

        _writeMailbox = Channel.CreateBounded<BasicHistorySample>(new BoundedChannelOptions(Math.Max(64, mailboxCapacity))
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = false,
            SingleWriter = false
        });
        _mailboxConsumerTask = Task.Run(ConsumeMailboxAsync);
    }

    private static string BuildUpsertMinuteSql()
    {
        var metricCols = MetricColumns.SelectMany(c => new[] { $"{c}_sum", $"{c}_count" }).ToArray();
        string updates = string.Join(",", metricCols.Select(c => $"{c}={c}+excluded.{c}"));
        string placeholders = string.Join(",", Enumerable.Range(0, 21).Select(i => $"$p{i}"));
        return "INSERT INTO minutes (host,bucket,session,network_source,disk_source,"
            + string.Join(",", metricCols)
            + ") VALUES (" + placeholders + ") ON CONFLICT(host,bucket,session,network_source,disk_source) DO UPDATE SET "
            + updates;
    }

    private static void InitializeSchema(SqliteConnection conn)
    {
        using (var busyCmd = conn.CreateCommand())
        {
            busyCmd.CommandText = "PRAGMA busy_timeout=250;";
            busyCmd.ExecuteNonQuery();
        }

        using (var verCmd = conn.CreateCommand())
        {
            verCmd.CommandText = "PRAGMA user_version;";
            long version = Convert.ToInt64(verCmd.ExecuteScalar());
            if (version is < 0 or > 1)
            {
                throw new HistoryStoreException(HistoryStoreErrorCode.Database, $"不兼容的历史数据库架构版本（v{version}）。");
            }
        }

        string rawMetrics = string.Join(",", MetricColumns.Select(c => $"{c} REAL"));
        string summaryMetrics = string.Join(",", MetricColumns.SelectMany(c => new[]
        {
            $"{c}_sum REAL NOT NULL DEFAULT 0",
            $"{c}_count INTEGER NOT NULL DEFAULT 0"
        }));

        using var schemaCmd = conn.CreateCommand();
        schemaCmd.CommandText = $"""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            PRAGMA busy_timeout=250;
            PRAGMA wal_autocheckpoint=256;
            PRAGMA max_page_count=65536;
            CREATE TABLE IF NOT EXISTS samples (
              host TEXT NOT NULL, ts REAL NOT NULL, session TEXT NOT NULL, network_source TEXT NOT NULL,
              disk_source TEXT NOT NULL, {rawMetrics}, PRIMARY KEY(host,ts));
            CREATE TABLE IF NOT EXISTS minutes (
              host TEXT NOT NULL, bucket REAL NOT NULL, session TEXT NOT NULL, network_source TEXT NOT NULL,
              disk_source TEXT NOT NULL, {summaryMetrics},
              PRIMARY KEY(host,bucket,session,network_source,disk_source));
            CREATE INDEX IF NOT EXISTS samples_time ON samples(ts);
            CREATE INDEX IF NOT EXISTS minutes_time ON minutes(bucket);
            PRAGMA user_version=1;
            """;
        schemaCmd.ExecuteNonQuery();
    }

    /// <summary>
    /// Non-blocking enqueue onto the bounded write mailbox so slow disk I/O can never stall 1Hz metric streaming.
    /// </summary>
    public bool EnqueueSample(BasicHistorySample sample)
    {
        if (Volatile.Read(ref _acceptingWrites) == 0 || Volatile.Read(ref _closed) != 0 || !sample.IsValid)
        {
            return false;
        }

        return _writeMailbox.Writer.TryWrite(sample);
    }

    public async Task FlushMailboxAsync(CancellationToken cancellationToken = default)
    {
        await _drainLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var batch = new List<BasicHistorySample>();
            while (_writeMailbox.Reader.TryRead(out var item))
            {
                batch.Add(item);
                if (batch.Count >= 512)
                {
                    await AppendCoreAsync(batch, DateTimeOffset.UtcNow, skipFutureSkewedSamples: true, cancellationToken).ConfigureAwait(false);
                    batch.Clear();
                }
            }

            if (batch.Count > 0)
            {
                await AppendCoreAsync(batch, DateTimeOffset.UtcNow, skipFutureSkewedSamples: true, cancellationToken).ConfigureAwait(false);
            }
        }
        finally
        {
            try { _drainLock.Release(); } catch (ObjectDisposedException) { }
        }
    }

    private async Task ConsumeMailboxAsync()
    {
        var batch = new List<BasicHistorySample>(64);
        CancellationToken token = _mailboxCts.Token;
        try
        {
            while (await _writeMailbox.Reader.WaitToReadAsync(token).ConfigureAwait(false))
            {
                await _drainLock.WaitAsync(token).ConfigureAwait(false);
                try
                {
                    batch.Clear();
                    while (batch.Count < 256 && _writeMailbox.Reader.TryRead(out var sample))
                    {
                        batch.Add(sample);
                    }

                    if (batch.Count > 0)
                    {
                        try
                        {
                            await AppendCoreAsync(batch, DateTimeOffset.UtcNow, skipFutureSkewedSamples: true, token).ConfigureAwait(false);
                        }
                        catch
                        {
                            // Never crash background writer on transient disk contention
                        }
                    }
                }
                finally
                {
                    try { _drainLock.Release(); } catch (ObjectDisposedException) { }
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (ObjectDisposedException)
        {
        }
    }

    public Task AppendAsync(BasicHistorySample sample, DateTimeOffset? now = null, CancellationToken cancellationToken = default) =>
        AppendAsync([sample], now, cancellationToken);

    public Task AppendAsync(
        IReadOnlyList<BasicHistorySample> samples,
        DateTimeOffset? now = null,
        CancellationToken cancellationToken = default) =>
        AppendCoreAsync(samples, now ?? DateTimeOffset.UtcNow, skipFutureSkewedSamples: false, cancellationToken);

    private async Task AppendCoreAsync(
        IReadOnlyList<BasicHistorySample> samples,
        DateTimeOffset currentTime,
        bool skipFutureSkewedSamples,
        CancellationToken cancellationToken)
    {
        if (samples.Count > 4_096 || samples.Any(s => !s.IsValid))
        {
            throw new HistoryStoreException(HistoryStoreErrorCode.InvalidSample, "历史样本包含无效时间或数值。");
        }

        if (samples.Count == 0)
        {
            return;
        }

        await Task.Run(async () =>
        {
            await _dbLock.WaitAsync(cancellationToken).ConfigureAwait(false);
            try
            {
                var conn = RequireConnectionLocked();
                try
                {
                    ExecuteBatchInsertLocked(conn, samples, currentTime, skipFutureSkewedSamples);
                }
                catch (SqliteException ex) when (ex.SqliteErrorCode == 13) // SQLITE_FULL
                {
                    EmergencyReclaimSpaceLocked(conn, currentTime);
                    ExecuteBatchInsertLocked(conn, samples, currentTime, skipFutureSkewedSamples);
                }

                if (_insertsSinceCleanup >= 128
                    || !_lastCleanup.HasValue
                    || (currentTime - _lastCleanup.Value).TotalSeconds >= 60
                    || currentTime < _lastCleanup.Value)
                {
                    CleanupLocked(conn, currentTime);
                }
            }
            finally
            {
                _dbLock.Release();
            }
        }, cancellationToken).ConfigureAwait(false);
    }

    private void ExecuteBatchInsertLocked(
        SqliteConnection conn,
        IReadOnlyList<BasicHistorySample> samples,
        DateTimeOffset currentTime,
        bool skipFutureSkewedSamples)
    {
        double nowUnix = ToUnixSeconds(currentTime);
        using var tx = conn.BeginTransaction();
        try
        {
            using var rawCmd = conn.CreateCommand();
            rawCmd.Transaction = tx;
            rawCmd.CommandText = InsertSampleSql;
            var rawParams = new SqliteParameter[13];
            for (int i = 0; i < 13; i++)
            {
                rawParams[i] = rawCmd.CreateParameter();
                rawParams[i].ParameterName = $"$p{i}";
                rawCmd.Parameters.Add(rawParams[i]);
            }

            rawCmd.Prepare();

            using var minCmd = conn.CreateCommand();
            minCmd.Transaction = tx;
            minCmd.CommandText = UpsertMinuteSql;
            var minParams = new SqliteParameter[21];
            for (int i = 0; i < 21; i++)
            {
                minParams[i] = minCmd.CreateParameter();
                minParams[i].ParameterName = $"$p{i}";
                minCmd.Parameters.Add(minParams[i]);
            }

            minCmd.Prepare();

            foreach (var sample in samples)
            {
                double stamp = ToUnixSeconds(sample.SampledAt);
                if (stamp > nowUnix + 5)
                {
                    if (skipFutureSkewedSamples)
                    {
                        continue;
                    }

                    throw new HistoryStoreException(HistoryStoreErrorCode.InvalidSample, "历史样本时间戳超前超过 5 秒。");
                }

                // No backfill beyond raw deduplication window
                if (stamp < nowUnix - _retention.RawIntervalSeconds)
                {
                    continue;
                }

                string hostStr = sample.HostId.ToString("D").ToUpperInvariant();
                string sessionStr = sample.SessionId?.ToString("D").ToUpperInvariant() ?? string.Empty;
                string netStr = sample.NetworkSourceId ?? string.Empty;
                string diskStr = sample.DiskSourceId ?? string.Empty;

                rawParams[0].Value = hostStr;
                rawParams[1].Value = stamp;
                rawParams[2].Value = sessionStr;
                rawParams[3].Value = netStr;
                rawParams[4].Value = diskStr;
                rawParams[5].Value = ToDbValue(sample.CpuPercent);
                rawParams[6].Value = ToDbValue(sample.MemoryPercent);
                rawParams[7].Value = ToDbValue(sample.ReceiveBytesPerSecond);
                rawParams[8].Value = ToDbValue(sample.SendBytesPerSecond);
                rawParams[9].Value = ToDbValue(sample.ReadBytesPerSecond);
                rawParams[10].Value = ToDbValue(sample.WriteBytesPerSecond);
                rawParams[11].Value = ToDbValue(sample.TemperatureCelsius);
                rawParams[12].Value = ToDbValue(sample.VolumePercent);

                int changed = rawCmd.ExecuteNonQuery();
                if (changed == 0)
                {
                    continue;
                }

                double bucket = Math.Floor(stamp / 60.0) * 60.0;
                minParams[0].Value = hostStr;
                minParams[1].Value = bucket;
                minParams[2].Value = sessionStr;
                minParams[3].Value = netStr;
                minParams[4].Value = diskStr;
                BindMinuteMetric(minParams, 5, sample.CpuPercent);
                BindMinuteMetric(minParams, 7, sample.MemoryPercent);
                BindMinuteMetric(minParams, 9, sample.ReceiveBytesPerSecond);
                BindMinuteMetric(minParams, 11, sample.SendBytesPerSecond);
                BindMinuteMetric(minParams, 13, sample.ReadBytesPerSecond);
                BindMinuteMetric(minParams, 15, sample.WriteBytesPerSecond);
                BindMinuteMetric(minParams, 17, sample.TemperatureCelsius);
                BindMinuteMetric(minParams, 19, sample.VolumePercent);

                minCmd.ExecuteNonQuery();
                _insertsSinceCleanup++;
            }

            tx.Commit();
        }
        catch
        {
            try { tx.Rollback(); } catch { }
            throw;
        }
    }

    private static object ToDbValue(double? value) => value.HasValue ? value.Value : DBNull.Value;

    private static void BindMinuteMetric(SqliteParameter[] minParams, int sumIndex, double? value)
    {
        minParams[sumIndex].Value = value ?? 0.0;
        minParams[sumIndex + 1].Value = value.HasValue ? 1 : 0;
    }

    private void EmergencyReclaimSpaceLocked(SqliteConnection conn, DateTimeOffset now)
    {
        try
        {
            CleanupLocked(conn, now);
        }
        catch
        {
        }

        try
        {
            using var tx = conn.BeginTransaction();
            using (var cmd = conn.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = """
                    DELETE FROM samples WHERE rowid IN (SELECT rowid FROM samples ORDER BY ts ASC LIMIT (SELECT MAX(1, COUNT(*) / 2) FROM samples));
                    DELETE FROM minutes WHERE rowid IN (SELECT rowid FROM minutes ORDER BY bucket ASC LIMIT (SELECT MAX(1, COUNT(*) / 2) FROM minutes));
                    """;
                cmd.ExecuteNonQuery();
            }

            tx.Commit();
        }
        catch
        {
        }

        try
        {
            using var walCmd = conn.CreateCommand();
            walCmd.CommandText = "PRAGMA wal_checkpoint(TRUNCATE);";
            walCmd.ExecuteNonQuery();
        }
        catch
        {
        }
    }

    public Task<IReadOnlyList<BasicHistorySample>> QueryAsync(
        Guid hostId,
        DateTimeOffset since,
        DateTimeOffset? until = null,
        HistoryResolution resolution = HistoryResolution.Automatic,
        int limit = 20_000,
        CancellationToken cancellationToken = default)
    {
        DateTimeOffset end = until ?? DateTimeOffset.UtcNow;
        if (since > end || limit is < 1 or > 100_000)
        {
            throw new HistoryStoreException(HistoryStoreErrorCode.InvalidQuery, "历史查询范围无效。");
        }

        bool useMinutes = resolution == HistoryResolution.Minute
            || (resolution == HistoryResolution.Automatic && (end - since).TotalSeconds > 3_600);

        string timeCol = useMinutes ? "bucket" : "ts";
        string table = useMinutes ? "minutes" : "samples";
        string metricSelect = useMinutes
            ? string.Join(",", MetricColumns.Select(c => $"CASE WHEN {c}_count>0 THEN {c}_sum/{c}_count ELSE NULL END"))
            : string.Join(",", MetricColumns);

        string sql = $"SELECT {timeCol},session,network_source,disk_source,{metricSelect} FROM {table} " +
                     $"WHERE host=$host AND {timeCol}>=$since AND {timeCol}<=$until ORDER BY {timeCol} DESC, rowid DESC LIMIT $limit";

        return Task.Run<IReadOnlyList<BasicHistorySample>>(async () =>
        {
            await _dbLock.WaitAsync(cancellationToken).ConfigureAwait(false);
            try
            {
                var conn = RequireConnectionLocked();
                using var cmd = conn.CreateCommand();
                cmd.CommandText = sql;
                cmd.Parameters.AddWithValue("$host", hostId.ToString("D").ToUpperInvariant());
                cmd.Parameters.AddWithValue("$since", ToUnixSeconds(since));
                cmd.Parameters.AddWithValue("$until", ToUnixSeconds(end));
                cmd.Parameters.AddWithValue("$limit", limit);

                var result = new List<BasicHistorySample>();
                using var reader = cmd.ExecuteReader();
                while (reader.Read())
                {
                    double ts = reader.GetDouble(0);
                    string sessionText = reader.GetString(1);
                    string networkText = reader.GetString(2);
                    string diskText = reader.GetString(3);

                    Guid? sessionId = Guid.TryParse(sessionText, out var parsedSid) ? parsedSid : null;
                    result.Add(new BasicHistorySample(
                        hostId: hostId,
                        sampledAt: FromUnixSeconds(ts),
                        sessionId: sessionId,
                        cpuPercent: ReadNullableDouble(reader, 4),
                        memoryPercent: ReadNullableDouble(reader, 5),
                        networkSourceId: string.IsNullOrEmpty(networkText) ? null : networkText,
                        receiveBytesPerSecond: ReadNullableDouble(reader, 6),
                        sendBytesPerSecond: ReadNullableDouble(reader, 7),
                        diskSourceId: string.IsNullOrEmpty(diskText) ? null : diskText,
                        readBytesPerSecond: ReadNullableDouble(reader, 8),
                        writeBytesPerSecond: ReadNullableDouble(reader, 9),
                        temperatureCelsius: ReadNullableDouble(reader, 10),
                        volumePercent: ReadNullableDouble(reader, 11)));
                }

                result.Reverse();
                return result;
            }
            finally
            {
                _dbLock.Release();
            }
        }, cancellationToken);
    }

    public Task CleanupAsync(DateTimeOffset? now = null, CancellationToken cancellationToken = default)
    {
        DateTimeOffset currentTime = now ?? DateTimeOffset.UtcNow;
        return Task.Run(async () =>
        {
            await _dbLock.WaitAsync(cancellationToken).ConfigureAwait(false);
            try
            {
                var conn = RequireConnectionLocked();
                CleanupLocked(conn, currentTime);
            }
            finally
            {
                _dbLock.Release();
            }
        }, cancellationToken);
    }

    private void CleanupLocked(SqliteConnection conn, DateTimeOffset now)
    {
        double nowUnix = ToUnixSeconds(now);
        var specs = new (string Table, string Column, double Cutoff, int Cap)[]
        {
            ("samples", "ts", nowUnix - _retention.RawIntervalSeconds, _retention.MaximumRawRowsPerHost),
            ("minutes", "bucket", nowUnix - _retention.SummaryIntervalSeconds, _retention.MaximumSummaryRowsPerHost)
        };

        using var tx = conn.BeginTransaction();
        try
        {
            foreach (var (table, column, cutoff, cap) in specs)
            {
                using (var delCmd = conn.CreateCommand())
                {
                    delCmd.Transaction = tx;
                    delCmd.CommandText = $"DELETE FROM {table} WHERE {column} < $cutoff";
                    delCmd.Parameters.AddWithValue("$cutoff", cutoff);
                    delCmd.ExecuteNonQuery();
                }

                var hosts = new List<string>();
                using (var hostCmd = conn.CreateCommand())
                {
                    hostCmd.Transaction = tx;
                    hostCmd.CommandText = $"SELECT DISTINCT host FROM {table}";
                    using var reader = hostCmd.ExecuteReader();
                    while (reader.Read())
                    {
                        hosts.Add(reader.GetString(0));
                    }
                }

                foreach (string host in hosts)
                {
                    using var trimCmd = conn.CreateCommand();
                    trimCmd.Transaction = tx;
                    trimCmd.CommandText = $"DELETE FROM {table} WHERE rowid IN (SELECT rowid FROM {table} WHERE host=$host ORDER BY {column} DESC LIMIT -1 OFFSET $cap)";
                    trimCmd.Parameters.AddWithValue("$host", host);
                    trimCmd.Parameters.AddWithValue("$cap", cap);
                    trimCmd.ExecuteNonQuery();
                }
            }

            tx.Commit();
        }
        catch
        {
            try { tx.Rollback(); } catch { }
            throw;
        }

        _lastCleanup = now;
        _insertsSinceCleanup = 0;
    }

    private SqliteConnection RequireConnectionLocked()
    {
        if (Volatile.Read(ref _closed) != 0 || _connection is null)
        {
            throw new HistoryStoreException(HistoryStoreErrorCode.Closed, "历史数据库已关闭。");
        }

        return _connection;
    }

    private static double ToUnixSeconds(DateTimeOffset dto) =>
        (dto.UtcTicks - DateTimeOffset.UnixEpoch.UtcTicks) / (double)TimeSpan.TicksPerSecond;

    private static DateTimeOffset FromUnixSeconds(double unixSeconds)
    {
        long ticks = DateTimeOffset.UnixEpoch.UtcTicks + (long)Math.Round(unixSeconds * TimeSpan.TicksPerSecond);
        return new DateTimeOffset(ticks, TimeSpan.Zero);
    }

    private static double? ReadNullableDouble(SqliteDataReader reader, int ordinal) =>
        reader.IsDBNull(ordinal) ? null : reader.GetDouble(ordinal);

    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _acceptingWrites, 0) == 0)
        {
            return;
        }

        // Complete writer first so ConsumeMailboxAsync drains buffered samples cleanly BEFORE cancelling
        _writeMailbox.Writer.TryComplete();
        try { await _mailboxConsumerTask.WaitAsync(TimeSpan.FromSeconds(2)).ConfigureAwait(false); } catch { }

        Interlocked.Exchange(ref _closed, 1);
        await _mailboxCts.CancelAsync().ConfigureAwait(false);
        try { await _mailboxConsumerTask.WaitAsync(TimeSpan.FromMilliseconds(500)).ConfigureAwait(false); } catch { }

        await _dbLock.WaitAsync().ConfigureAwait(false);
        try
        {
            _connection?.Close();
            _connection?.Dispose();
            _connection = null;
        }
        finally
        {
            _dbLock.Release();
        }

        _mailboxCts.Dispose();
        _drainLock.Dispose();
        _dbLock.Dispose();
    }

    public void Dispose()
    {
        DisposeAsync().AsTask().GetAwaiter().GetResult();
    }
}
