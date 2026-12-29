Describe 'Parallel doctor dependencies' {
    BeforeAll {
        Get-Module AiCliProfileManager -All | Remove-Module -Force
        Import-Module "$PSScriptRoot/../../src/AiCliProfileManager/AiCliProfileManager.psd1" -Force
    }
    It 'starts both CLIs before waiting, prints in check order and isolates a failed version' {
        InModuleScope AiCliProfileManager -Parameters @{ Root=$TestDrive } {
            param($Root)
            Mock Test-AiCliOllamaProfilesEnabled { $false }
            Mock Get-AiCliClaudeConflictSettingsHints { @() }
            Mock Resolve-AiCliInterpreterExecutable { throw 'unsupported fixture' }
            Mock Resolve-AiCliLaunchExecutable {
                [pscustomobject]@{ FileName=$env:ComSpec; Kind='cmd-shim'; PrefixArgs=@('/d','/c',"$Root/$Name.cmd") }
            }
            Mock Write-AiCliJson { param($Object) $script:doctorResult=$Object }
            # A serial invocation cannot pass the rendezvous, even with a warm machine.
            [IO.File]::WriteAllLines("$Root/codex.cmd",@(
                '@echo off', 'for /l %%i in (1,1,10) do (',
                '  if exist "%~dp0ready" goto ready', '  ping.exe -n 2 127.0.0.1 >nul',
                ')', 'exit /b 1', ':ready', 'echo codex-cli 1.2.3'
            ))
            [IO.File]::WriteAllLines("$Root/claude.cmd",@('@echo off','echo ok>"%~dp0ready"','echo claude 4.5.6'))
            $null = Invoke-AiCliDoctor -Json
            $ids = @($script:doctorResult.checks.id | Where-Object { $_ -like 'dep.*' })
            ($ids -join ',') | Should -Be 'dep.codex,dep.codex.version,dep.claude,dep.claude.version,dep.ollama,dep.interpreter'
            ($script:doctorResult.checks | Where-Object id -eq dep.interpreter).status | Should -Be '可用但有限制'
            [IO.File]::WriteAllLines("$Root/claude.cmd",@('@echo off','exit /b 7'))
            $null = Invoke-AiCliDoctor -Json
            ($script:doctorResult.checks | Where-Object id -eq dep.claude).status | Should -Be '可用但有限制'
            ($script:doctorResult.checks | Where-Object id -eq dep.codex.version).summary | Should -Be 'codex-cli 1.2.3'
            $script:doctorResult.checks.id | Should -Not -Contain dep.claude.version
        }
    }
    It 'terminates a stalled probe without losing another version' {
        InModuleScope AiCliProfileManager -Parameters @{ Root=$TestDrive } {
            param($Root)
            Mock Resolve-AiCliInterpreterExecutable { $null }
            Mock Resolve-AiCliLaunchExecutable {
                [pscustomobject]@{ FileName=$env:ComSpec; Kind='cmd-shim'; PrefixArgs=@('/d','/c',"$Root/$Name.cmd") }
            }
            [IO.File]::WriteAllLines("$Root/codex.cmd",@('@echo off','ping.exe -n 30 127.0.0.1 >nul','echo too-late'))
            [IO.File]::WriteAllLines("$Root/claude.cmd",@('@echo off','echo claude 1.2.3'))
            $deps = Get-AiCliDoctorDependencies -TimeoutMs 5000
            $deps['codex'] | Should -BeNullOrEmpty
            $deps.claude.Version | Should -Be 'claude 1.2.3'
        }
    }
}
