#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ModuleManifest,
    [Parameter(Mandatory)][string]$RunId,
    [string]$TaskPipeName = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$taskText = $null
if (-not [string]::IsNullOrWhiteSpace($TaskPipeName)) {
    if ($TaskPipeName -notmatch '\Aaicli-recovery-[a-f0-9]{32}\z') {
        throw 'Recoverable controller task pipe name is invalid.'
    }
    $pipe = [IO.Pipes.NamedPipeClientStream]::new(
        '.',
        $TaskPipeName,
        [IO.Pipes.PipeDirection]::InOut,
        [IO.Pipes.PipeOptions]::Asynchronous
    )
    try {
        $pipe.Connect(10000)
        $reader = [IO.BinaryReader]::new($pipe)
        try {
            $length = $reader.ReadInt32()
            if ($length -le 0) { throw 'Invalid controller task length.' }
            $bytes = $reader.ReadBytes($length)
            if ($bytes.Length -ne $length) { throw 'Incomplete controller task.' }
            $taskText = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
            $bytes = $null
            # The sender must still accept the handoff after the full read.
            $pipe.WriteByte(1)
            if ($reader.ReadByte() -ne 1) { throw 'Controller task was not confirmed.' }
        } finally { $reader.Dispose() }
    } finally {
        $pipe.Dispose()
    }
}

$module = Import-Module -Name $ModuleManifest -Force -PassThru -ErrorAction Stop
$result = & $module {
    param($BoundRunId, $BoundTaskText)
    Invoke-AiCliRecoverableRun -RunId $BoundRunId `
        -InitialTaskText $BoundTaskText
} $RunId $taskText

if ($result.status -eq 'completed') { exit 0 }
if ($result.status -in @(
    'running','interrupted','quota_paused','reconciliation_pending',
    'abort_requested'
)) { exit 75 }
exit 5
