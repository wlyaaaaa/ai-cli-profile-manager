using System.Collections.Concurrent;
using System.IO.Pipes;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

internal sealed partial class RpcTransport
{
    private const string DefaultCodexWakePipeName = "AiCli.CodexWake";
    private const string DefaultPeerWakeDir = @"E:\Data\PCConfig\PeerWake";
    private const int MaxCodexWakeRequestBytes = 512;
    private const double StopMarkerTtlSeconds = 86400.0;
    private const string PeerWakeEnvelope =
        "<cross-session-message>AI 同伴留言，请只处理钩子递入的内容，无新留言就结束。</cross-session-message>";
    private const string ReportWakeEnvelope =
        "<task-notification><summary>汇报页有待收答复</summary>机器转交，仅处理钩子交来的新答复，以本人最新指令为准。</task-notification>";

    private static readonly TimeSpan CodexWakeReadTimeout = TimeSpan.FromSeconds(2);
    private static readonly TimeSpan CodexWakeWriteTimeout = TimeSpan.FromSeconds(2);
    private static readonly UTF8Encoding WakeUtf8NoBom = new(encoderShouldEmitUTF8Identifier: false);
    private static readonly UTF8Encoding WakeStrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    private readonly ConcurrentDictionary<string, string> activeWakeTurns = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, SemaphoreSlim> wakeThreadLocks = new(StringComparer.Ordinal);

    private static string ResolveCodexWakePipeName()
    {
        var raw = Environment.GetEnvironmentVariable("AICLI_CODEX_WAKE_PIPE");
        if (string.IsNullOrWhiteSpace(raw)) return DefaultCodexWakePipeName;
        raw = raw.Trim();
        const string prefix = @"\\.\pipe\";
        if (raw.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            raw = raw[prefix.Length..];
        return string.IsNullOrWhiteSpace(raw) ? DefaultCodexWakePipeName : raw;
    }

    private static string ResolvePeerWakeDir()
    {
        var raw = Environment.GetEnvironmentVariable("PEER_WAKE_DIR");
        return string.IsNullOrWhiteSpace(raw) ? DefaultPeerWakeDir : raw.Trim();
    }

    internal static string ComputePeerWakeDigest(string threadId) =>
        Convert.ToHexString(SHA256.HashData(WakeUtf8NoBom.GetBytes("codex:" + threadId.ToLowerInvariant()))).ToLowerInvariant();

    private void ObserveCodexWakeTurn(string threadId, string turnId, bool started, JsonObject turn)
    {
        if (started)
        {
            activeWakeTurns[threadId] = turnId;
            return;
        }
        activeWakeTurns.TryRemove(new KeyValuePair<string, string>(threadId, turnId));
        if (TryGetString(turn["status"], out var status) && status == "interrupted")
            TrackBackgroundWork(WriteStopMarkerAsync(threadId, "turn_interrupted"));
    }

    private void ObserveCodexWakeClientRequest(string method, string threadId)
    {
        var reason = method switch
        {
            "turn/interrupt" => "turn_interrupt",
            "thread/archive" => "thread_archive",
            "thread/delete" => "thread_delete",
            _ => null
        };
        if (reason is not null)
            TrackBackgroundWork(WriteStopMarkerAsync(threadId, reason));
    }

    private void ObserveCodexWakeThreadClosed(string threadId)
    {
        activeWakeTurns.TryRemove(threadId, out _);
        if (CanonicalGuid(threadId))
            TrackBackgroundWork(WriteStopMarkerAsync(threadId, "thread_closed"));
    }

    private async Task ReceiveCodexWakeAsync(CancellationToken token)
    {
        var pipeName = ResolveCodexWakePipeName();
        try
        {
            while (!token.IsCancellationRequested)
            {
                NamedPipeServerStream? pipe = null;
                try
                {
                    pipe = new NamedPipeServerStream(
                        pipeName,
                        PipeDirection.InOut,
                        NamedPipeServerStream.MaxAllowedServerInstances,
                        PipeTransmissionMode.Byte,
                        PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly,
                        inBufferSize: 4096,
                        outBufferSize: 4096);
                    await pipe.WaitForConnectionAsync(token).ConfigureAwait(false);
                    var connected = pipe;
                    pipe = null;
                    TrackBackgroundWork(HandleCodexWakeConnectionAsync(connected, token));
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested)
                {
                    pipe?.Dispose();
                    return;
                }
                catch (UnauthorizedAccessException error)
                {
                    pipe?.Dispose();
                    await Program.WriteErrorAsync($"Codex wake pipe unavailable ({error.GetType().Name}).").ConfigureAwait(false);
                    return;
                }
                catch (IOException error)
                {
                    pipe?.Dispose();
                    await Program.WriteErrorAsync($"Codex wake pipe error ({error.GetType().Name}).").ConfigureAwait(false);
                    try { await Task.Delay(TimeSpan.FromMilliseconds(100), token).ConfigureAwait(false); }
                    catch (OperationCanceledException) { return; }
                }
                catch
                {
                    pipe?.Dispose();
                    throw;
                }
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error)
        {
            await Program.WriteErrorAsync($"Codex wake listener stopped ({error.GetType().Name}).").ConfigureAwait(false);
        }
    }

    private async Task HandleCodexWakeConnectionAsync(NamedPipeServerStream pipe, CancellationToken token)
    {
        await Task.Yield();
        using (pipe)
        {
            try
            {
                var line = await ReadCodexWakeRequestLineAsync(pipe, token).ConfigureAwait(false);
                if (!TryParseCodexWakeRequest(line, out var threadId, out var kind))
                {
                    await WriteCodexWakeResponseAsync(pipe, new JsonObject { ["status"] = "invalid_request" }, token).ConfigureAwait(false);
                    return;
                }

                var envelope = kind == "peer" ? PeerWakeEnvelope : ReportWakeEnvelope;
                var response = await WakeCodexThreadAsync(threadId, envelope, token).ConfigureAwait(false);
                await WriteCodexWakeResponseAsync(pipe, response, token).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { }
            catch (Exception ex) when (ex is IOException or TimeoutException or OperationCanceledException or InvalidOperationException or JsonException)
            {
                await WriteCodexWakeResponseAsync(pipe, new JsonObject
                {
                    ["status"] = "unavailable",
                    ["error"] = TruncateSummary(ex.Message)
                }, token).ConfigureAwait(false);
            }
        }
    }

    private static async Task<string?> ReadCodexWakeRequestLineAsync(PipeStream pipe, CancellationToken token)
    {
        using var readTimeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        readTimeout.CancelAfter(CodexWakeReadTimeout);
        var buffer = new byte[MaxCodexWakeRequestBytes + 2];
        var total = 0;
        while (true)
        {
            if (total >= buffer.Length)
                return null;
            int read;
            try
            {
                read = await pipe.ReadAsync(buffer.AsMemory(total, buffer.Length - total), readTimeout.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (!token.IsCancellationRequested)
            {
                return null;
            }
            if (read == 0)
            {
                if (total == 0) return null;
                var length = total;
                if (length > 0 && buffer[length - 1] == (byte)'\r') length--;
                return length > MaxCodexWakeRequestBytes ? null : TryDecodeStrictUtf8(buffer, length);
            }
            var newlineIndex = Array.IndexOf(buffer, (byte)'\n', total, read);
            total += read;
            if (newlineIndex >= 0)
            {
                var length = newlineIndex;
                if (length > 0 && buffer[length - 1] == (byte)'\r') length--;
                return length > MaxCodexWakeRequestBytes ? null : TryDecodeStrictUtf8(buffer, length);
            }
            if (total > MaxCodexWakeRequestBytes &&
                !(total == MaxCodexWakeRequestBytes + 1 && buffer[MaxCodexWakeRequestBytes] == (byte)'\r'))
                return null;
        }
    }

    private static string? TryDecodeStrictUtf8(byte[] buffer, int length)
    {
        try { return WakeStrictUtf8.GetString(buffer, 0, length); }
        catch (DecoderFallbackException) { return null; }
    }

    private static bool TryParseCodexWakeRequest(string? line, out string threadId, out string kind)
    {
        threadId = string.Empty;
        kind = string.Empty;
        if (line is null) return false;
        try
        {
            if (JsonNode.Parse(line) is not JsonObject request) return false;
            if (!HasOnly(request, "threadId", "kind")) return false;
            if (!TryGetString(request["threadId"], out var parsedThreadId) || !CanonicalGuid(parsedThreadId)) return false;
            if (!TryGetString(request["kind"], out var parsedKind) || parsedKind is not ("peer" or "report")) return false;
            threadId = parsedThreadId;
            kind = parsedKind;
            return true;
        }
        catch (Exception ex) when (ex is JsonException or ArgumentException)
        {
            return false;
        }
    }

    private static async Task WriteCodexWakeResponseAsync(PipeStream pipe, JsonObject response, CancellationToken token)
    {
        using var writeTimeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        writeTimeout.CancelAfter(CodexWakeWriteTimeout);
        var bytes = WakeUtf8NoBom.GetBytes(response.ToJsonString() + "\n");
        try
        {
            await pipe.WriteAsync(bytes, writeTimeout.Token).ConfigureAwait(false);
            await pipe.FlushAsync(writeTimeout.Token).ConfigureAwait(false);
        }
        catch (IOException) { }
        catch (ObjectDisposedException) { }
        catch (OperationCanceledException) when (!token.IsCancellationRequested) { }
    }

    private async Task<JsonObject> WakeCodexThreadAsync(string threadId, string envelope, CancellationToken token)
    {
        var gate = wakeThreadLocks.GetOrAdd(threadId, _ => new SemaphoreSlim(1, 1));
        await gate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            string? failedSteerTurn = null;
            if (activeWakeTurns.TryGetValue(threadId, out var activeTurn))
            {
                var steer = await TrySteerCodexWakeAsync(threadId, activeTurn, envelope, token).ConfigureAwait(false);
                if (steer is not null) return steer;
                failedSteerTurn = activeTurn;
            }

            var read = await CallBoundedUpstreamAsync("thread/read", new JsonObject
            {
                ["threadId"] = threadId,
                ["includeTurns"] = false
            }, token).ConfigureAwait(false);

            if (read["error"] is JsonObject readError)
            {
                if (IsArchivedRpcError(readError))
                    return new JsonObject { ["status"] = "archived" };
                return new JsonObject
                {
                    ["status"] = "unavailable",
                    ["error"] = SummarizeRpcError(readError)
                };
            }

            if (read["result"]?["thread"] is not JsonObject thread)
                return new JsonObject
                {
                    ["status"] = "unavailable",
                    ["error"] = "thread/read returned no thread"
                };

            if (IsArchivedThread(thread))
                return new JsonObject { ["status"] = "archived" };

            if (!await NativeThreadLoadedAsync(threadId, () => !shutdown.IsCancellationRequested).ConfigureAwait(false))
                return new JsonObject { ["status"] = "not_loaded" };

            var statusType = TryGetString(thread["status"]?["type"], out var observedStatus) ? observedStatus : string.Empty;
            if (statusType is "inProgress" or "running" or "active")
            {
                if (activeWakeTurns.TryGetValue(threadId, out var currentTurn) &&
                    !string.Equals(currentTurn, failedSteerTurn, StringComparison.Ordinal))
                {
                    var retrySteer = await TrySteerCodexWakeAsync(threadId, currentTurn, envelope, token).ConfigureAwait(false);
                    if (retrySteer is not null) return retrySteer;
                }
                return new JsonObject
                {
                    ["status"] = "working",
                    ["retry"] = true
                };
            }

            if (statusType is "idle" or "systemError")
            {
                if (failedSteerTurn is not null)
                    activeWakeTurns.TryRemove(new KeyValuePair<string, string>(threadId, failedSteerTurn));

                var start = await CallBoundedUpstreamAsync("turn/start", new JsonObject
                {
                    ["threadId"] = threadId,
                    ["input"] = new JsonArray(new JsonObject
                    {
                        ["type"] = "text",
                        ["text"] = envelope
                    })
                }, token).ConfigureAwait(false);

                if (start["error"] is JsonObject startError)
                {
                    var summary = SummarizeRpcError(startError);
                    return new JsonObject
                    {
                        ["status"] = IsQuotaExhaustedError(startError) ? "quota_exhausted" : "unavailable",
                        ["error"] = summary
                    };
                }

                if (TryGetString(start["result"]?["turn"]?["id"], out var newId))
                {
                    var turnStatus = TryGetString(start["result"]?["turn"]?["status"], out var observedTurnStatus)
                        ? observedTurnStatus
                        : string.Empty;
                    if (turnStatus is not ("completed" or "failed" or "interrupted"))
                        activeWakeTurns.TryAdd(threadId, newId);
                    return new JsonObject
                    {
                        ["status"] = "waking",
                        ["via"] = "bridge_start",
                        ["turnId"] = newId
                    };
                }

                return new JsonObject
                {
                    ["status"] = "unavailable",
                    ["error"] = "turn/start returned no turn id"
                };
            }

            if (statusType == "notLoaded")
                return new JsonObject { ["status"] = "not_loaded" };

            return new JsonObject
            {
                ["status"] = "unavailable",
                ["error"] = string.IsNullOrEmpty(statusType)
                    ? "thread status unavailable"
                    : "unexpected thread status: " + statusType
            };
        }
        finally
        {
            gate.Release();
        }
    }

    private async Task<JsonObject?> TrySteerCodexWakeAsync(string threadId, string expectedTurnId, string envelope, CancellationToken token)
    {
        var steer = await CallBoundedUpstreamAsync("turn/steer", new JsonObject
        {
            ["threadId"] = threadId,
            ["expectedTurnId"] = expectedTurnId,
            ["input"] = new JsonArray(new JsonObject
            {
                ["type"] = "text",
                ["text"] = envelope
            })
        }, token).ConfigureAwait(false);

        if (steer["error"] is null &&
            TryGetString(steer["result"]?["turnId"], out var steeredId) &&
            steeredId == expectedTurnId)
        {
            return new JsonObject
            {
                ["status"] = "waking",
                ["via"] = "bridge_steer",
                ["turnId"] = expectedTurnId
            };
        }
        return null;
    }

    private static bool IsArchivedThread(JsonObject thread)
    {
        if (thread["archived"] is JsonValue archivedValue &&
            archivedValue.TryGetValue<bool>(out var isArchived) && isArchived)
            return true;
        return TryGetString(thread["path"], out var path) && HasPathSegment(path, "archived_sessions");
    }

    private static bool HasPathSegment(string path, string segment) =>
        path.Split(['\\', '/'], StringSplitOptions.RemoveEmptyEntries)
            .Any(part => part.Equals(segment, StringComparison.OrdinalIgnoreCase));

    private static bool IsArchivedRpcError(JsonObject error)
    {
        static bool ContainsArchivedKeyword(string? text) =>
            !string.IsNullOrEmpty(text) &&
            (text.Contains("archived", StringComparison.OrdinalIgnoreCase) ||
             text.Contains("not found", StringComparison.OrdinalIgnoreCase) ||
             text.Contains("not_found", StringComparison.OrdinalIgnoreCase) ||
             text.Contains("deleted", StringComparison.OrdinalIgnoreCase) ||
             text.Contains("no rollout found", StringComparison.OrdinalIgnoreCase));

        if (TryGetString(error["message"], out var msg) && ContainsArchivedKeyword(msg)) return true;
        if (TryGetString(error["reason"], out var reason) && ContainsArchivedKeyword(reason)) return true;
        if (error["data"] is JsonObject data)
        {
            if (TryGetString(data["message"], out var dataMsg) && ContainsArchivedKeyword(dataMsg)) return true;
            if (TryGetString(data["reason"], out var dataReason) && ContainsArchivedKeyword(dataReason)) return true;
        }
        return false;
    }

    private static bool IsQuotaExhaustedError(JsonObject error)
    {
        static bool MatchesCodexErrorInfo(JsonNode? info)
        {
            if (TryGetString(info, out var kind))
                return kind.Equals("usageLimitExceeded", StringComparison.OrdinalIgnoreCase) ||
                       kind.Equals("usage_limit_exceeded", StringComparison.OrdinalIgnoreCase);
            if (info is JsonObject obj)
            {
                foreach (var pair in obj)
                {
                    if (pair.Key.Equals("usageLimitExceeded", StringComparison.OrdinalIgnoreCase) ||
                        pair.Key.Equals("usage_limit_exceeded", StringComparison.OrdinalIgnoreCase))
                        return true;
                    if (pair.Key.Equals("type", StringComparison.OrdinalIgnoreCase) &&
                        TryGetString(pair.Value, out var nested) &&
                        (nested.Equals("usageLimitExceeded", StringComparison.OrdinalIgnoreCase) ||
                         nested.Equals("usage_limit_exceeded", StringComparison.OrdinalIgnoreCase)))
                        return true;
                }
            }
            return false;
        }

        if (MatchesCodexErrorInfo(error["codexErrorInfo"]) ||
            MatchesCodexErrorInfo(error["data"]?["codexErrorInfo"]))
            return true;

        if ((TryGetString(error["reason"], out var reason) &&
             reason.Equals("budget_limited", StringComparison.OrdinalIgnoreCase)) ||
            (TryGetString(error["data"]?["reason"], out var dataReason) &&
             dataReason.Equals("budget_limited", StringComparison.OrdinalIgnoreCase)))
            return true;

        var summary = SummarizeRpcError(error);
        return summary.Contains("usage limit", StringComparison.OrdinalIgnoreCase) ||
               summary.Contains("quota", StringComparison.OrdinalIgnoreCase);
    }

    private static string SummarizeRpcError(JsonObject error)
    {
        if (TryGetString(error["message"], out var message)) return TruncateSummary(message);
        if (TryGetString(error["data"]?["message"], out var dataMessage)) return TruncateSummary(dataMessage);
        if (TryGetString(error["reason"], out var reason)) return TruncateSummary(reason);
        if (TryGetString(error["data"]?["reason"], out var dataReason)) return TruncateSummary(dataReason);
        if (error["codexErrorInfo"] is JsonNode info) return TruncateSummary(info.ToJsonString());
        return "rpc_error";
    }

    private static string TruncateSummary(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return "rpc_error";
        var cleaned = text.Replace('\r', ' ').Replace('\n', ' ').Trim();
        return cleaned.Length <= 240 ? cleaned : cleaned[..240];
    }

    private async Task WriteStopMarkerAsync(string threadId, string reason)
    {
        await Task.Yield();
        if (!CanonicalGuid(threadId)) return;
        var root = ResolvePeerWakeDir();
        if (!Path.IsPathFullyQualified(root)) return;
        var digest = ComputePeerWakeDigest(threadId);

        try
        {
            var markersDir = Path.Combine(root, "stop-markers");
            Directory.CreateDirectory(markersDir);
            var markerPath = Path.Combine(markersDir, digest + ".json");
            var stoppedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
            var payload = new JsonObject
            {
                ["stopped_at"] = stoppedAt,
                ["expires"] = stoppedAt + StopMarkerTtlSeconds,
                ["reason"] = reason,
                ["thread_id"] = threadId
            };
            var content = payload.ToJsonString();
            var tempPath = Path.Combine(markersDir, $"{digest}.{sessionId}.{Guid.NewGuid():N}.tmp");
            try
            {
                await File.WriteAllTextAsync(tempPath, content, WakeUtf8NoBom).ConfigureAwait(false);
                for (var attempt = 0; ; attempt++)
                {
                    try
                    {
                        File.Move(tempPath, markerPath, overwrite: true);
                        break;
                    }
                    catch (Exception ex) when ((ex is IOException or UnauthorizedAccessException) && attempt < 3)
                    {
                        await Task.Delay(15).ConfigureAwait(false);
                    }
                }
            }
            finally
            {
                try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            await Program.WriteErrorAsync($"Peer wake stop marker could not be written ({ex.GetType().Name}).").ConfigureAwait(false);
        }

        try
        {
            var stopFilesDir = Path.Combine(root, "stop-files", digest);
            if (!Directory.Exists(stopFilesDir)) return;
            foreach (var registrationPath in Directory.EnumerateFiles(stopFilesDir, "*.json"))
            {
                try
                {
                    var text = await File.ReadAllTextAsync(registrationPath, Encoding.UTF8).ConfigureAwait(false);
                    if (JsonNode.Parse(text) is not JsonObject entry ||
                        !TryGetString(entry["stop_file"], out var stopFilePath) ||
                        !Path.IsPathFullyQualified(stopFilePath))
                        continue;
                    var parent = Path.GetDirectoryName(stopFilePath);
                    if (!string.IsNullOrEmpty(parent))
                        Directory.CreateDirectory(parent);
                    await File.WriteAllTextAsync(stopFilePath, "stopped\n", WakeUtf8NoBom).ConfigureAwait(false);
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or ArgumentException or NotSupportedException)
                {
                    // Single-file IO or parse failure must not abort remaining stop files.
                }
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
    }
}
