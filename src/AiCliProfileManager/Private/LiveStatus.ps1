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

function Get-AiCliInstallComparison {
    param($SourceRoot, $InstalledRoot, $Files, $CachePath, [switch]$Reuse)

    # Only the source/installation projection is reusable. Never cache Profile or test data.
    $InstalledRoot = [IO.Path]::GetFullPath($InstalledRoot)
    $stamp = [Text.StringBuilder]::new("$SourceRoot|$InstalledRoot")
    $pairs = foreach ($f in $Files) {
        $relative = $f.Substring('src/AiCliProfileManager/'.Length)
        $source = [IO.FileInfo]::new([IO.Path]::Combine($SourceRoot, $f))
        $target = [IO.FileInfo]::new([IO.Path]::Combine($InstalledRoot, $relative))
        [void]$stamp.Append("|$relative")
        foreach ($file in $source,$target) {
            if ($file.Exists) {
                [void]$stamp.Append("|$($file.Length):$($file.CreationTimeUtc.Ticks):$($file.LastWriteTimeUtc.Ticks)")
            } else { [void]$stamp.Append('|missing') }
        }
        @{ name=$relative; source=$source; target=$target }
    }
    $key = Get-AiCliContentHash -Text $stamp.ToString()
    if ($Reuse -and $CachePath -and [IO.File]::Exists($CachePath)) {
        try {
            $saved = [IO.File]::ReadAllText($CachePath) | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if ($saved.key -ceq $key -and $saved.different -is [array] -and
                $saved.matched + $saved.different.Count -eq $Files.Count) { return $saved }
        } catch { Write-Verbose '安装比对缓存不可读，重新核对。' }
    }
    $matched = 0
    $different = foreach ($pair in $pairs) {
        if (-not $pair.target.Exists) {
            @{ name=$pair.name; state='missing' }
        } elseif (-not $pair.source.Exists -or $pair.source.Length -ne $pair.target.Length -or
            (Get-FileHash -LiteralPath $pair.source.FullName -ErrorAction Stop).Hash -ne
            (Get-FileHash -LiteralPath $pair.target.FullName -ErrorAction Stop).Hash) {
            @{ name=$pair.name; state='changed' }
        } else { $matched++ }
    }
    $result = @{ key=$key; matched=$matched; different=@($different | Where-Object { $_ }) }
    if ($CachePath) {
        try { Write-AiCliLiveJson -Path $CachePath -Value $result -Compress }
        catch { Write-Verbose '未能保存安装比对缓存。' }
    }
    return $result
}

function Update-AiCliLiveStatus {
    param([string]$SourceRoot, [string]$InstalledRoot, [string]$OutputRoot, [switch]$ExportOnly, [switch]$ReuseInstallCheck)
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
    $files = @(git -C $SourceRoot -c core.quotePath=false ls-files --cached --others --exclude-standard -- 'src/AiCliProfileManager')
    if ($LASTEXITCODE -ne 0) { throw '无法读取项目源文件清单' }
    $comparison = @{ matched=0; different=@() }
    if ($InstalledRoot) {
        $cachePath = if (-not $ExportOnly) { Join-Path $paths.CacheDir 'live-install.json' }
        $comparison = Get-AiCliInstallComparison $SourceRoot $InstalledRoot $files $cachePath -Reuse:$ReuseInstallCheck
    }
    $matched = $comparison.matched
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
    $displayTime = { param($t,$format='yyyy-MM-dd HH:mm') [DateTimeOffset]::Parse($t).ToOffset([TimeSpan]::FromHours(8)).ToString($format) }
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
        last_text_pass = $(if ($text.Count) { & $displayTime $text[0].at 'yyyy-MM-dd HH:mm:ss' } else { $null })
        last_agent_pass = $(if ($passed.Count) { & $displayTime $passed[0].at 'yyyy-MM-dd HH:mm:ss' } else { $null })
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
    $metrics.install_details = @{ version = $version; matched_files = $matched; source_files = $files.Count; different_files = $comparison.different }
    $bridgePath = Join-Path $paths.LocalRoot 'desktop/state.json'
    if (Test-Path -LiteralPath $bridgePath) {
        $bridge = Get-Content -LiteralPath $bridgePath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
        $metrics.bridge_installed = & $displayTime $bridge.updatedUtc 'yyyy-MM-dd HH:mm:ss'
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
