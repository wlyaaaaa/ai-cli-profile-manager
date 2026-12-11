using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json.Nodes;
using Microsoft.Win32.SafeHandles;

internal sealed partial class RpcTransport
{
    private const string ApprovalNoticeSource = "AICLI_DESKTOP_APPROVAL_NOTICES";
    private const string DefaultTurnEventsPath = @"E:\Data\RemoteComputerMCP\state\cockpit-dispatch-events.jsonl";
    private readonly Dictionary<(string Thread, string Request), (string Id, string Turn)> ownerApprovals = new();
    private string? approvalEventsPath;
    private Task approvalWrites = Task.CompletedTask;

    private static bool CanRecordOwnerApprovals(string path)
    {
        if (!Path.IsPathFullyQualified(path)) return false;
        using var handle = OpenApprovalEvents(path, 4, 7, IntPtr.Zero, 3, 0x80, IntPtr.Zero);
        return !handle.IsInvalid;
    }

    private void ObserveOwnerApproval(JsonObject message)
    {
        if (approvalEventsPath is null || !TryGetString(message["method"], out var method) ||
            message["params"] is not JsonObject args || !TryGetString(args["threadId"], out var thread) ||
            !CanonicalGuid(thread)) return;

        if (method == "serverRequest/resolved" && TryGetIdKey(args["requestId"], out var resolved))
            CloseOwnerApproval((thread, resolved));
        else if (method == "thread/closed" || method == "turn/completed")
        {
            foreach (var (key, approval) in ownerApprovals.ToArray())
                if (key.Thread == thread && (method == "thread/closed" ||
                    args["turn"] is JsonObject turn && TryGetString(turn["id"], out var id) && approval.Turn == id))
                    CloseOwnerApproval(key);
        }
        else if (TryGetIdKey(message["id"], out var request) && IsOwnerApproval(method, args))
        {
            var turn = TryGetString(args["turnId"], out var turnId) && CanonicalGuid(turnId) ? turnId : "";
            var id = Guid.NewGuid().ToString("N");
            if (ownerApprovals.TryAdd((thread, request), (id, turn)))
                QueueOwnerApproval(thread, id, turn, "wait");
        }
    }

    private static bool IsOwnerApproval(string method, JsonObject args) =>
        method is "item/commandExecution/requestApproval" or "item/fileChange/requestApproval" or
            "item/permissions/requestApproval" ||
        method == "mcpServer/elicitation/request" && args["serverName"]?.ToString() == "codex_app" &&
        args["mode"]?.ToString() == "form" && args["_meta"] is JsonObject meta &&
        meta["codex_approval_kind"]?.ToString() == "mcp_tool_call" &&
        TryGetString(meta["tool_name"], out var tool) && !string.IsNullOrWhiteSpace(tool);

    private void CloseOwnerApproval((string Thread, string Request) key)
    {
        if (ownerApprovals.Remove(key, out var approval))
            QueueOwnerApproval(key.Thread, approval.Id, approval.Turn, "reply");
    }

    private void QueueOwnerApproval(string thread, string id, string turn, string action)
    {
        var row = new JsonObject
        {
            ["event"] = "codex_native_approval", ["action"] = action, ["session_id"] = $"codex:{thread}",
            ["turn_id"] = turn, ["question_id"] = id, ["job_id"] = $"ai-turn:native-approval:{action}:{id}",
            ["finished_at"] = DateTimeOffset.UtcNow.ToString("O"), ["bridge_pid"] = Environment.ProcessId,
            ["bridge_started_at"] = approvalBridgeStartedAt
        };
        approvalWrites = approvalWrites.ContinueWith(_ => AppendOwnerApproval(row), TaskScheduler.Default);
    }

    private string? approvalBridgeStartedAt;

    private void AppendOwnerApproval(JsonObject row)
    {
        // The shared JSONL file has multiple writers. FILE_APPEND_DATA makes each WriteFile append indivisible.
        using var handle = OpenApprovalEvents(approvalEventsPath!, 4, 7, IntPtr.Zero, 3, 0x80, IntPtr.Zero);
        byte[] bytes = Encoding.UTF8.GetBytes("\n" + row.ToJsonString() + "\n");
        if (handle.IsInvalid || !WriteFile(handle, bytes, bytes.Length, out int written, IntPtr.Zero) || written != bytes.Length)
            Console.Error.WriteLine("Desktop bridge could not record an approval notification event.");
    }

    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern SafeFileHandle OpenApprovalEvents(string path, uint access, uint share, IntPtr security,
        uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern bool WriteFile(SafeFileHandle handle, byte[] bytes, int length, out int written, IntPtr overlapped);
}
