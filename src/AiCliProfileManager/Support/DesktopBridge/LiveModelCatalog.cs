using System.Diagnostics;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;

// Refresh only the advertised catalog. The running engine, threads, provider
// routing, credentials and the managed model set are never replaced here.
internal sealed class LiveModelCatalog
{
    private static readonly TimeSpan RefreshInterval = TimeSpan.FromMinutes(1);
    private static readonly TimeSpan RefreshLimit = TimeSpan.FromMinutes(2);
    private readonly JsonObject startupPlan;
    private readonly Dictionary<string, HashSet<string>> managedProviderModels = new(StringComparer.Ordinal);
    private readonly HashSet<string> managedModels = new(StringComparer.Ordinal);
    private readonly SemaphoreSlim gate = new(1, 1);
    private readonly Dictionary<string, Snapshot> snapshots = new(StringComparer.Ordinal);
    private readonly Queue<string> snapshotOrder = new();
    private Snapshot? current;
    private JsonArray? advertisedOfficial;
    private Task? refreshing;
    private DateTimeOffset refreshAfter = DateTimeOffset.UtcNow + RefreshInterval;
    private string sourceStamp;
    private sealed record Snapshot(string Id, JsonObject Result, JsonObject[] Models);

    public LiveModelCatalog(JsonObject plan)
    {
        startupPlan = (JsonObject)plan.DeepClone();
        advertisedOfficial = startupPlan["upstreamModels"] as JsonArray;
        var modelProviders = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var value in startupPlan["models"]?.AsArray() ?? [])
        {
            if (value is not JsonObject entry) continue;
            var model = entry["model"]?.GetValue<string>();
            var provider = entry["routeProviderId"]?.GetValue<string>() ?? entry["providerId"]?.GetValue<string>();
            if (string.IsNullOrWhiteSpace(model) || string.IsNullOrWhiteSpace(provider)) continue;
            modelProviders[model] = provider;
            managedModels.Add(model);
            if (!managedProviderModels.TryGetValue(provider, out var set))
                managedProviderModels[provider] = set = new HashSet<string>(StringComparer.Ordinal);
            set.Add(model);
        }
        foreach (var value in startupPlan["legacyModels"]?.AsArray() ?? [])
        {
            if (value is not JsonObject legacy) continue;
            var alias = legacy["model"]?.GetValue<string>();
            var canonical = legacy["canonicalModel"]?.GetValue<string>();
            if (string.IsNullOrWhiteSpace(alias) || string.IsNullOrWhiteSpace(canonical) ||
                !modelProviders.TryGetValue(canonical, out var provider)) continue;
            managedModels.Add(alias);
            managedProviderModels[provider].Add(alias);
        }
        sourceStamp = GetSourceStamp();
    }

    public async Task<JsonObject> ListAsync(JsonObject? parameters,
        Func<string, JsonObject, Task<JsonObject>> callUpstream, CancellationToken cancellationToken)
    {
        parameters ??= new JsonObject();
        // Do not guess the meaning of a future protocol option.
        if (parameters.Any(p => p.Key is not ("cursor" or "limit" or "includeHidden" or "modelProvider")))
            return await callUpstream("model/list", parameters).ConfigureAwait(false);
        bool includeHidden;
        int limit;
        string? cursor;
        string? modelProvider;
        try
        {
            includeHidden = parameters["includeHidden"]?.GetValue<bool>() ?? false;
            limit = parameters["limit"]?.GetValue<int>() ?? 100;
            cursor = parameters["cursor"]?.GetValue<string>();
            modelProvider = parameters["modelProvider"]?.GetValue<string>();
            if (limit < 1) throw new InvalidOperationException();
        }
        catch (Exception ex) when (ex is InvalidOperationException or FormatException or OverflowException)
        {
            throw new RpcException(-32602, "Invalid model list parameters.");
        }
        // Only serve unscoped listings, official OpenAI listings, and active AICLI
        // managed providers. Unknown or unconfigured providers pass straight through
        // so native Codex handles them or returns modelProviderNotConfigured.
        if (modelProvider is not null && modelProvider != "openai" && !managedProviderModels.ContainsKey(modelProvider))
            return await callUpstream("model/list", parameters).ConfigureAwait(false);

        await gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (cursor is not null)
            {
                var parts = cursor.Split(':');
                Snapshot? saved;
                int offset;
                if (modelProvider is null)
                {
                    if (parts.Length != 4 || parts[0] != "aicli-models-v1" ||
                        !snapshots.TryGetValue(parts[1], out saved) ||
                        parts[2] != (includeHidden ? "1" : "0") ||
                        !int.TryParse(parts[3], NumberStyles.None, CultureInfo.InvariantCulture, out offset))
                        throw new RpcException(-32602, "Model list cursor is invalid or expired; request the first page again.");
                }
                else
                {
                    if (parts.Length != 5 || parts[0] != "aicli-models-v2" ||
                        !snapshots.TryGetValue(parts[1], out saved) ||
                        parts[2] != (includeHidden ? "1" : "0") ||
                        parts[3] != ScopeKey(modelProvider) ||
                        !int.TryParse(parts[4], NumberStyles.None, CultureInfo.InvariantCulture, out offset))
                        throw new RpcException(-32602, "Model list cursor is invalid or expired; request the first page again.");
                }
                return Page(saved, includeHidden, modelProvider, offset, limit);
            }

            // Startup has already obtained the official catalog. Ask the running
            // native engine for its wire representation, not a handwritten mapper.
            if (current is null)
                current = Save(await ReadAllAsync(callUpstream).ConfigureAwait(false));

            // Start even the synchronous part (copying the plan and starting a process)
            // off the request path. The token belongs to the bridge, not one menu request.
            if (refreshing is not { IsCompleted: false } && (DateTimeOffset.UtcNow >= refreshAfter || GetSourceStamp() != sourceStamp))
                refreshing = Task.Run(() => PublishRefreshAsync(cancellationToken));
            return Page(current, includeHidden, modelProvider, 0, limit);
        }
        finally { gate.Release(); }
    }

    private async Task PublishRefreshAsync(CancellationToken cancellationToken)
    {
        try
        {
            if (await RefreshAsync(cancellationToken).ConfigureAwait(false) is not { } fresh) return;
            await gate.WaitAsync(cancellationToken).ConfigureAwait(false);
            try
            {
                current = Save(fresh.List);
                advertisedOfficial = fresh.Official;
            }
            finally { gate.Release(); }
            DesktopPlan.SaveOfficialModels(startupPlan, fresh.Official);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { }
        catch (Exception ex)
        {
            await Program.WriteErrorAsync($"Desktop model catalog refresh failed ({ex.GetType().Name}); keeping the last complete model list.").ConfigureAwait(false);
        }
        finally
        {
            // Debounce failures too. A broken source must not start a process for every render.
            await gate.WaitAsync().ConfigureAwait(false);
            try
            {
                sourceStamp = GetSourceStamp();
                refreshAfter = DateTimeOffset.UtcNow + RefreshInterval;
            }
            finally { gate.Release(); }
        }
    }

    // Null when the official list did not change.
    private async Task<(JsonArray Official, JsonObject List)?> RefreshAsync(CancellationToken cancellationToken)
    {
        // Own copy: later requests read the startup plan while this still runs.
        var candidate = (JsonObject)startupPlan.DeepClone();
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(RefreshLimit);
        var fresh = await DesktopPlan.ReloadCatalogAsync(candidate, timeout.Token).ConfigureAwait(false);
        if (fresh["upstreamModels"] is not JsonArray official || official.Count == 0 ||
            !string.Equals(fresh["codexHome"]?.GetValue<string>(),
                candidate["codexHome"]?.GetValue<string>(), StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("No valid official catalog was returned.");
        if (JsonNode.DeepEquals(official, advertisedOfficial)) return null;

        // Preserve both the running engine and all startup routing.
        candidate["upstreamModels"] = official.DeepClone();
        var converter = new ModelRouter(candidate); // validates ID collisions
        return (official, await ConvertWithNativeEngineAsync(candidate, converter.StartupCatalogPath!, timeout.Token).ConfigureAwait(false));
    }

    private Snapshot Save(JsonObject result)
    {
        if (result["data"] is not JsonArray rows || rows.Count == 0)
            throw new InvalidOperationException("The model list is empty or malformed.");
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var models = new List<JsonObject>();
        foreach (var row in rows)
        {
            if (row is not JsonObject model || model["id"] is not JsonValue idValue ||
                !idValue.TryGetValue<string>(out var id) || string.IsNullOrWhiteSpace(id) || !seen.Add(id))
                throw new InvalidOperationException("The model list contains an invalid or duplicate ID.");
            models.Add((JsonObject)model.DeepClone());
        }
        foreach (var entry in startupPlan["models"]!.AsArray())
        {
            var id = entry?["model"]?.GetValue<string>();
            if (id is null || !models.Any(m => m["model"]?.GetValue<string>() == id))
                throw new InvalidOperationException("A managed model is missing from the model list.");
        }
        var bytes = Encoding.UTF8.GetBytes(result.ToJsonString());
        var key = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant()[..16];
        if (snapshots.TryGetValue(key, out var existing)) return existing;
        var snapshot = new Snapshot(key, (JsonObject)result.DeepClone(), models.ToArray());
        snapshots.Add(key, snapshot);
        snapshotOrder.Enqueue(key);
        // Pagination pins one immutable generation, even across a refresh.
        while (snapshotOrder.Count > 8) snapshots.Remove(snapshotOrder.Dequeue());
        return snapshot;
    }

    private static string ScopeKey(string modelProvider) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(modelProvider))).ToLowerInvariant()[..16];

    private static string ModelId(JsonObject model) =>
        model["model"]?.GetValue<string>() ?? model["id"]?.GetValue<string>() ?? "";

    private JsonObject Page(Snapshot snapshot, bool includeHidden, string? modelProvider, int offset, int limit)
    {
        IEnumerable<JsonObject> scoped = snapshot.Models;
        if (modelProvider == "openai")
            scoped = scoped.Where(m => !managedModels.Contains(ModelId(m)));
        else if (modelProvider is not null && managedProviderModels.TryGetValue(modelProvider, out var allowed))
            scoped = scoped.Where(m => allowed.Contains(ModelId(m)));

        var rows = scoped.Where(m => includeHidden || m["hidden"]?.GetValue<bool>() != true).ToArray();
        if (offset < 0 || offset > rows.Length)
            throw new RpcException(-32602, "Model list cursor offset is invalid.");

        // A provider-scoped slice excludes the global OpenAI default; mark its first
        // visible model as default so Desktop lookups expecting a default still resolve.
        var fallbackDefaultIndex = -1;
        if (modelProvider is not null && rows.Length > 0 && !rows.Any(m => m["isDefault"]?.GetValue<bool>() == true))
        {
            fallbackDefaultIndex = Array.FindIndex(rows, m => m["hidden"]?.GetValue<bool>() != true);
            if (fallbackDefaultIndex < 0) fallbackDefaultIndex = 0;
        }

        var take = Math.Min(limit, rows.Length - offset);
        var result = (JsonObject)snapshot.Result.DeepClone();
        var data = new JsonArray();
        for (var i = offset; i < offset + take; i++)
        {
            var clone = (JsonObject)rows[i].DeepClone();
            if (i == fallbackDefaultIndex) clone["isDefault"] = true;
            data.Add(clone);
        }
        result["data"] = data;
        var next = offset + take;
        result["nextCursor"] = next < rows.Length
            ? (modelProvider is null
                ? $"aicli-models-v1:{snapshot.Id}:{(includeHidden ? "1" : "0")}:{next}"
                : $"aicli-models-v2:{snapshot.Id}:{(includeHidden ? "1" : "0")}:{ScopeKey(modelProvider)}:{next}")
            : null;
        return new JsonObject { ["result"] = result };
    }

    private string GetSourceStamp()
    {
        var home = startupPlan["codexHome"]!.GetValue<string>();
        var paths = new List<string> { Path.Combine(home, "models_cache.json"), Path.Combine(home, "config.toml") };
        // The already-existing fixture entry is also a real changing source in
        // integration tests; no timer or process behavior is stubbed out.
        var fixture = Environment.GetEnvironmentVariable(Program.PlanFixtureEnvironmentVariable);
        if (!string.IsNullOrWhiteSpace(fixture)) paths.Add(fixture);
        return string.Join("|", paths.Select(path =>
        {
            try { var f = new FileInfo(path); return f.Exists ? $"{f.Length}:{f.LastWriteTimeUtc.Ticks}" : "missing"; }
            catch (IOException) { return "unavailable"; }
            catch (UnauthorizedAccessException) { return "unavailable"; }
        }));
    }

    private static async Task<JsonObject> ReadAllAsync(Func<string, JsonObject, Task<JsonObject>> call)
    {
        var all = new JsonArray();
        var cursors = new HashSet<string>(StringComparer.Ordinal);
        string? cursor = null;
        JsonObject? template = null;
        do
        {
            var response = await call("model/list", new JsonObject
                { ["includeHidden"] = true, ["limit"] = 100, ["cursor"] = cursor }).ConfigureAwait(false);
            if (response["error"] is JsonObject error)
                throw new RpcException(error["code"]?.GetValue<int>() ?? -32603,
                    error["message"]?.GetValue<string>() ?? "Native model listing failed.");
            if (response["result"] is not JsonObject result || result["data"] is not JsonArray data)
                throw new InvalidOperationException("Native model list has no data array.");
            template ??= (JsonObject)result.DeepClone();
            foreach (var model in data) all.Add(model?.DeepClone());
            cursor = result["nextCursor"]?.GetValue<string>();
            if (all.Count > 10000 || (cursor is not null && (!cursors.Add(cursor) || data.Count == 0)))
                throw new InvalidOperationException("Native model pagination did not terminate.");
        } while (cursor is not null);
        template!["data"] = all;
        template["nextCursor"] = null;
        return template;
    }

    private static async Task<JsonObject> ConvertWithNativeEngineAsync(JsonObject plan, string catalogPath, CancellationToken token)
    {
        using var process = Program.CreateProcess(plan, new[]
        {
            "app-server", "--stdio", "-c", "model_catalog_json=" + System.Text.Json.JsonSerializer.Serialize(catalogPath)
        }, redirect: true);
        process.StartInfo.Environment["CODEX_HOME"] = plan["codexHome"]!.GetValue<string>();
        if (!process.Start()) throw new InvalidOperationException("Native catalog reader could not start.");
        ChildProcessLifetime? lifetime = null;
        try
        {
            lifetime = ChildProcessLifetime.Attach(process);
            var stderr = process.StandardError.ReadToEndAsync(token);
            var number = 0;
            async Task<JsonObject> Call(string method, JsonObject parameters)
            {
                var id = ++number;
                var request = new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id, ["method"] = method, ["params"] = parameters };
                await process.StandardInput.WriteLineAsync(request.ToJsonString().AsMemory(), token).ConfigureAwait(false);
                await process.StandardInput.FlushAsync(token).ConfigureAwait(false);
                while (true)
                {
                    var line = await process.StandardOutput.ReadLineAsync(token).ConfigureAwait(false);
                    if (line is null) throw new IOException("Native catalog reader closed before replying.");
                    if (JsonNode.Parse(line) is not JsonObject response) continue;
                    if (response["id"] is JsonValue value && value.TryGetValue<int>(out var received) && received == id)
                        return response;
                }
            }
            var init = await Call("initialize", new JsonObject
                { ["clientInfo"] = new JsonObject { ["name"] = "aicli-model-catalog", ["version"] = "1" } }).ConfigureAwait(false);
            if (init["error"] is not null) throw new InvalidOperationException("Native catalog initialization failed.");
            await process.StandardInput.WriteLineAsync("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}".AsMemory(), token).ConfigureAwait(false);
            return await ReadAllAsync(Call).ConfigureAwait(false);
        }
        finally
        {
            Program.KillProcessTree(process);
            lifetime?.Dispose();
        }
    }
}
