using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

[assembly: System.Runtime.CompilerServices.InternalsVisibleTo("RouterTests")]

internal static class Program
{
    internal const string PlanFixtureEnvironmentVariable = "AICLI_DESKTOP_PLAN_FILE";

    public static Task<int> Main(string[] args) => RunAsync(args);

    internal static async Task<int> RunAsync(string[] args, Func<string?>? packageEngine = null)
    {
        if (args is ["--aicli-prepare-desktop-plan"])
        {
            try
            {
                var prepared = await DesktopPlan.PrepareForEnableAsync().ConfigureAwait(false);
                await Console.OpenStandardOutput().WriteAsync(JsonSerializer.SerializeToUtf8Bytes(prepared)).ConfigureAwait(false);
                return 0;
            }
            catch (Exception ex)
            {
                await WriteErrorAsync($"Could not prepare the desktop launch plan: {ex.Message}").ConfigureAwait(false);
                return 1;
            }
        }
        var isAppServer = IsAppServerInvocation(args, out var startupCommand);
        if (startupCommand && string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable(PlanFixtureEnvironmentVariable)))
        {
            var engine = (packageEngine ?? RegisteredPackageEngine.Find)();
            if (engine is not null)
            {
                try { return await RunTransparentAsync(DesktopPlan.ForExecutable(engine), args, retryPlanOnStartFailure: true).ConfigureAwait(false); }
                catch (System.ComponentModel.Win32Exception) { }
                catch (InvalidOperationException) { }
            }
        }
        DesktopPlan plan;
        try
        {
            plan = await DesktopPlan.LoadAsync(upstreamOnly: !isAppServer).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            var planKind = isAppServer ? "full model" : "upstream";
            await WriteErrorAsync($"Desktop bridge could not load the Codex {planKind} launch plan ({ex.GetType().Name}: {ex.Message})").ConfigureAwait(false);
            return 1;
        }

        if (isAppServer)
        {
            using var closing = new CancellationTokenSource();
            var refresh = plan.FromLastRun ? DesktopPlan.RefreshForNextStartAsync(closing.Token) : Task.CompletedTask;
            var exitCode = await RpcTransport.RunAsync(plan.Json, args).ConfigureAwait(false);
            if (plan.FromLastRun && RpcTransport.EngineFailed) DesktopPlan.RequireFreshNextStart();
            closing.Cancel();
            await refresh.ConfigureAwait(false);
            return exitCode;
        }

        return await RunTransparentAsync(plan, args).ConfigureAwait(false);
    }

    private static async Task<int> RunTransparentAsync(DesktopPlan plan, string[] args, bool retryPlanOnStartFailure = false)
    {
        using var process = CreateProcess(plan, args, redirect: false);
        try
        {
            if (!process.Start())
                throw new InvalidOperationException("The Codex engine did not start.");
        }
        catch (Exception ex)
        {
            if (retryPlanOnStartFailure) throw;
            await WriteErrorAsync($"Desktop bridge could not start the Codex engine ({ex.GetType().Name}).").ConfigureAwait(false);
            return 1;
        }

        ChildProcessLifetime lifetime;
        try
        {
            lifetime = ChildProcessLifetime.Attach(process);
        }
        catch (Exception ex)
        {
            Program.KillProcessTree(process);
            await WriteErrorAsync($"Desktop bridge could not bind the Codex process lifetime ({ex.GetType().Name}).").ConfigureAwait(false);
            return 1;
        }

        using (lifetime)
        {
            try
            {
                await process.WaitForExitAsync().ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                Program.KillProcessTree(process);
                await WriteErrorAsync($"Desktop bridge lost the Codex process ({ex.GetType().Name}).").ConfigureAwait(false);
                return 1;
            }
            lifetime.Dispose();
            return process.ExitCode;
        }
    }

    internal static Process CreateProcess(DesktopPlan plan, IReadOnlyList<string> args, bool redirect)
        => CreateProcess(plan.UpstreamFileName, plan.UpstreamPrefixArgs, args, redirect);

    internal static Process CreateProcess(JsonObject plan, IReadOnlyList<string> args, bool redirect)
    {
        var executable = plan["upstreamFileName"]?.GetValue<string>()
            ?? throw new InvalidOperationException("The launch plan has no upstream executable.");
        var prefix = new List<string>();
        if (plan["upstreamPrefixArgs"] is JsonArray prefixArgs)
        {
            foreach (var arg in prefixArgs)
            {
                if (arg is not JsonValue value || !value.TryGetValue<string>(out var text))
                    throw new InvalidOperationException("The launch plan has an invalid executable prefix.");
                prefix.Add(text);
            }
        }
        return CreateProcess(executable, prefix, args, redirect);
    }

    private static Process CreateProcess(string executable, IReadOnlyList<string> prefix, IReadOnlyList<string> args, bool redirect)
    {
        var startInfo = new ProcessStartInfo
        {
            FileName = executable,
            UseShellExecute = false,
            CreateNoWindow = redirect,
            RedirectStandardInput = redirect,
            RedirectStandardOutput = redirect,
            RedirectStandardError = redirect
        };
        if (redirect)
        {
            startInfo.StandardInputEncoding = new UTF8Encoding(false);
            startInfo.StandardOutputEncoding = new UTF8Encoding(false);
            startInfo.StandardErrorEncoding = new UTF8Encoding(false);
        }
        // A capability fact for the real upstream host, never a user permission.
        // Old bridge processes do not advertise scoped child authorization.
        startInfo.Environment["AICLI_OPENAI_CHILD_AUTHORIZATION_PROTOCOL"] = "2";
        foreach (var prefixArg in prefix)
            startInfo.ArgumentList.Add(prefixArg);
        foreach (var arg in args)
            startInfo.ArgumentList.Add(arg);
        return new Process { StartInfo = startInfo, EnableRaisingEvents = true };
    }

    internal static void KillProcessTree(Process process)
    {
        try
        {
            if (!process.HasExited)
                process.Kill(entireProcessTree: true);
        }
        catch (InvalidOperationException) { }
        catch (System.ComponentModel.Win32Exception) { }
    }

    internal static async Task CopyBytesAsync(
        Stream source,
        Stream destination,
        CancellationToken cancellationToken,
        bool closeDestinationOnCompletion = false)
    {
        try
        {
            await source.CopyToAsync(destination, 64 * 1024, cancellationToken).ConfigureAwait(false);
            await destination.FlushAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException) { }
        catch (IOException) { }
        catch (ObjectDisposedException) { }
        finally
        {
            if (closeDestinationOnCompletion)
            {
                try { destination.Close(); } catch { }
            }
        }
    }

    private static readonly HashSet<string> ValueOptions = new(StringComparer.Ordinal)
    {
        "-c", "--config", "--enable", "--disable", "--remote", "--remote-auth-token-env",
        "-i", "--image", "-m", "--model", "--local-provider", "-p", "--profile",
        "-s", "--sandbox", "-C", "--cd", "--add-dir", "-a", "--ask-for-approval"
    };

    private static readonly HashSet<string> FlagOptions = new(StringComparer.Ordinal)
    {
        "--strict-config", "--oss", "--approve-for-me", "--dangerously-bypass-approvals-and-sandbox",
        "--dangerously-bypass-hook-trust", "--worktree", "--search", "--no-alt-screen"
    };

    private static bool IsAppServerInvocation(IReadOnlyList<string> args, out bool startupCommand)
    {
        startupCommand = false;
        for (var index = 0; index < args.Count; index++)
        {
            var arg = args[index];
            if (arg == "--") return false;
            if (arg is "--help" or "-h" or "--version" or "-V") return false;

            if (arg.StartsWith("--", StringComparison.Ordinal))
            {
                var equals = arg.IndexOf('=');
                var option = equals >= 0 ? arg[..equals] : arg;
                if (ValueOptions.Contains(option))
                {
                    if (equals >= 0) continue;
                    if (++index >= args.Count) return false;
                    continue;
                }
                if (FlagOptions.Contains(option)) continue;
                return false;
            }

            if (arg.StartsWith('-') && arg.Length > 1)
            {
                if (ValueOptions.Contains(arg))
                {
                    if (++index >= args.Count) return false;
                    continue;
                }
                if (arg.StartsWith("-c", StringComparison.Ordinal) && arg.Length > 2) continue;
                if (arg.StartsWith("-p", StringComparison.Ordinal) && arg.Length > 2) continue;
                return false;
            }

            if (!string.Equals(arg, "app-server", StringComparison.Ordinal)) return false;
            // Startup policy output is a one-shot native command, not a stdio RPC session.
            var hasListen = false;
            for (++index; index < args.Count; index++)
            {
                arg = args[index];
                if (arg == "--") break;
                var equals = arg.IndexOf('=');
                var option = equals >= 0 ? arg[..equals] : arg;
                // Since 26.1201 the desktop reads org policy through a short stdio session
                // (`app-server --startup-oauth ...`); it needs no AICLI models and must finish in 30 s.
                if (option is "--print-startup-config" or "--startup-oauth") { startupCommand = true; return false; }
                if (option == "--listen") hasListen = true;
                if (equals < 0 && (ValueOptions.Contains(option) ||
                    option is "--startup-client-info" or "--listen")) index++;
            }
            startupCommand = !hasListen && !RegisteredPackageEngine.HasPipedInput();
            return !startupCommand;
        }
        return false;
    }

    internal static async Task WriteErrorAsync(string message)
    {
        try
        {
            var bytes = Encoding.UTF8.GetBytes(message + Environment.NewLine);
            await Console.OpenStandardError().WriteAsync(bytes).ConfigureAwait(false);
        }
        catch { }
    }

}

internal static class RegisteredPackageEngine
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int GetPackagesByPackageFamily(string family, ref uint count, IntPtr names, ref uint length, IntPtr buffer);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int GetPackagePathByFullName(string name, ref uint length, StringBuilder? path);
    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern IntPtr GetStdHandle(int handle);
    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern uint GetFileType(IntPtr handle);

    internal static bool HasPipedInput() => !OperatingSystem.IsWindows() || GetFileType(GetStdHandle(-10)) == 3;

    internal static string? Find()
    {
        if (!OperatingSystem.IsWindows()) return null;
        IntPtr names = IntPtr.Zero, buffer = IntPtr.Zero;
        try
        {
            uint count = 0, length = 0;
            const string family = "OpenAI.Codex_2p2nqsd0c76g0";
            if (GetPackagesByPackageFamily(family, ref count, names, ref length, buffer) != 122 || count == 0) return null;
            names = Marshal.AllocHGlobal(checked((int)count * IntPtr.Size));
            buffer = Marshal.AllocHGlobal(checked((int)length * sizeof(char)));
            if (GetPackagesByPackageFamily(family, ref count, names, ref length, buffer) != 0) return null;
            var packages = new List<(Version Version, string Name)>();
            for (var i = 0; i < count; i++)
            {
                var name = Marshal.PtrToStringUni(Marshal.ReadIntPtr(names, i * IntPtr.Size));
                var parts = name?.Split('_');
                if (parts is { Length: >= 2 } && Version.TryParse(parts[1], out var version)) packages.Add((version, name!));
            }
            var latest = packages.OrderByDescending(p => p.Version).FirstOrDefault();
            if (latest.Name is null) return null;
            length = 0;
            if (GetPackagePathByFullName(latest.Name, ref length, null) != 122) return null;
            var path = new StringBuilder(checked((int)length));
            if (GetPackagePathByFullName(latest.Name, ref length, path) != 0) return null;
            var engine = Path.Combine(path.ToString(), "app", "resources", "codex.exe");
            return File.Exists(engine) ? engine : null;
        }
        catch { return null; }
        finally
        {
            if (names != IntPtr.Zero) Marshal.FreeHGlobal(names);
            if (buffer != IntPtr.Zero) Marshal.FreeHGlobal(buffer);
        }
    }
}

internal sealed class DesktopPlan
{
    private DesktopPlan(JsonObject json, string upstreamFileName, IReadOnlyList<string> upstreamPrefixArgs)
    {
        Json = json;
        UpstreamFileName = upstreamFileName;
        UpstreamPrefixArgs = upstreamPrefixArgs;
    }

    public JsonObject Json { get; }
    public string UpstreamFileName { get; }
    public IReadOnlyList<string> UpstreamPrefixArgs { get; }
    public bool FromLastRun { get; private set; }

    private static string ScriptPath => Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "GetDesktopModelPlan.ps1"));

    internal static DesktopPlan ForExecutable(string path) => new(new JsonObject(), path, Array.Empty<string>());

    // Enable always validates this release's exporter. Never use a fixture or an older plan here.
    internal static async Task<JsonObject> PrepareForEnableAsync()
    {
        var started = DateTime.UtcNow;
        var plan = Parse(await ExportPlanAsync(ScriptPath, false).ConfigureAwait(false)).Json;
        if (plan["upstreamModels"] is not JsonArray { Count: > 0 } ||
            (plan["models"] is JsonArray { Count: 0 } && plan["ollamaProfilesEnabled"]?.GetValue<bool>() != false))
            throw new InvalidOperationException("Installed desktop discovery returned an incomplete model list.");
        SaveComplete(plan, started);
        return plan;
    }

    public static async Task<DesktopPlan> LoadAsync(bool upstreamOnly = false)
    {
        var fixture = Environment.GetEnvironmentVariable(Program.PlanFixtureEnvironmentVariable);
        string jsonText;
        if (!string.IsNullOrWhiteSpace(fixture))
        {
            jsonText = await File.ReadAllTextAsync(fixture).ConfigureAwait(false);
            return Parse(jsonText);
        }

        // A fresh plan takes about a minute, minutes after a Desktop update. Start from the
        // last complete one while it still fits and compute the next one in the background.
        if (LoadLastComplete(sameModels: !upstreamOnly, out var newEngine) is { } last &&
            (upstreamOnly || !newEngine || await AdaptToNewEngineAsync(last).ConfigureAwait(false)))
        {
            last.FromLastRun = !upstreamOnly;
            if (!upstreamOnly) Log("Info", $"starts from its last complete launch plan{(newEngine ? " with the engine of the updated Desktop package" : "")}");
            return last;
        }

        try
        {
            var started = DateTime.UtcNow;
            var plan = Parse(await ExportPlanAsync(ScriptPath, upstreamOnly).ConfigureAwait(false));
            if (!upstreamOnly) SaveComplete(plan.Json, started);
            return plan;
        }
        catch (Exception ex)
        {
            // Producing a plan involves the Store package, several engines, PowerShell, file
            // locks and the network. A failure there must not decide whether Desktop opens.
            var fallback = LoadLastComplete(sameModels: false, out _) ??
                (upstreamOnly && RegisteredPackageEngine.Find() is { } engine ? ForExecutable(engine) : null);
            if (fallback is null) throw;
            Log("Warn", $"could not compute a launch plan and uses the last one ({ex.GetType().Name}: {ex.Message})");
            return fallback;
        }
    }

    public static async Task RefreshForNextStartAsync(CancellationToken cancellationToken)
    {
        try
        {
            // Leave the disk and CPU to Desktop while it is still opening.
            await Task.Delay(TimeSpan.FromSeconds(90), cancellationToken).ConfigureAwait(false);
            var started = DateTime.UtcNow;
            SaveComplete(Parse(await ExportPlanAsync(ScriptPath, false, cancellationToken, background: true).ConfigureAwait(false)).Json, started);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { Log("Warn", $"could not compute the launch plan for the next start ({ex.GetType().Name}: {ex.Message})"); }
    }

    // <install root>\releases\<release id>\bridge\; build and test layouts have no install root.
    private static string? InstallRoot =>
        new DirectoryInfo(AppContext.BaseDirectory).Parent?.Parent is { Name: "releases", Parent: { } root } ? root.FullName : null;

    private static string? LastCompletePath => InstallRoot is { } root ? Path.Combine(root, "last-plan.json") : null;

    private static void SaveComplete(JsonObject plan, DateTime startedUtc)
    {
        if (LastCompletePath is not { } path) return;
        try
        {
            // Model configuration edited while the script ran may be missing from its result.
            if (InputFiles(plan).Any(file => file.LastWriteTimeUtc > startedUtc)) return;
            var saved = (JsonObject)plan.DeepClone();
            saved["packageEngine"] = RegisteredPackageEngine.Find();
            saved["engineStamp"] = Stamp([new FileInfo(saved["upstreamFileName"]!.GetValue<string>())]);
            saved["inputStamp"] = InputStamp(saved);
            Write(path, saved);
        }
        catch (Exception ex) { Log("Warn", $"could not keep its launch plan for the next start ({ex.GetType().Name}: {ex.Message})"); }
    }

    private static void Write(string path, JsonObject saved)
    {
        var temporary = $"{path}.{Guid.NewGuid():N}.tmp";
        try
        {
            File.WriteAllText(temporary, saved.ToJsonString());
            File.Move(temporary, path, overwrite: true);
        }
        finally { try { File.Delete(temporary); } catch { } }
    }

    // The plan stays available as a last resort, but the next start computes a new one first.
    public static void RequireFreshNextStart()
    {
        try
        {
            if (LastCompletePath is not { } path || !File.Exists(path)) return;
            var saved = JsonNode.Parse(File.ReadAllText(path))!.AsObject();
            saved["inputStamp"] = null;
            Write(path, saved);
            Log("Warn", "engine did not start or exited before replying; the next start computes a new launch plan");
        }
        catch { }
    }

    // The engine reads model details only while starting. Keep an official list that changed
    // while Desktop was open, so that one restart is enough to use a new model fully.
    public static void SaveOfficialModels(JsonObject runningPlan, JsonArray models)
    {
        try
        {
            if (LastCompletePath is not { } path || !File.Exists(path)) return;
            var saved = JsonNode.Parse(File.ReadAllText(path))!.AsObject();
            // Another engine version may be offered another list; that one was fetched with the plan.
            if (saved["upstreamFileName"]?.GetValue<string>() != runningPlan["upstreamFileName"]?.GetValue<string>()) return;
            saved["upstreamModels"] = models.DeepClone();
            Write(path, saved);
        }
        catch { }
    }

    private static IEnumerable<FileInfo> InputFiles(JsonObject plan) =>
        (plan["inputs"] as JsonArray ?? []).Select(node => node!.GetValue<string>()).SelectMany(path => Directory.Exists(path)
            ? new DirectoryInfo(path).EnumerateFiles("*", SearchOption.AllDirectories).OrderBy(file => file.FullName, StringComparer.Ordinal)
            : Enumerable.Repeat(new FileInfo(path), 1));

    private static string Stamp(IEnumerable<FileInfo> files) =>
        string.Join("|", files.Select(file => $"{file.FullName}:{(file.Exists ? $"{file.Length}:{file.LastWriteTimeUtc.Ticks}" : "missing")}"));

    // Another bridge release may read or write plans differently, so it starts with its own.
    private static string InputStamp(JsonObject plan) => Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(
        Encoding.UTF8.GetBytes(AppContext.BaseDirectory + "|" + Stamp(InputFiles(plan)))));

    private static DesktopPlan? LoadLastComplete(bool sameModels, out bool newEngine)
    {
        newEngine = false;
        try
        {
            if (LastCompletePath is not { } path || !File.Exists(path)) return null;
            var plan = JsonNode.Parse(File.ReadAllText(path))!.AsObject();
            if (sameModels && plan["inputStamp"]?.GetValue<string>() != InputStamp(plan)) return null;
            RemoveDisabledLocalModels(plan);
            var saved = plan["upstreamFileName"]!.GetValue<string>();
            var packaged = RegisteredPackageEngine.Find();
            // After a Desktop update the saved engine may be too old or gone. The engine Desktop
            // ships always matches it, and the startup preflight already runs it.
            newEngine = packaged is not null && (packaged != plan["packageEngine"]?.GetValue<string>() ||
                Stamp([new FileInfo(saved)]) != plan["engineStamp"]?.GetValue<string>());
            if (newEngine)
            {
                plan["upstreamFileName"] = packaged;
                plan["upstreamPrefixArgs"] = new JsonArray();
                plan["catalogVersion"] = null;
            }
            else if (!File.Exists(saved)) return null;
            foreach (var model in plan["models"]!.AsArray())
            {
                if (model?["provider"]?["auth"]?["args"] is not JsonArray args) continue;
                for (var i = 0; i < args.Count; i++)
                {
                    var arg = args[i]?.GetValue<string>();
                    if (newEngine && arg == saved) args[i] = packaged;
                    else if (arg is not null && Path.GetFileName(arg) == "GetDesktopProviderToken.ps1")
                        args[i] = Path.Combine(Path.GetDirectoryName(ScriptPath)!, "GetDesktopProviderToken.ps1");
                }
            }
            return Parse(plan);
        }
        catch { return null; }
    }

    // Recovery may reuse a plan from before Ollama was disabled, even when the
    // normal exporter cannot run. Keep its official and cloud models intact.
    private static void RemoveDisabledLocalModels(JsonObject plan)
    {
        if (plan["inputs"] is not JsonArray inputs || plan["models"] is not JsonArray models ||
            !models.Any(m => m?["kind"]?.GetValue<string>() == "local")) return;
        var settings = inputs.Select(n => n?.GetValue<string>()).FirstOrDefault(path =>
            string.Equals(Path.GetFileName(path), "settings.json", StringComparison.OrdinalIgnoreCase));
        if (!File.Exists(settings)) return;
        try
        {
            var options = new JsonDocumentOptions { AllowTrailingCommas = true, CommentHandling = JsonCommentHandling.Skip };
            if (JsonNode.Parse(File.ReadAllText(settings), documentOptions: options) is not JsonObject current ||
                current["ollamaProfilesEnabled"]?.GetValueKind() != JsonValueKind.False) return;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            // An unreadable settings file may be why we're recovering from a saved plan.
            Log("Warn", "could not read the Ollama setting; keeping the last complete configuration");
            return;
        }
        for (var i = models.Count - 1; i >= 0; i--)
            if (models[i]?["kind"]?.GetValue<string>() == "local") models.RemoveAt(i);
        plan["legacyModels"] = new JsonArray();
        plan["ollamaProfilesEnabled"] = false;
    }

    // Official models often arrive together with a Desktop update. Ask the new engine for its
    // online list (offline, the saved list stays), then whether it can load the merged result.
    private static async Task<bool> AdaptToNewEngineAsync(DesktopPlan plan)
    {
        if (plan.Json["models"] is JsonArray { Count: 0 }) return true;
        try
        {
            using var limit = new CancellationTokenSource(TimeSpan.FromSeconds(30));
            if ((await ReloadCatalogAsync(plan.Json, limit.Token).ConfigureAwait(false))["upstreamModels"] is JsonArray { Count: > 0 } official)
                plan.Json["upstreamModels"] = official.DeepClone();
        }
        catch { }
        try
        {
            using var process = Program.CreateProcess(plan, ["debug", "models", "-c",
                "model_catalog_json=" + JsonSerializer.Serialize(new ModelRouter(plan.Json).StartupCatalogPath)], redirect: true);
            process.StartInfo.Environment["CODEX_HOME"] = plan.Json["codexHome"]!.GetValue<string>();
            return (await CaptureAsync(process, TimeSpan.FromSeconds(30), CancellationToken.None).ConfigureAwait(false)).Contains("\"models\"", StringComparison.Ordinal);
        }
        catch { return false; }
    }

    private static void Log(string level, string message)
    {
        if (InstallRoot is not { } root) return;
        try
        {
            File.AppendAllText(Path.Combine(root, "..", "logs", $"aicli-{DateTime.Now:yyyyMMdd}.log"),
                $"{DateTime.UtcNow:O} [{level}] Codex Desktop bridge {message}{Environment.NewLine}");
        }
        catch { }
    }

    public static async Task<JsonObject> ReloadCatalogAsync(JsonObject startupPlan, CancellationToken cancellationToken)
    {
        var fixture = Environment.GetEnvironmentVariable(Program.PlanFixtureEnvironmentVariable);
        if (!string.IsNullOrWhiteSpace(fixture))
            return Parse(await File.ReadAllTextAsync(fixture, cancellationToken).ConfigureAwait(false)).Json;

        // Reuse the exact engine already selected at startup, never a fresh
        // resolver result (which can pick up an intervening engine update).
        var home = startupPlan["codexHome"]!.GetValue<string>();
        using var process = Program.CreateProcess(startupPlan, ["debug", "models"], redirect: true);
        process.StartInfo.Environment["CODEX_HOME"] = home;
        await CaptureAsync(process, TimeSpan.FromSeconds(30), cancellationToken).ConfigureAwait(false);
        var script = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "GetDesktopModelPlan.ps1"));
        return JsonNode.Parse(await ExportPlanAsync(script, false, cancellationToken, catalogHome: home,
                catalogVersion: startupPlan["catalogVersion"]?.GetValue<string>())
            .ConfigureAwait(false))?.AsObject() ?? throw new InvalidOperationException("No official model catalog was returned.");
    }

    internal static async Task<JsonObject> ResolveModelAsync(string model, string? effort)
    {
        var provider = Environment.GetEnvironmentVariable("AICLI_MODEL_ROUTING_PROVIDER")
            ?? Environment.GetEnvironmentVariable("AICLI_MODEL_ROUTING_PROVIDER", EnvironmentVariableTarget.User);
        if (string.IsNullOrEmpty(provider)) return new JsonObject { ["model"] = model, ["effort"] = effort };
        var script = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "GetDesktopModelPlan.ps1"));
        try
        {
            var selection = JsonNode.Parse(await ExportPlanAsync(script, true, resolveModel: model, effort: effort).ConfigureAwait(false))?.AsObject();
            if (string.IsNullOrWhiteSpace(selection?["model"]?.GetValue<string>()))
                throw new InvalidOperationException("Model resolver returned no selection.");
            return selection;
        }
        catch (TimeoutException)
        {
            throw new RpcException(-32603, "检查模型配置超过 30 秒，本次请求尚未发送。请等电脑空闲后再试。");
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or JsonException or System.ComponentModel.Win32Exception)
        {
            await Program.WriteErrorAsync($"Desktop model routing failed ({ex.GetType().Name}).").ConfigureAwait(false);
            throw new RpcException(-32603, "桌面桥未能读取模型配置，本次请求尚未发送。请让 AI 检查 AICLI 和模型清单后再试。");
        }
    }

    private static async Task<string> ExportPlanAsync(string scriptPath, bool upstreamOnly, CancellationToken cancellationToken = default,
        string? resolveModel = null, string? effort = null, string? catalogHome = null, string? catalogVersion = null, bool background = false)
    {
        if (!File.Exists(scriptPath))
            throw new FileNotFoundException("The desktop launch-plan script is unavailable.");

        using var process = new Process
        {
            StartInfo = new ProcessStartInfo
            {
                FileName = "pwsh",
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
                StandardOutputEncoding = new UTF8Encoding(false),
                StandardErrorEncoding = new UTF8Encoding(false)
            }
        };
        process.StartInfo.ArgumentList.Add("-NoProfile");
        process.StartInfo.ArgumentList.Add("-File");
        process.StartInfo.ArgumentList.Add(scriptPath);
        if (catalogHome is not null)
        {
            process.StartInfo.Environment["CODEX_HOME"] = catalogHome;
            process.StartInfo.ArgumentList.Add("-ReadCatalog");
            if (!string.IsNullOrEmpty(catalogVersion))
            {
                process.StartInfo.ArgumentList.Add("-ExpectedCatalogVersion");
                process.StartInfo.ArgumentList.Add(catalogVersion);
            }
        }
        else if (resolveModel is not null)
        {
            process.StartInfo.ArgumentList.Add("-ResolveModel"); process.StartInfo.ArgumentList.Add(resolveModel);
            if (effort is not null) { process.StartInfo.ArgumentList.Add("-Effort"); process.StartInfo.ArgumentList.Add(effort); }
        }
        else if (upstreamOnly) process.StartInfo.ArgumentList.Add("-UpstreamOnly");

        return await CaptureAsync(process, TimeSpan.FromSeconds(upstreamOnly ? 30 : background ? 900 : 300), cancellationToken, background).ConfigureAwait(false);
    }

    private static async Task<string> CaptureAsync(Process process, TimeSpan timeLimit, CancellationToken cancellationToken, bool background = false)
    {
        if (!process.Start())
            throw new InvalidOperationException("The desktop plan helper did not start.");
        // Children inherit this class, including the engines the helper runs.
        if (background) try { process.PriorityClass = ProcessPriorityClass.BelowNormal; } catch { }

        ChildProcessLifetime lifetime;
        try
        {
            lifetime = ChildProcessLifetime.Attach(process);
        }
        catch
        {
            Program.KillProcessTree(process);
            throw;
        }

        using (lifetime)
        {
            if (process.StartInfo.RedirectStandardInput) process.StandardInput.Close();
            var stdoutTask = process.StandardOutput.ReadToEndAsync();
            var stderrTask = process.StandardError.ReadToEndAsync();
            try
            {
                await process.WaitForExitAsync().WaitAsync(timeLimit, cancellationToken).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is TimeoutException or OperationCanceledException)
            {
                Program.KillProcessTree(process);
                throw;
            }
            lifetime.Dispose();
            var stdout = await stdoutTask.ConfigureAwait(false);
            // PowerShell colors its errors even when they are redirected.
            var stderr = System.Text.RegularExpressions.Regex.Replace(await stderrTask.ConfigureAwait(false), "\x1b\\[[0-9;]*m", "");
            if (process.ExitCode != 0)
                throw new InvalidOperationException("The desktop plan helper failed: " +
                    (stderr.Split('\n').Select(line => line.Trim(' ', '|', '~', '\r')).LastOrDefault(line => line.Length > 0) ?? $"exit code {process.ExitCode}"));
            return stdout;
        }
    }

    private static DesktopPlan Parse(string jsonText)
    {
        JsonObject plan;
        try
        {
            plan = JsonNode.Parse(jsonText) as JsonObject ?? throw new JsonException("The plan must be a JSON object.");
        }
        catch (JsonException)
        {
            throw new InvalidOperationException("The launch-plan script did not return a JSON object.");
        }

        return Parse(plan);
    }

    private static DesktopPlan Parse(JsonObject plan)
    {
        var schemaVersion = plan["schemaVersion"]?.GetValue<int>();
        var codexHome = plan["codexHome"]?.GetValue<string>();
        var executable = plan["upstreamFileName"]?.GetValue<string>();
        if (schemaVersion != 1 || string.IsNullOrWhiteSpace(codexHome) || string.IsNullOrWhiteSpace(executable))
            throw new InvalidOperationException("The launch plan is incomplete or unsupported.");

        var prefixArgs = new List<string>();
        if (plan["upstreamPrefixArgs"] is JsonArray prefix)
        {
            foreach (var arg in prefix)
            {
                if (arg is not JsonValue value || !value.TryGetValue<string>(out var text))
                    throw new InvalidOperationException("The launch plan has an invalid executable prefix.");
                prefixArgs.Add(text);
            }
        }
        else
        {
            throw new InvalidOperationException("The launch plan has no executable prefix list.");
        }

        if (plan["models"] is not JsonArray)
            throw new InvalidOperationException("The launch plan has an invalid model list.");

        return new DesktopPlan(plan, executable, prefixArgs);
    }
}
