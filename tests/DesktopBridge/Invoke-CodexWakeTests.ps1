[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$BridgePath
)

$ErrorActionPreference = 'Stop'
Import-Module Pester -MinimumVersion 5.0

$testContainer = {
    param(
        [string]$BridgePath,
        [string]$FixturePath
    )

    BeforeAll {
        $script:BridgePath = [IO.Path]::GetFullPath($BridgePath)
        $script:FixturePath = [IO.Path]::GetFullPath($FixturePath)
        $script:PythonPath = (Get-Command python -ErrorAction Stop).Source
        $script:Utf8NoBom = [Text.UTF8Encoding]::new($false)
        $script:PeerEnvelope = '<cross-session-message>AI 同伴留言，请只处理钩子递入的内容，无新留言就结束。</cross-session-message>'
        $script:ReportEnvelope = '<task-notification><summary>汇报页有待收答复</summary>机器转交，仅处理钩子交来的新答复，以本人最新指令为准。</task-notification>'

        function New-WakeTestRoot {
            $root = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            return $root
        }

        function Start-WakeBridgeSession {
            param(
                [Parameter(Mandatory)][string]$Root,
                [switch]$EnableReportDelivery
            )

            $codexHome = Join-Path $Root 'codex-home'
            $peerWakeDir = Join-Path $Root 'peer-wake'
            $reportAnswersDir = Join-Path $Root 'report-answers'
            New-Item -ItemType Directory -Path $codexHome -Force | Out-Null
            if ($EnableReportDelivery) {
                New-Item -ItemType Directory -Path $reportAnswersDir -Force | Out-Null
            }

            $pipeName = 'AiCli.CodexWake.Test.' + [Guid]::NewGuid().ToString('N')
            $plan = [ordered]@{
                schemaVersion = 1
                codexHome = $codexHome
                upstreamFileName = $script:PythonPath
                upstreamPrefixArgs = @('-u', $script:FixturePath)
                models = @()
            }
            $planPath = Join-Path $Root 'plan.json'
            [IO.File]::WriteAllText($planPath, ($plan | ConvertTo-Json -Depth 20 -Compress), $script:Utf8NoBom)

            $startInfo = [Diagnostics.ProcessStartInfo]::new()
            $startInfo.FileName = $script:BridgePath
            $startInfo.UseShellExecute = $false
            $startInfo.CreateNoWindow = $true
            $startInfo.RedirectStandardInput = $true
            $startInfo.RedirectStandardOutput = $true
            $startInfo.RedirectStandardError = $true
            $startInfo.StandardInputEncoding = $script:Utf8NoBom
            $startInfo.StandardOutputEncoding = $script:Utf8NoBom
            $startInfo.StandardErrorEncoding = $script:Utf8NoBom
            $startInfo.Environment['AICLI_DESKTOP_PLAN_FILE'] = $planPath
            $startInfo.Environment['AICLI_CODEX_WAKE_PIPE'] = $pipeName
            $startInfo.Environment['PEER_WAKE_DIR'] = $peerWakeDir
            $startInfo.Environment['REPORT_ANSWERS_INDEX_DIR'] = $reportAnswersDir
            $startInfo.Environment['CODEX_HOME'] = $codexHome
            $startInfo.ArgumentList.Add('app-server')
            $startInfo.ArgumentList.Add('--stdio')

            $process = [Diagnostics.Process]::Start($startInfo)
            if ($null -eq $process) { throw 'Desktop bridge did not start.' }

            $session = [pscustomobject]@{
                Process = $process
                PipeName = $pipeName
                PeerWakeDir = $peerWakeDir
                ReportAnswersDir = $reportAnswersDir
                NextId = 1
            }

            # Verify upstream is live and listener has started.
            $null = Invoke-BridgeRpc $session 'ping' @{}
            return $session
        }

        function Stop-WakeBridgeSession {
            param($Session)
            if ($null -eq $Session -or $null -eq $Session.Process) { return }
            try {
                if (-not $Session.Process.HasExited) {
                    $Session.Process.StandardInput.Close()
                    if (-not $Session.Process.WaitForExit(5000)) {
                        $Session.Process.Kill($true)
                        $null = $Session.Process.WaitForExit(5000)
                    }
                }
            }
            catch { }
            $Session.Process.Dispose()
        }

        function Invoke-BridgeRpc {
            param(
                [Parameter(Mandatory)]$Session,
                [Parameter(Mandatory)][string]$Method,
                [hashtable]$Params = @{}
            )
            $id = 'rpc-' + $Session.NextId
            $Session.NextId++
            $payload = [ordered]@{ jsonrpc = '2.0'; id = $id; method = $Method; params = $Params } | ConvertTo-Json -Depth 30 -Compress
            $Session.Process.StandardInput.WriteLine($payload)
            $Session.Process.StandardInput.Flush()

            $deadline = [DateTime]::UtcNow.AddSeconds(10)
            while ([DateTime]::UtcNow -lt $deadline) {
                $remaining = [Math]::Max(100, [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds)
                $line = $Session.Process.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromMilliseconds($remaining)).GetAwaiter().GetResult()
                if ($null -eq $line) { throw 'Bridge stdout closed unexpectedly.' }
                $msg = $line | ConvertFrom-Json -Depth 30
                if ($msg.PSObject.Properties['id'] -and [string]$msg.id -eq $id) {
                    return $msg
                }
            }
            throw "Timed out waiting for RPC reply to $Method"
        }

        function Send-WakePipeRaw {
            param(
                [Parameter(Mandatory)][string]$PipeName,
                [Parameter(Mandatory)][string]$Line,
                [int]$ConnectTimeoutMs = 5000
            )
            $client = [IO.Pipes.NamedPipeClientStream]::new('.', $PipeName, [IO.Pipes.PipeDirection]::InOut, [IO.Pipes.PipeOptions]::Asynchronous)
            try {
                $client.Connect($ConnectTimeoutMs)
                $bytes = $script:Utf8NoBom.GetBytes($Line)
                $client.Write($bytes, 0, $bytes.Length)
                $client.Flush()
                $reader = [IO.StreamReader]::new($client, $script:Utf8NoBom, $false, 1024, $true)
                try {
                    $replyLine = $reader.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(10)).GetAwaiter().GetResult()
                    if ($null -eq $replyLine) { throw 'Wake pipe closed without response.' }
                    return ($replyLine | ConvertFrom-Json -Depth 20)
                }
                finally { $reader.Dispose() }
            }
            finally { $client.Dispose() }
        }

        function Send-WakePipeRequest {
            param(
                [Parameter(Mandatory)][string]$PipeName,
                [Parameter(Mandatory)][hashtable]$Body
            )
            $json = ($Body | ConvertTo-Json -Depth 10 -Compress) + "`n"
            return Send-WakePipeRaw -PipeName $PipeName -Line $json
        }

        function Get-PeerWakeDigest {
            param([Parameter(Mandatory)][string]$ThreadId)
            $bytes = $script:Utf8NoBom.GetBytes('codex:' + $ThreadId.ToLowerInvariant())
            return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
        }

        function Wait-FileExists {
            param([Parameter(Mandatory)][string]$Path, [int]$TimeoutMs = 5000)
            $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
            while ([DateTime]::UtcNow -lt $deadline) {
                if (Test-Path -LiteralPath $Path -PathType Leaf) { return $true }
                Start-Sleep -Milliseconds 20
            }
            return (Test-Path -LiteralPath $Path -PathType Leaf)
        }
    }

    Describe 'Codex desktop bridge unified wake doorbell and stop markers' {
        It 'steers an active turn via bridge_steer with hardcoded whitelist envelopes even when reportDelivery is disabled' {
            $root = New-WakeTestRoot
            $session = Start-WakeBridgeSession -Root $root
            try {
                $threadId = [Guid]::NewGuid().ToString('D')
                $turnId = [Guid]::NewGuid().ToString('D')
                $staleTurnId = [Guid]::NewGuid().ToString('D')
                $null = Invoke-BridgeRpc $session 'test/configure' @{ threadId = $threadId; loaded = $true; status_type = 'active' }
                $null = Invoke-BridgeRpc $session 'test/emit' @{
                    method = 'turn/started'
                    params = @{ threadId = $threadId; turn = @{ id = $turnId; status = 'inProgress' } }
                }

                # Stale turn/completed for a different turnId must not evict activeWakeTurns[threadId].
                $null = Invoke-BridgeRpc $session 'test/emit' @{
                    method = 'turn/completed'
                    params = @{ threadId = $threadId; turn = @{ id = $staleTurnId; status = 'completed' } }
                }

                $peerResp = Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $threadId; kind = 'peer' }
                $peerResp.status | Should -Be 'waking'
                $peerResp.via | Should -Be 'bridge_steer'
                $peerResp.turnId | Should -Be $turnId

                $reportResp = Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $threadId; kind = 'report' }
                $reportResp.status | Should -Be 'waking'
                $reportResp.via | Should -Be 'bridge_steer'
                $reportResp.turnId | Should -Be $turnId

                $hist = (Invoke-BridgeRpc $session 'test/history' @{ clear = $true }).result.history
                $steers = @($hist | Where-Object { $_.method -eq 'turn/steer' })
                $steers.Count | Should -Be 2
                $steers[0].params.expectedTurnId | Should -Be $turnId
                $steers[0].params.input[0].type | Should -Be 'text'
                $steers[0].params.input[0].text | Should -Be $script:PeerEnvelope
                $steers[1].params.expectedTurnId | Should -Be $turnId
                $steers[1].params.input[0].text | Should -Be $script:ReportEnvelope
            }
            finally { Stop-WakeBridgeSession $session }
        }

        It 'atomically falls back from failed turn/steer to bridge_start when thread is idle or systemError' {
            $root = New-WakeTestRoot
            $session = Start-WakeBridgeSession -Root $root
            try {
                $threadIdle = [Guid]::NewGuid().ToString('D')
                $oldTurn = [Guid]::NewGuid().ToString('D')
                $null = Invoke-BridgeRpc $session 'test/configure' @{
                    threadId = $threadIdle
                    loaded = $true
                    status_type = 'idle'
                    steer_fail_once = $true
                }
                $null = Invoke-BridgeRpc $session 'test/emit' @{
                    method = 'turn/started'
                    params = @{ threadId = $threadIdle; turn = @{ id = $oldTurn; status = 'inProgress' } }
                }

                $resp = Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $threadIdle; kind = 'peer' }
                $resp.status | Should -Be 'waking'
                $resp.via | Should -Be 'bridge_start'
                $resp.turnId | Should -Not -BeNullOrEmpty
                $resp.turnId | Should -Not -Be $oldTurn

                $hist = (Invoke-BridgeRpc $session 'test/history' @{ clear = $true }).result.history
                ($hist.method -join ',') | Should -Be 'turn/steer,thread/read,thread/loaded/list,turn/start'
                $startCall = @($hist | Where-Object { $_.method -eq 'turn/start' })[0]
                $startCall.params.threadId | Should -Be $threadIdle
                $startCall.params.input[0].type | Should -Be 'text'
                $startCall.params.input[0].text | Should -Be $script:PeerEnvelope

                # systemError must also be woken via turn/start.
                $threadSysErr = [Guid]::NewGuid().ToString('D')
                $null = Invoke-BridgeRpc $session 'test/configure' @{
                    threadId = $threadSysErr
                    loaded = $true
                    status_type = 'systemError'
                }
                $errResp = Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $threadSysErr; kind = 'report' }
                $errResp.status | Should -Be 'waking'
                $errResp.via | Should -Be 'bridge_start'
                $errResp.turnId | Should -Not -BeNullOrEmpty
            }
            finally { Stop-WakeBridgeSession $session }
        }

        It 'handles active turn transitions during thread/read and returns working+retry when unsteerable' {
            $root = New-WakeTestRoot
            $session = Start-WakeBridgeSession -Root $root
            try {
                # Active turn starts right as thread/read runs -> step 2 retries turn/steer with new turnId.
                $threadSwitch = [Guid]::NewGuid().ToString('D')
                $oldTurn = [Guid]::NewGuid().ToString('D')
                $newTurn = [Guid]::NewGuid().ToString('D')
                $null = Invoke-BridgeRpc $session 'test/configure' @{
                    threadId = $threadSwitch
                    loaded = $true
                    status_type = 'active'
                    steer_fail_once = $true
                    emit_turn_started_on_read = $newTurn
                }
                $null = Invoke-BridgeRpc $session 'test/emit' @{
                    method = 'turn/started'
                    params = @{ threadId = $threadSwitch; turn = @{ id = $oldTurn; status = 'inProgress' } }
                }

                $switchResp = Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $threadSwitch; kind = 'peer' }
                $switchResp.status | Should -Be 'waking'
                $switchResp.via | Should -Be 'bridge_steer'
                $switchResp.turnId | Should -Be $newTurn

                # Working thread with no tracked active turn -> working + retry:true, no turn/start.
                $threadWorking = [Guid]::NewGuid().ToString('D')
                $null = Invoke-BridgeRpc $session 'test/configure' @{
                    threadId = $threadWorking
                    loaded = $true
                    status_type = 'inProgress'
                }
                $null = Invoke-BridgeRpc $session 'test/history' @{ clear = $true }
                $workResp = Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $threadWorking; kind = 'peer' }
                $workResp.status | Should -Be 'working'
                $workResp.retry | Should -BeTrue

                $hist = (Invoke-BridgeRpc $session 'test/history' @{ clear = $true }).result.history
                @($hist | Where-Object { $_.method -eq 'turn/start' }).Count | Should -Be 0
            }
            finally { Stop-WakeBridgeSession $session }
        }

        It 'serializes concurrent doorbells per thread without double turn/start while keeping other threads unblocked' {
            $root = New-WakeTestRoot
            $session = Start-WakeBridgeSession -Root $root
            try {
                $slowThread = [Guid]::NewGuid().ToString('D')
                $fastThread = [Guid]::NewGuid().ToString('D')
                $fastTurn = [Guid]::NewGuid().ToString('D')

                $null = Invoke-BridgeRpc $session 'test/configure' @{
                    threadId = $slowThread
                    loaded = $true
                    status_type = 'idle'
                    start_delay_ms = 250
                }
                $null = Invoke-BridgeRpc $session 'test/configure' @{
                    threadId = $fastThread
                    loaded = $true
                    status_type = 'active'
                }
                $null = Invoke-BridgeRpc $session 'test/emit' @{
                    method = 'turn/started'
                    params = @{ threadId = $fastThread; turn = @{ id = $fastTurn; status = 'inProgress' } }
                }

                $pipeName = $session.PipeName
                $sendScript = {
                    param($Pipe, $Thread)
                    $utf8 = [Text.UTF8Encoding]::new($false)
                    $client = [IO.Pipes.NamedPipeClientStream]::new('.', $Pipe, [IO.Pipes.PipeDirection]::InOut, [IO.Pipes.PipeOptions]::Asynchronous)
                    try {
                        $client.Connect(5000)
                        $sw = [Diagnostics.Stopwatch]::StartNew()
                        $bytes = $utf8.GetBytes((@{ threadId = $Thread; kind = 'peer' } | ConvertTo-Json -Compress) + "`n")
                        $client.Write($bytes, 0, $bytes.Length)
                        $client.Flush()
                        $reader = [IO.StreamReader]::new($client, $utf8, $false, 1024, $true)
                        try {
                            $line = $reader.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(10)).GetAwaiter().GetResult()
                            $sw.Stop()
                            return [pscustomobject]@{ Response = ($line | ConvertFrom-Json); ElapsedMs = $sw.ElapsedMilliseconds }
                        }
                        finally { $reader.Dispose() }
                    }
                    finally { $client.Dispose() }
                }

                $job1 = Start-ThreadJob -ScriptBlock $sendScript -ArgumentList $pipeName, $slowThread
                $job2 = Start-ThreadJob -ScriptBlock $sendScript -ArgumentList $pipeName, $slowThread
                Start-Sleep -Milliseconds 40
                $jobFast = Start-ThreadJob -ScriptBlock $sendScript -ArgumentList $pipeName, $fastThread

                $fastResult = Receive-Job -Job $jobFast -Wait -AutoRemoveJob
                $r1 = Receive-Job -Job $job1 -Wait -AutoRemoveJob
                $r2 = Receive-Job -Job $job2 -Wait -AutoRemoveJob

                $fastResult.Response.status | Should -Be 'waking'
                $fastResult.Response.via | Should -Be 'bridge_steer'
                $fastResult.Response.turnId | Should -Be $fastTurn
                $fastResult.ElapsedMs | Should -BeLessThan 220

                $vias = @($r1.Response.via, $r2.Response.via) | Sort-Object
                ($vias -join ',') | Should -Be 'bridge_start,bridge_steer'
                $r1.Response.turnId | Should -Be $r2.Response.turnId

                $hist = (Invoke-BridgeRpc $session 'test/history' @{ clear = $true }).result.history
                @($hist | Where-Object { $_.method -eq 'turn/start' -and $_.params.threadId -eq $slowThread }).Count | Should -Be 1

                # Counterexample: turn/start succeeds WITHOUT emitting turn/started notification yet.
                # Because activeWakeTurns is populated before releasing the per-thread gate,
                # the second concurrent doorbell immediately steers the new turn instead of
                # double-starting or degrading to working.
                $noNotifThread = [Guid]::NewGuid().ToString('D')
                $null = Invoke-BridgeRpc $session 'test/configure' @{
                    threadId = $noNotifThread
                    loaded = $true
                    status_type = 'idle'
                    start_delay_ms = 150
                    emit_turn_started_on_start = $false
                }
                $jobA = Start-ThreadJob -ScriptBlock $sendScript -ArgumentList $pipeName, $noNotifThread
                $jobB = Start-ThreadJob -ScriptBlock $sendScript -ArgumentList $pipeName, $noNotifThread
                $resA = Receive-Job -Job $jobA -Wait -AutoRemoveJob
                $resB = Receive-Job -Job $jobB -Wait -AutoRemoveJob
                (@($resA.Response.via, $resB.Response.via) | Sort-Object) -join ',' | Should -Be 'bridge_start,bridge_steer'
                $resA.Response.turnId | Should -Be $resB.Response.turnId

                $histNoNotif = (Invoke-BridgeRpc $session 'test/history' @{ clear = $true }).result.history
                @($histNoNotif | Where-Object { $_.method -eq 'turn/start' -and $_.params.threadId -eq $noNotifThread }).Count | Should -Be 1
                @($histNoNotif | Where-Object { $_.method -eq 'turn/steer' -and $_.params.threadId -eq $noNotifThread }).Count | Should -Be 1
                @($histNoNotif | Where-Object { $_.method -eq 'thread/read' -and $_.params.threadId -eq $noNotifThread }).Count | Should -Be 1
            }
            finally { Stop-WakeBridgeSession $session }
        }

        It 'returns not_loaded for unloaded threads and archived for archived/not-found/deleted threads' {
            $root = New-WakeTestRoot
            $session = Start-WakeBridgeSession -Root $root
            try {
                $unloaded = [Guid]::NewGuid().ToString('D')
                $unloadedSimilarName = [Guid]::NewGuid().ToString('D')
                $archivedFlag = [Guid]::NewGuid().ToString('D')
                $archivedPathBackslash = [Guid]::NewGuid().ToString('D')
                $archivedPathSlash = [Guid]::NewGuid().ToString('D')
                $archivedErr = [Guid]::NewGuid().ToString('D')
                $noRolloutErr = [Guid]::NewGuid().ToString('D')
                $notFoundErr = [Guid]::NewGuid().ToString('D')
                $deletedErr = [Guid]::NewGuid().ToString('D')

                $null = Invoke-BridgeRpc $session 'test/configure' @{ threadId = $unloaded; loaded = $false; status_type = 'idle' }
                $null = Invoke-BridgeRpc $session 'test/configure' @{
                    threadId = $unloadedSimilarName
                    loaded = $false
                    archived = $null
                    path = 'E:\Codex\sessions\2026\12\30\rollout-archived_sessions-note.jsonl'
                    status_type = 'idle'
                }
                $null = Invoke-BridgeRpc $session 'test/configure' @{ threadId = $archivedFlag; loaded = $false; archived = $true; status_type = 'idle' }
                $null = Invoke-BridgeRpc $session 'test/configure' @{
                    threadId = $archivedPathBackslash
                    loaded = $false
                    archived = $null
                    path = "E:\Codex\archived_sessions\rollout-$archivedPathBackslash.jsonl"
                    status_type = 'notLoaded'
                }
                $null = Invoke-BridgeRpc $session 'test/configure' @{
                    threadId = $archivedPathSlash
                    loaded = $false
                    archived = $null
                    path = "/codex/ARCHIVED_SESSIONS/rollout-$archivedPathSlash.jsonl"
                    status_type = 'notLoaded'
                }
                $null = Invoke-BridgeRpc $session 'test/configure' @{ threadId = $archivedErr; read_error = @{ code = -32000; message = "session $archivedErr is archived." } }
                $null = Invoke-BridgeRpc $session 'test/configure' @{ threadId = $noRolloutErr; read_error = @{ code = -32600; message = "no rollout found for thread id $noRolloutErr" } }
                $null = Invoke-BridgeRpc $session 'test/configure' @{ threadId = $deletedErr; read_error = @{ code = -32000; message = 'thread was deleted' } }

                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $unloaded; kind = 'peer' }).status | Should -Be 'not_loaded'
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $unloadedSimilarName; kind = 'peer' }).status | Should -Be 'not_loaded'
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $archivedFlag; kind = 'peer' }).status | Should -Be 'archived'
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $archivedPathBackslash; kind = 'peer' }).status | Should -Be 'archived'
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $archivedPathSlash; kind = 'peer' }).status | Should -Be 'archived'
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $archivedErr; kind = 'peer' }).status | Should -Be 'archived'
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $noRolloutErr; kind = 'peer' }).status | Should -Be 'archived'
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $notFoundErr; kind = 'peer' }).status | Should -Be 'archived'
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $deletedErr; kind = 'peer' }).status | Should -Be 'archived'

                $hist = (Invoke-BridgeRpc $session 'test/history' @{ clear = $true }).result.history
                @($hist | Where-Object { $_.method -eq 'turn/start' }).Count | Should -Be 0
            }
            finally { Stop-WakeBridgeSession $session }
        }

        It 'rejects malformed, oversized, non-canonical, unknown-kind, and extra-payload requests with invalid_request' {
            $root = New-WakeTestRoot
            $session = Start-WakeBridgeSession -Root $root
            try {
                $validId = [Guid]::NewGuid().ToString('D')
                $upperId = $validId.ToUpperInvariant()
                $null = Invoke-BridgeRpc $session 'test/configure' @{ threadId = $validId; loaded = $true; status_type = 'idle' }

                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = 'not-a-guid'; kind = 'peer' }).status | Should -Be 'invalid_request'
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $upperId; kind = 'peer' }).status | Should -Be 'invalid_request'
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $validId; kind = 'arbitrary' }).status | Should -Be 'invalid_request'
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $validId; kind = 'peer'; text = 'injected payload' }).status | Should -Be 'invalid_request'
                (Send-WakePipeRaw -PipeName $session.PipeName -Line "{bad json`n").status | Should -Be 'invalid_request'
                $dupKeyLine = '{"threadId":"' + $validId + '","threadId":"' + $validId + '","kind":"peer"}' + "`n"
                (Send-WakePipeRaw -PipeName $session.PipeName -Line $dupKeyLine).status | Should -Be 'invalid_request'
                $oversized = ('{"threadId":"' + $validId + '","kind":"peer","pad":"' + ('x' * 520) + '"}' + "`n")
                (Send-WakePipeRaw -PipeName $session.PipeName -Line $oversized).status | Should -Be 'invalid_request'

                $hist = (Invoke-BridgeRpc $session 'test/history' @{ clear = $true }).result.history
                $hist.Count | Should -Be 0
            }
            finally { Stop-WakeBridgeSession $session }
        }

        It 'classifies quota exhaustion errors as quota_exhausted and other turn/start failures as unavailable' {
            $root = New-WakeTestRoot
            $session = Start-WakeBridgeSession -Root $root
            try {
                $cases = @(
                    @{ Error = @{ code = -32000; message = 'Too many requests'; data = @{ codexErrorInfo = 'usageLimitExceeded' } }; Expected = 'quota_exhausted' }
                    @{ Error = @{ code = -32000; message = 'Limit hit'; data = @{ codexErrorInfo = 'usage_limit_exceeded' } }; Expected = 'quota_exhausted' }
                    @{ Error = @{ code = -32000; message = 'Stopped by budget'; data = @{ reason = 'budget_limited' } }; Expected = 'quota_exhausted' }
                    @{ Error = @{ code = -32000; message = 'Workspace usage limit reached' }; Expected = 'quota_exhausted' }
                    @{ Error = @{ code = -32000; message = 'Monthly quota exceeded' }; Expected = 'quota_exhausted' }
                    @{ Error = @{ code = -32603; message = 'upstream backend crashed' }; Expected = 'unavailable' }
                )

                foreach ($case in $cases) {
                    $tid = [Guid]::NewGuid().ToString('D')
                    $null = Invoke-BridgeRpc $session 'test/configure' @{
                        threadId = $tid
                        loaded = $true
                        status_type = 'idle'
                        start_error = $case.Error
                    }
                    $resp = Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $tid; kind = 'peer' }
                    $resp.status | Should -Be $case.Expected
                    $resp.error | Should -Not -BeNullOrEmpty
                }
            }
            finally { Stop-WakeBridgeSession $session }
        }

        It 'writes atomic stop-markers and triggers registered external stop_files on interrupt, archive, delete, interrupted completion, and thread/closed' {
            $root = New-WakeTestRoot
            $session = Start-WakeBridgeSession -Root $root
            try {
                $tInterrupt = [Guid]::NewGuid().ToString('D')
                $digestInterrupt = Get-PeerWakeDigest $tInterrupt
                $stopRegDir = Join-Path $session.PeerWakeDir ("stop-files\$digestInterrupt")
                New-Item -ItemType Directory -Path $stopRegDir -Force | Out-Null

                $stopTarget1 = Join-Path $root 'watchers\nested\watcher1.stop'
                $stopTarget2 = Join-Path $root 'watchers\watcher2.stop'
                [IO.File]::WriteAllText((Join-Path $stopRegDir '01-valid.json'), (@{ stop_file = $stopTarget1 } | ConvertTo-Json -Compress), $script:Utf8NoBom)
                [IO.File]::WriteAllText((Join-Path $stopRegDir '02-corrupt.json'), '{broken json', $script:Utf8NoBom)
                [IO.File]::WriteAllText((Join-Path $stopRegDir '03-valid.json'), (@{ stop_file = $stopTarget2 } | ConvertTo-Json -Compress), $script:Utf8NoBom)

                $null = Invoke-BridgeRpc $session 'turn/interrupt' @{ threadId = $tInterrupt; turnId = [Guid]::NewGuid().ToString('D') }

                $markerPath = Join-Path $session.PeerWakeDir ("stop-markers\$digestInterrupt.json")
                Wait-FileExists $markerPath | Should -BeTrue
                Wait-FileExists $stopTarget1 | Should -BeTrue
                Wait-FileExists $stopTarget2 | Should -BeTrue

                $markerBytes = [IO.File]::ReadAllBytes($markerPath)
                ($markerBytes.Length -ge 3 -and $markerBytes[0] -eq 0xEF -and $markerBytes[1] -eq 0xBB -and $markerBytes[2] -eq 0xBF) | Should -BeFalse
                $marker = ([Text.Encoding]::UTF8.GetString($markerBytes)) | ConvertFrom-Json
                $marker.thread_id | Should -Be $tInterrupt
                $marker.reason | Should -Be 'turn_interrupt'
                ([double]$marker.stopped_at) | Should -BeGreaterThan 1700000000
                ([double]$marker.expires - [double]$marker.stopped_at) | Should -BeGreaterOrEqual 86399.9
                ([double]$marker.expires - [double]$marker.stopped_at) | Should -BeLessOrEqual 86400.1
                [IO.File]::ReadAllText($stopTarget1, $script:Utf8NoBom) | Should -Be "stopped`n"
                [IO.File]::ReadAllText($stopTarget2, $script:Utf8NoBom) | Should -Be "stopped`n"
                @(Get-ChildItem -LiteralPath (Join-Path $session.PeerWakeDir 'stop-markers') -Filter '*.tmp').Count | Should -Be 0

                # thread/archive
                $tArchive = [Guid]::NewGuid().ToString('D')
                $archiveMarker = Join-Path $session.PeerWakeDir ("stop-markers\$(Get-PeerWakeDigest $tArchive).json")
                $null = Invoke-BridgeRpc $session 'thread/archive' @{ threadId = $tArchive }
                Wait-FileExists $archiveMarker | Should -BeTrue
                (Get-Content -LiteralPath $archiveMarker -Raw | ConvertFrom-Json).reason | Should -Be 'thread_archive'

                # thread/delete
                $tDelete = [Guid]::NewGuid().ToString('D')
                $deleteMarker = Join-Path $session.PeerWakeDir ("stop-markers\$(Get-PeerWakeDigest $tDelete).json")
                $null = Invoke-BridgeRpc $session 'thread/delete' @{ threadId = $tDelete }
                Wait-FileExists $deleteMarker | Should -BeTrue
                (Get-Content -LiteralPath $deleteMarker -Raw | ConvertFrom-Json).reason | Should -Be 'thread_delete'

                # turn/completed with status == interrupted
                $tInterrupted = [Guid]::NewGuid().ToString('D')
                $interruptedTurn = [Guid]::NewGuid().ToString('D')
                $interruptedMarker = Join-Path $session.PeerWakeDir ("stop-markers\$(Get-PeerWakeDigest $tInterrupted).json")
                $null = Invoke-BridgeRpc $session 'test/emit' @{
                    method = 'turn/started'
                    params = @{ threadId = $tInterrupted; turn = @{ id = $interruptedTurn; status = 'inProgress' } }
                }
                $null = Invoke-BridgeRpc $session 'test/emit' @{
                    method = 'turn/completed'
                    params = @{ threadId = $tInterrupted; turn = @{ id = $interruptedTurn; status = 'interrupted' } }
                }
                Wait-FileExists $interruptedMarker | Should -BeTrue
                (Get-Content -LiteralPath $interruptedMarker -Raw | ConvertFrom-Json).reason | Should -Be 'turn_interrupted'

                # thread/closed unconditionally clears activeWakeTurns and writes stop marker.
                $tClosed = [Guid]::NewGuid().ToString('D')
                $closedTurn = [Guid]::NewGuid().ToString('D')
                $closedMarker = Join-Path $session.PeerWakeDir ("stop-markers\$(Get-PeerWakeDigest $tClosed).json")
                $null = Invoke-BridgeRpc $session 'test/configure' @{ threadId = $tClosed; loaded = $false; status_type = 'idle' }
                $null = Invoke-BridgeRpc $session 'test/emit' @{
                    method = 'turn/started'
                    params = @{ threadId = $tClosed; turn = @{ id = $closedTurn; status = 'inProgress' } }
                }
                $null = Invoke-BridgeRpc $session 'test/emit' @{
                    method = 'thread/closed'
                    params = @{ threadId = $tClosed }
                }
                Wait-FileExists $closedMarker | Should -BeTrue
                (Get-Content -LiteralPath $closedMarker -Raw | ConvertFrom-Json).reason | Should -Be 'thread_closed'
                # Because activeWakeTurns was cleared, waking the closed thread does not steer stale turnId.
                $null = Invoke-BridgeRpc $session 'test/history' @{ clear = $true }
                (Send-WakePipeRequest -PipeName $session.PipeName -Body @{ threadId = $tClosed; kind = 'peer' }).status | Should -Be 'not_loaded'
                $hist = (Invoke-BridgeRpc $session 'test/history' @{ clear = $true }).result.history
                @($hist | Where-Object { $_.method -eq 'turn/steer' }).Count | Should -Be 0
            }
            finally { Stop-WakeBridgeSession $session }
        }

        It 'preserves existing AiCli.ReportWake.<threadId> pipe behavior without regression' {
            $root = New-WakeTestRoot
            $session = Start-WakeBridgeSession -Root $root -EnableReportDelivery
            try {
                $threadId = [Guid]::NewGuid().ToString('D')
                $turnId = [Guid]::NewGuid().ToString('D')
                $null = Invoke-BridgeRpc $session 'test/configure' @{ threadId = $threadId; loaded = $true; status_type = 'active' }
                $null = Invoke-BridgeRpc $session 'test/emit' @{
                    method = 'turn/started'
                    params = @{ threadId = $threadId; turn = @{ id = $turnId; status = 'inProgress' } }
                }

                $reportPipe = [IO.Pipes.NamedPipeClientStream]::new('.', "AiCli.ReportWake.$threadId", [IO.Pipes.PipeDirection]::In)
                try {
                    $reportPipe.Connect(5000)
                    $byte = $reportPipe.ReadByte()
                    [char]$byte | Should -Be '1'
                }
                finally { $reportPipe.Dispose() }

                $hist = (Invoke-BridgeRpc $session 'test/history' @{ clear = $true }).result.history
                $steers = @($hist | Where-Object { $_.method -eq 'turn/steer' })
                $steers.Count | Should -Be 1
                $steers[0].params.expectedTurnId | Should -Be $turnId
                $steers[0].params.input[0].text | Should -Be $script:ReportEnvelope
            }
            finally { Stop-WakeBridgeSession $session }
        }

        It 'interoperates cleanly with Python raw named-pipe client, matches Python SHA256 digest, and enforces 2s read timeout' {
            $root = New-WakeTestRoot
            $session = Start-WakeBridgeSession -Root $root
            try {
                $threadId = [Guid]::NewGuid().ToString('D')
                $turnId = [Guid]::NewGuid().ToString('D')
                $null = Invoke-BridgeRpc $session 'test/configure' @{ threadId = $threadId; loaded = $true; status_type = 'active' }
                $null = Invoke-BridgeRpc $session 'test/emit' @{
                    method = 'turn/started'
                    params = @{ threadId = $threadId; turn = @{ id = $turnId; status = 'inProgress' } }
                }

                $pyCode = @'
import hashlib, json, sys
pipe_name, thread_id = sys.argv[1], sys.argv[2]
with open(r'\\.\pipe\\' + pipe_name, 'r+b', buffering=0) as f:
    f.write((json.dumps({'threadId': thread_id, 'kind': 'peer'}) + '\n').encode('utf-8'))
    resp = json.loads(f.readline().decode('utf-8'))
digest = hashlib.sha256(f'codex:{thread_id.lower()}'.encode('utf-8')).hexdigest()
print(json.dumps({'resp': resp, 'digest': digest}))
'@
                $pyOut = & $script:PythonPath -c $pyCode $session.PipeName $threadId
                $LASTEXITCODE | Should -Be 0
                $pyData = $pyOut | ConvertFrom-Json
                $pyData.resp.status | Should -Be 'waking'
                $pyData.resp.via | Should -Be 'bridge_steer'
                $pyData.resp.turnId | Should -Be $turnId

                $null = Invoke-BridgeRpc $session 'turn/interrupt' @{ threadId = $threadId; turnId = $turnId }
                $expectedMarker = Join-Path $session.PeerWakeDir ("stop-markers\$($pyData.digest).json")
                Wait-FileExists $expectedMarker | Should -BeTrue

                # Partial line without newline must hit the 2s read timeout and return invalid_request.
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $timeoutResp = Send-WakePipeRaw -PipeName $session.PipeName -Line '{"threadId":"incomplete'
                $sw.Stop()
                $timeoutResp.status | Should -Be 'invalid_request'
                $sw.ElapsedMilliseconds | Should -BeGreaterOrEqual 1500
                $sw.ElapsedMilliseconds | Should -BeLessThan 5000
            }
            finally { Stop-WakeBridgeSession $session }
        }
    }
}

$container = New-PesterContainer -ScriptBlock $testContainer -Data @{
    BridgePath = [IO.Path]::GetFullPath($BridgePath)
    FixturePath = Join-Path $PSScriptRoot 'transport-fixtures/codex_wake_fake.py'
}
Invoke-Pester -Container $container -CI
