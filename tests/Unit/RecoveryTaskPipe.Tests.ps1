#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

Describe 'Background recovery task handoff' {
    BeforeAll {
        $moduleRoot = (Resolve-Path "$PSScriptRoot/../../src/AiCliProfileManager").Path
        Import-Module "$moduleRoot/AiCliProfileManager.psd1" -Force
        $controller = Join-Path $moduleRoot 'Support/RecoverableRunController.ps1'
        $fixture = Join-Path $TestDrive 'receiver.psm1'
        Set-Content -LiteralPath $fixture -Value @'
function Invoke-AiCliRecoverableRun {
    param($RunId, $InitialTaskText)
    $bytes = [Text.Encoding]::UTF8.GetBytes([string]$InitialTaskText)
    $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    [IO.File]::WriteAllText("$PSScriptRoot/$RunId.received", $digest)
    @{ status = 'completed' }
}
'@
        Set-Content -LiteralPath "$TestDrive/peer.ps1" -Value @'
param($ModuleManifest, $RunId, $TaskPipeName)
if ($ModuleManifest -eq 'stall') { Start-Sleep -Seconds 4 }
$pipe = [IO.Pipes.NamedPipeClientStream]::new('.', $TaskPipeName, 'InOut')
$pipe.Connect(5000)
[IO.File]::WriteAllText("$PSScriptRoot/$RunId.pid", [string]$PID)
if ($ModuleManifest -eq 'stall') { Start-Sleep -Seconds 25 }
else { [void]$pipe.ReadByte() }
$pipe.Dispose()
'@
    }

    It 'handles <Mode> through run start --background' -ForEach @(
        @{ Mode='stall' }, @{ Mode='disconnect' }, @{ Mode='complete' }, @{ Mode='launch-error' }
    ) {
        InModuleScope AiCliProfileManager -Parameters @{ Work=$TestDrive; Mode=$Mode; Fixture=$fixture } {
            $script:AiCliDataRootOverride = Join-Path $Work 'data'
            $original = ${function:New-AiCliRecoverableControllerStartInfo}
            Mock Get-AiCliResolvedProfile { @{engine='codex'} }
            Mock Build-AiCliLaunchPlan {
                @{ engine='codex'; model='future'; profileFingerprint=('a'*64); modelProvider='fixture' }
            }
            Mock New-AiCliRecoverableControllerStartInfo {
                if ($Mode -eq 'launch-error') { throw 'Fixture could not launch.' }
                if ($Mode -eq 'complete') { $ModuleManifest = $Fixture }
                else { $ControllerScript = "$Work/peer.ps1"; $ModuleManifest = $Mode }
                & $original -ControllerScript $ControllerScript -ModuleManifest $ModuleManifest `
                    -RunId $RunId -TaskPipeName $TaskPipeName
                # Exclude profile lookup and initial ledger creation from the pipe deadline.
                $watch.Restart()
            }
            $text = ("长中文任务🧪`r`n" * 65536) + '最后一行'
            $old = [Console]::Out
            $writer = [IO.StringWriter]::new()
            try {
                [Console]::SetOut($writer)
                $watch = [Diagnostics.Stopwatch]::new()
                $code = Invoke-AiCliRunCommand -Tokens @(
                    'start','future','--stdin','--json','--background','--project',$Work
                ) -StdInText $text
                $watch.Stop()
                [Console]::SetOut($old)
                $json = $writer.ToString() | ConvertFrom-Json
                $id = $json.run.recoveryRunId
                $id | Should -Match '^[a-f0-9]{32}$'
                $json.recovery.runId | Should -BeExactly $id
                $root = Get-AiCliRecoverableRunRoot $id
                $lock = Enter-AiCliFileLock -TargetPath "$root\controller-spawn.guard" -TimeoutMs 100
                Exit-AiCliFileLock $lock
                Should -Invoke New-AiCliRecoverableControllerStartInfo -Exactly -Times 1
                if ($Mode -eq 'complete') {
                    $code | Should -Be 0
                    $child = Get-Process -Id $json.recovery.controllerPid -ErrorAction SilentlyContinue
                    if ($child) { $child.WaitForExit(5000) | Should -BeTrue }
                    [IO.File]::ReadAllText("$Work/$id.received") | Should -Be (Get-AiCliRecoveryHash $text)
                    return
                }
                $code | Should -Be (Get-AiCliExitCode Unavailable)
                $json.run.timedOut | Should -Be ($Mode -eq 'stall') -Because $json.error.summary
                if ($Mode -eq 'launch-error') {
                    $json.error.category | Should -BeExactly 'controller_start_failed'
                    return
                }
                $reason = if ($Mode -eq 'stall') {
                    $watch.Elapsed.TotalSeconds | Should -BeGreaterOrEqual 9
                    $watch.Elapsed.TotalSeconds | Should -BeLessThan 14
                    'controller_task_transport_timeout'
                } else { 'controller_task_transport_failed' }
                $json.error.category | Should -BeExactly $reason
                $json.recovery.cleanupConfirmed | Should -BeTrue
                $childId = [int][IO.File]::ReadAllText("$Work/$id.pid")
                Get-Process -Id $childId -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
                $status = Get-AiCliRecoverableRunStatus $id
                $status.status | Should -BeExactly 'failed_closed'
                $status.resumeReason | Should -BeExactly $reason
                $status.attempts | Should -Be 0
                (Invoke-AiCliRecoverableRun $id).status | Should -BeExactly 'failed_closed'
                (Get-AiCliRecoverableJournal $id).kind | Should -Not -Contain 'controller.spawned'
            } finally {
                [Console]::SetOut($old)
                $writer.Dispose()
                $script:AiCliDataRootOverride = $null
            }
        }
    }

    It 'runs only confirmed tasks or a pipe-free resume (case <Mode>)' -ForEach @(
        @{ Mode='partial' }, @{ Mode='unconfirmed' }, @{ Mode='resume' }
    ) {
        InModuleScope AiCliProfileManager -Parameters @{
            Work=$TestDrive; Controller=$controller; Fixture=$fixture; Mode=$Mode
        } {
            $id = [guid]::NewGuid().ToString('N')
            $name = ''
            $server = $null
            if ($Mode -ne 'resume') {
                $name = "aicli-recovery-$id"
                $server = [IO.Pipes.NamedPipeServerStream]::new($name, 'InOut', 1, 'Byte', 'Asynchronous')
            }
            $info = New-AiCliRecoverableControllerStartInfo $Controller $Fixture $id $name
            $child = [Diagnostics.Process]::Start($info)
            try {
                if ($server) {
                    $server.WaitForConnectionAsync().Wait(10000) | Should -BeTrue
                    $part = [Text.Encoding]::UTF8.GetBytes('仅发送开头')
                    $size = $part.Length + [int]($Mode -eq 'partial')
                    $server.Write([BitConverter]::GetBytes($size), 0, 4)
                    $server.Write($part, 0, $part.Length)
                    if ($Mode -eq 'unconfirmed') {
                        $ack = [byte[]]::new(1)
                        $server.ReadAsync($ack, 0, 1).Wait(5000) | Should -BeTrue
                        $ack[0] | Should -Be 1
                    }
                    $server.Dispose()
                }
                $child.WaitForExit(10000) | Should -BeTrue
                ($child.ExitCode -eq 0) | Should -Be ($Mode -eq 'resume')
                (Test-Path "$Work/$id.received") | Should -Be ($Mode -eq 'resume')
            } finally {
                if ($server) { $server.Dispose() }
                if (-not $child.HasExited) { $child.Kill() }
                $child.Dispose()
            }
        }
    }
}
