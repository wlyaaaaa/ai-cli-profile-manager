# Project-page projection: verification metadata only; never launch a provider.
function Write-AiCliLiveJson {
    param([string]$Path, $Value, [switch]$Compress)
    $json = $Value | ConvertTo-Json -Depth 12 -Compress:$Compress
    if ((Test-Path -LiteralPath $Path) -and [IO.File]::ReadAllText($Path) -ceq $json) { return }
    $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
    $tmp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try { [IO.File]::WriteAllText($tmp,$json,[Text.UTF8Encoding]::new($false)); [IO.File]::Move($tmp,$Path,$true) }
    finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp } }
}

function Update-AiCliLiveStatus {
    param([string]$SourceRoot, [string]$InstalledRoot, [string]$OutputRoot, [switch]$ExportOnly)
    $paths = Get-AiCliAppPaths
    $configPath = Join-Path $paths.LocalRoot 'live-source.json'
    if ($SourceRoot) { $SourceRoot = Resolve-AiCliFilePath $SourceRoot }
    if ($OutputRoot) { $OutputRoot = Resolve-AiCliFilePath $OutputRoot }
    if ($ExportOnly) {
        if (-not $SourceRoot -or -not $OutputRoot) { throw 'ExportOnly requires SourceRoot and OutputRoot.' }
    } else {
        if (-not $SourceRoot -and -not (Test-Path -LiteralPath $configPath)) { return }
        if ($SourceRoot) { Write-AiCliLiveJson -Path $configPath -Value @{ source = $SourceRoot; output = $(if ($OutputRoot) { $OutputRoot } else { $paths.LocalRoot }) } }
        $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
        $SourceRoot = $config.source; $OutputRoot = $config.output
        if (-not [IO.Path]::IsPathFullyQualified($SourceRoot) -or -not [IO.Path]::IsPathFullyQualified($OutputRoot)) {
            Write-Verbose '旧实况登记缺少原工作目录，请从原目录重新运行 Export-LiveSnapshot.ps1 登记。'
            return
        }
    }
    $now = [DateTimeOffset]::UtcNow
    $at = $now.ToString('o')
    $settings = if (Test-Path -LiteralPath $paths.SettingsFile) { Get-Content -LiteralPath $paths.SettingsFile -Raw | ConvertFrom-Json -AsHashtable -DateKind String } else { @{} }
    $known = $settings['verification'] -is [System.Collections.IDictionary]
    $verification = if ($known) { $settings['verification'] } else { @{} }
    $rows = @($verification.GetEnumerator() | ForEach-Object {
        $r = $_.Value
        $result = $r['result']
        [ordered]@{ profile = $_.Key; label = $_.Key; at = $r.timestampUtc; level = $r.level; result = $result
            version = $r.productVersion; text_pass = ($r['textPass'] -is [bool] -and $r['textPass']); agent_pass = ($r['agentPass'] -is [bool] -and $r['agentPass'])
            state_text = $(switch ($result) { pass { '通过' } fail { '未通过' } limited { '有限制' } default { '未记录状态' } }) }
    } | Sort-Object { [DateTimeOffset]::Parse($_.at) } -Descending)
    $publicRows = @($rows | ForEach-Object {
        $row = [ordered]@{}
        foreach ($key in $_.Keys) { if ($key -ne 'profile') { $row[$key] = $_[$key] } }
        $row
    })
    if (-not $InstalledRoot) {
        $installed = Get-Module -ListAvailable AiCliProfileManager | Sort-Object Version -Descending | Select-Object -First 1
        if ($installed) { $InstalledRoot = Split-Path -Parent $installed.Path }
    }
    $version = if ($InstalledRoot) { [string](Import-PowerShellDataFile (Join-Path $InstalledRoot 'AiCliProfileManager.psd1')).ModuleVersion } else { $null }
    $files = @(git -C $SourceRoot ls-files --cached --others --exclude-standard -- 'src/AiCliProfileManager')
    if ($LASTEXITCODE -ne 0) { throw '无法读取项目源文件清单' }
    $matched = 0
    $different = [Collections.Generic.List[object]]::new()
    foreach ($f in $files) {
        $relative = $f.Substring('src/AiCliProfileManager/'.Length)
        if (-not $InstalledRoot) { continue }
        $target = Join-Path $InstalledRoot $relative
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
            $different.Add(@{ name = $relative; state = 'missing' })
        } elseif ((Get-FileHash -LiteralPath (Join-Path $SourceRoot $f)).Hash -ne (Get-FileHash -LiteralPath $target).Hash) {
            $different.Add(@{ name = $relative; state = 'changed' })
        } else { $matched++ }
    }
    $agents = @($rows | Where-Object level -eq 'agent')
    $text = @($rows | Where-Object text_pass)
    $passed = @($agents | Where-Object agent_pass)
    $current = @($passed | Where-Object version -eq $version)
    $summary = '{0} 个历史测试过的配置：最后一次回话通过 {1} 个；做过实战的 {2} 个里通过 {3} 个' -f $rows.Count,$text.Count,$agents.Count,$passed.Count
    $profileNames = @(if (Test-Path -LiteralPath $paths.ProfilesDir) {
        Get-ChildItem -LiteralPath $paths.ProfilesDir -Filter '*.json' -File | Select-Object -ExpandProperty BaseName
    })
    $profiles = $profileNames.Count
    $localRows = @($rows | Where-Object { $_.profile -in $profileNames })
    $displayTime = { param($t,$format='MM-dd HH:mm') [DateTimeOffset]::Parse($t).ToOffset([TimeSpan]::FromHours(8)).ToString($format) }
    $latestAgentTime = if ($agents.Count) { & $displayTime $agents[0].at }
    $latestAgentSameVersion = $agents.Count -gt 0 -and $agents[0].version -eq $version
    $metrics = [ordered]@{
        installed = $(if ($version) { "$version；程序文件 $matched/$($files.Count) 与所登记源码一致" } else { $null })
        profiles = $profiles; results = $summary
        current_agent = $(if ($version -and $current.Count -eq 0) { 0 } else { $null })
        latest_test = $(if ($rows.Count) { "$(& $displayTime $rows[0].at)；$(switch ($rows[0].level) { agent {'实战'} text {'回话'} tool {'工具'} all {'回话和工具'} default {'未记录层级'} })；$($rows[0].state_text)" } else { $null })
        latest_agent = $(if ($agents.Count) { "$latestAgentTime；$(if ($latestAgentSameVersion) { '同版本，身份有效性未复核' } else { '旧版' })；$($agents[0].state_text)" } else { $null })
        tested7 = @($rows | Where-Object { $t = [DateTimeOffset]::Parse($_.at); $t -le $now -and $t -ge $now.AddDays(-7) }).Count
        tested30 = @($rows | Where-Object { $t = [DateTimeOffset]::Parse($_.at); $t -le $now -and $t -ge $now.AddDays(-30) }).Count
        last_text_pass = $(if ($text.Count) { & $displayTime $text[0].at 'MM-dd HH:mm:ss' } else { $null })
        last_agent_pass = $(if ($passed.Count) { & $displayTime $passed[0].at 'MM-dd HH:mm:ss' } else { $null })
        bridge_installed = $null
    }
    if ($agents.Count) {
        $metrics.latest_agent_short_text = $latestAgentTime
        $explanation = if ($latestAgentSameVersion) { '同版本，身份有效性未复核' } else { '当时还是旧版本' }
        $metrics.latest_agent_explanation_text = "$explanation，$($agents[0].state_text)"
    }
    if (-not $known) { foreach ($k in @('results','current_agent','tested7','tested30')) { $metrics[$k] = $null } }
    if ($known) {
        $metrics.profile_evidence = @{
            profiles = $profiles; recorded = $localRows.Count
            text_passed = @($localRows | Where-Object text_pass).Count
            agent_tested = @($localRows | Where-Object level -eq 'agent').Count
            agent_passed = @($localRows | Where-Object agent_pass).Count
            version_agent_tested = $(if ($version) { @($agents | Where-Object version -eq $version).Count } else { $null })
            history = @{ tested = $rows.Count; text_passed = $text.Count; agent_tested = $agents.Count; agent_passed = $passed.Count }
        }
    }
    $metrics.install_details = @{ version = $version; matched_files = $matched; source_files = $files.Count; different_files = $different.ToArray() }
    $bridgePath = Join-Path $paths.LocalRoot 'desktop/state.json'
    if (Test-Path -LiteralPath $bridgePath) {
        $bridge = Get-Content -LiteralPath $bridgePath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
        $metrics.bridge_installed = & $displayTime $bridge.updatedUtc 'MM-dd HH:mm:ss'
        if ($bridge.executable -and (Test-Path -LiteralPath $bridge.executable -PathType Leaf)) {
            $exe = Get-Item -LiteralPath $bridge.executable
            $running = @(Get-Process -Name $exe.BaseName -ErrorAction SilentlyContinue | Where-Object Path -eq $exe.FullName)
            $metrics.install_details.bridge = @{ version = $exe.VersionInfo.ProductVersion; running_processes = $running.Count }
        }
    }
    $reportPath = Join-Path $OutputRoot 'live-tests.json'
    $report = @{ v = 1; scope = '每个配置只保留最后一次测试；不是累计次数或当前可用性'; records = $rows }
    Write-AiCliLiveJson -Path $reportPath -Value $report
    $artifacts = @()
    if ($rows.Count) { $artifacts = @(@{ at = $rows[0].at; kind = 'report'; title = '各配置最后一次测试'; status = 'completed'; public = 'owner'; open = @{ source = 'aicli.tests' } }) }
    Write-AiCliLiveJson -Path (Join-Path $OutputRoot 'live.json') -Value @{
        v = 1; at = $at; scope = '本机留存的各配置最后一次实测；不读取会话、失败正文或账号数据'
        metrics = $metrics; public = @{ results = $metrics.results }; records = $rows; public_records = $publicRows; artifacts = $artifacts
    }
}
