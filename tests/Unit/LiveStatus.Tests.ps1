Describe 'Live project verification projection' {
    BeforeAll {
        $script:repo = (Resolve-Path "$PSScriptRoot/../..").Path
        Get-Module AiCliProfileManager -All | Remove-Module -Force
        Import-Module "$script:repo/src/AiCliProfileManager/AiCliProfileManager.psd1" -Force
    }
    It 'reuses only the installation check on ordinary commands and rechecks real edits and explicit exports' {
        InModuleScope AiCliProfileManager -Parameters @{ Root=$TestDrive } {
            param($Root)
            $source = "$Root/src/AiCliProfileManager"
            $install = "$Root/modules/AiCliProfileManager"
            $null = New-Item -ItemType Directory -Path $source,$install
            git -C $Root init -q
            foreach ($dir in $source,$install) {
                [IO.File]::WriteAllText("$dir/AiCliProfileManager.psd1","@{ ModuleVersion='99.0' }")
                [IO.File]::WriteAllText("$dir/a.ps1",'abc')
            }
            $previousModules = $env:PSModulePath
            Mock Get-FileHash { @{ Hash=[IO.File]::ReadAllText($LiteralPath) } }
            Set-AiCliDataRootOverride $Root
            try {
                $paths = Get-AiCliAppPaths
                $env:PSModulePath = "$Root/modules;$previousModules"
                $live = "$($paths.LocalRoot)/live.json"
                Update-AiCliLiveStatus -SourceRoot $Root -InstalledRoot $install
                Should -Invoke Get-FileHash -Exactly -Times 4
                $null = New-Item -ItemType Directory -Path $paths.ProfilesDir -Force
                Set-Content "$($paths.ProfilesDir)/new.json" '{}'
                Invoke-AiCli -Tokens @('version') -DataRoot $Root | Should -Be 0
                Should -Invoke Get-FileHash -Exactly -Times 4
                $snapshot = Get-Content $live -Raw | ConvertFrom-Json
                $snapshot.metrics.profiles | Should -Be 1
                $snapshot.metrics.install_details.matched_files | Should -Be 2

                [IO.File]::WriteAllText("$install/a.ps1",'xyz')
                [IO.File]::SetLastWriteTimeUtc("$install/a.ps1",[datetime]::UtcNow.AddMinutes(-5))
                Invoke-AiCli -Tokens @('help') -DataRoot $Root | Should -Be 0
                $details = (Get-Content $live -Raw | ConvertFrom-Json).metrics.install_details
                $details.different_files[0].state | Should -Be 'changed'
                $details.matched_files | Should -Be 1
                [IO.File]::WriteAllText("$source/a.ps1",'xyz')
                Invoke-AiCli -Tokens @('version') -DataRoot $Root | Should -Be 0
                (Get-Content $live -Raw | ConvertFrom-Json).metrics.install_details.matched_files | Should -Be 2
                $time = [IO.File]::GetLastWriteTimeUtc("$source/a.ps1")
                [IO.File]::WriteAllText("$source/a.ps1",'abc')
                [IO.File]::SetLastWriteTimeUtc("$source/a.ps1",$time)
                Update-AiCliLiveStatus -SourceRoot $Root -InstalledRoot $install -OutputRoot "$Root/export" -ExportOnly
                (Get-Content "$Root/export/live.json" -Raw | ConvertFrom-Json).metrics.install_details.matched_files | Should -Be 1
            } finally { $env:PSModulePath = $previousModules; Set-AiCliDataRootOverride $null }
        }
    }
    It 'keeps latest-record counts separate from current validity and excludes private payloads' {
        InModuleScope AiCliProfileManager -Parameters @{ Root = $TestDrive; Repo = $script:repo } {
            param($Root,$Repo)
            Set-AiCliDataRootOverride $Root
            try {
                $paths = Get-AiCliAppPaths
                $old = @{ level='agent'; result='pass'; agentPass=$true; textPass=$true; timestampUtc='2026-09-01T00:00:00Z'; productVersion='0.0.1'; failureSummary='never-export' }
                $new = @{ level='text'; result='fail'; textPass=$false; timestampUtc=[DateTimeOffset]::UtcNow.ToString('o'); productVersion=Get-AiCliVersion }
                Write-AiCliJsonFile $paths.SettingsFile @{ verification=@{ privateName=$old; another=$new } }
                Update-AiCliLiveStatus -SourceRoot $Repo -InstalledRoot "$Repo/src/AiCliProfileManager"
                $live = Get-Content "$($paths.LocalRoot)/live.json" -Raw | ConvertFrom-Json -AsHashtable
                $live.metrics.current_agent | Should -Be 0
                $live.metrics.results | Should -Match '2 个历史测试过的配置.*通过 1 个.*实战的 1 个里通过 1 个'
                $live.records.Count | Should -Be 2
                @($live.records.label) | Should -Contain 'privateName'
                $stableLabel = ($live.public_records | Where-Object version -eq '0.0.1').label
                $stableLabel | Should -Be 'privateName'
                ($live.public_records | ConvertTo-Json) | Should -Not -Match 'never-export|"profile"'
                $old.productVersion = Get-AiCliVersion
                Write-AiCliJsonFile $paths.SettingsFile @{ verification=@{ privateName=$old } }
                $null = Invoke-AiCli -Tokens @('help') -DataRoot $Root
                (Get-Content "$($paths.LocalRoot)/live.json" -Raw | ConvertFrom-Json).metrics.current_agent | Should -BeNullOrEmpty
                (Get-Content "$($paths.LocalRoot)/live.json" -Raw | ConvertFrom-Json).public_records[0].label | Should -Be $stableLabel
            } finally { Set-AiCliDataRootOverride $null }
        }
    }
    It 'preserves four-digit year in live display timestamps across year boundaries' {
        InModuleScope AiCliProfileManager -Parameters @{ Root = $TestDrive; Repo = $script:repo } {
            param($Root,$Repo)
            Set-AiCliDataRootOverride $Root
            try {
                $paths = Get-AiCliAppPaths
                $old = @{ level='agent'; result='pass'; agentPass=$true; textPass=$true; timestampUtc='2026-09-16T04:15:30Z'; productVersion='0.0.1' }
                $next = @{ level='agent'; result='pass'; agentPass=$true; textPass=$true; timestampUtc='2027-01-02T01:02:03Z'; productVersion=Get-AiCliVersion }
                Write-AiCliJsonFile $paths.SettingsFile @{ verification=@{ oldRun=$old; newRun=$next } }
                $bridgeDir = Join-Path $paths.LocalRoot 'desktop'
                $null = New-Item -ItemType Directory -Path $bridgeDir -Force
                Write-AiCliJsonFile (Join-Path $bridgeDir 'state.json') @{ updatedUtc='2027-01-02T02:03:04Z'; executable=$null }
                Update-AiCliLiveStatus -SourceRoot $Repo -InstalledRoot "$Repo/src/AiCliProfileManager"
                $metrics = (Get-Content "$($paths.LocalRoot)/live.json" -Raw | ConvertFrom-Json).metrics
                $metrics.latest_test | Should -BeLike '2027-01-02 09:02；*'
                $metrics.latest_agent | Should -BeLike '2027-01-02 09:02；*'
                $metrics.latest_agent_short_text | Should -Be '2027-01-02 09:02'
                $metrics.last_text_pass | Should -Be '2027-01-02 09:02:03'
                $metrics.last_agent_pass | Should -Be '2027-01-02 09:02:03'
                $metrics.bridge_installed | Should -Be '2027-01-02 10:03:04'
                ([string]::CompareOrdinal('2026-09-16 12:15', $metrics.latest_agent_short_text)) | Should -BeLessThan 0
            } finally { Set-AiCliDataRootOverride $null }
        }
    }
}
