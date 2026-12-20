#Requires -Version 7.2
[CmdletBinding()]
param(
    [string[]]$ProfileId = @(),
    [string[]]$CloudProfileId = @(),
    [string]$ModulePath = (Join-Path $PSScriptRoot '..\AiCliProfileManager.psd1'),
    [switch]$UpstreamOnly,
    [switch]$ReadCatalog,
    [string]$ExpectedCatalogVersion,
    [string]$ResolveModel,
    [string]$Effort
)

# This is configuration discovery only. It neither starts a model nor changes
# the official Codex catalog, credentials, profile selection, or base config.
$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $utf8
$OutputEncoding = $utf8
if (-not (Test-Path -LiteralPath $ModulePath) -and -not $PSBoundParameters.ContainsKey('ModulePath')) {
    $ModulePath = 'AiCliProfileManager'
}
if ($ResolveModel -and -not $ReadCatalog -and -not $PSBoundParameters.ContainsKey('ModulePath')) {
    # Every turn needs a fresh routing decision, not the CLI and all its adapters.
    $root = if ($ModulePath -eq 'AiCliProfileManager') {
        (Get-Module -ListAvailable -Name AiCliProfileManager | Select-Object -First 1).ModuleBase
    } else { Split-Path -Parent $ModulePath }
    if ($root) {
        . (Join-Path $root 'Private\Paths.ps1')
        . (Join-Path $root 'Private\ModelRouting.ps1')
        Resolve-AiCliModelSelection -Model $ResolveModel -Effort $Effort | ConvertTo-Json -Depth 20 -Compress
        return
    }
}
$module = Import-Module -Name $ModulePath -Force -PassThru
function Read-DesktopOfficialCatalog([string]$CodexHome, [string]$ClientVersion) {
    $cachePath = Join-Path $CodexHome 'models_cache.json'
    $cacheFile = Get-Item -LiteralPath $cachePath -Force
    if ($cacheFile.Length -lt 2 -or $cacheFile.Length -gt 16777216) { throw 'Invalid official catalog cache size.' }
    $cache = Get-Content -LiteralPath $cachePath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 100 -DateKind String
    $fetchedAt = [DateTimeOffset]::Parse([string]$cache.fetched_at, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind)
    if ([string]::IsNullOrWhiteSpace([string]$cache.etag) -or
        [string]::IsNullOrWhiteSpace([string]$cache.client_version) -or
        ($ClientVersion -and $cache.client_version -cne $ClientVersion) -or
        $fetchedAt -gt [DateTimeOffset]::UtcNow.AddMinutes(5) -or
        -not $cache.models) { throw 'No verifiable online model catalog was returned.' }
    ConvertTo-DesktopRoutedModels @($cache.models)
}
function ConvertTo-DesktopRoutedModels($Models) {
    & $module {
        param($Models)
        (Update-AiCliCatalogModelRouting -Catalog @{ models = $Models }).models
    } @($Models)
}
function Read-DesktopEngineCatalog($Plan, [string[]]$Options = @()) {
    # The model list this exact engine prints; nothing when it could not print one.
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Plan.upstreamFileName
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    $start.Environment['CODEX_HOME'] = $Plan.codexHome
    foreach ($arg in @($Plan.upstreamPrefixArgs) + @('debug', 'models') + $Options) { $start.ArgumentList.Add([string]$arg) }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $outputTask = $process.StandardOutput.ReadToEndAsync()
        $errorTask = $process.StandardError.ReadToEndAsync()
        # Codex gives the online request 5 seconds; the rest is process start on a busy PC.
        if (-not $process.WaitForExit(30000)) {
            $process.Kill($true)
            [void]$process.WaitForExit(2000)
            return
        }
        [void]$errorTask.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { return }
        ($outputTask.GetAwaiter().GetResult() | ConvertFrom-Json -Depth 100 -DateKind String).models
    } catch { return } finally { $process.Dispose() }
}
if ($ReadCatalog) {
    $homePath = & $module { Get-AiCliCodexHome }
    @{ codexHome = $homePath; upstreamModels = @(Read-DesktopOfficialCatalog $homePath $ExpectedCatalogVersion) } |
        ConvertTo-Json -Depth 100 -Compress
    return
}
if ($ResolveModel) {
    & $module { param($Model,$Level) Resolve-AiCliModelSelection -Model $Model -Effort $Level } $ResolveModel $Effort | ConvertTo-Json -Depth 20 -Compress
    return
}
$ollamaEnabled = -not $UpstreamOnly -and (& $module { Test-AiCliOllamaProfilesEnabled })
if (-not $ollamaEnabled) {
    # An explicit local profile must not override this installation's switch.
    $ProfileId = @()
} elseif ($ProfileId.Count -eq 0) {
    $setPath = & $module { Get-AiCliDataPath -Relative 'local-model-set.json' }
    $set = Get-Content -LiteralPath $setPath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 20
    $ProfileId = @($set.profiles | ForEach-Object { [string]$_ })
    if ($ProfileId.Count -eq 0) { throw 'Desktop local model set is empty.' }
}
if ($CloudProfileId.Count -eq 0 -and -not $UpstreamOnly) {
    $cloudSetPath = & $module { Get-AiCliDataPath -Relative 'desktop-cloud-model-set.json' }
    $cloudSet = Get-Content -LiteralPath $cloudSetPath -Raw -Encoding utf8 | ConvertFrom-Json
    $customIds = & $module { @(Get-AiCliProfileList | Where-Object { (Get-AiCliProperty $_ 'modelOverride') -and (Get-AiCliProperty $_ 'codexModelCatalog') } | ForEach-Object id) }
    $CloudProfileId = @(@($cloudSet.profiles) + @($customIds) | Select-Object -Unique)
}
$engineResolver = Join-Path $PSScriptRoot 'ResolveDesktopEngine.ps1'
$plan = & $module {
    param([string[]]$Ids, [string[]]$CloudIds, [bool]$OnlyUpstream, [string]$EngineResolver, [string]$SupportRoot)
    $entries = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($id in $(if ($OnlyUpstream) { @() } else { $Ids })) {
        $profile = Get-AiCliResolvedProfile -Id $id
        if ((Get-AiCliProperty $profile 'engine') -ne 'codex' -or
            (Get-AiCliProperty $profile 'provider') -ne 'ollama') {
            throw "Desktop local model profile must use Codex and Ollama: $id"
        }
        if ((Get-AiCliProperty (Get-AiCliProperty $profile 'auth') 'type') -ne 'none') {
            throw "Desktop local model profile requires an unsupported authentication method: $id"
        }
        $endpoint = [string](Get-AiCliProperty $profile 'endpoint')
        Assert-AiCliEndpointSafe -Url $endpoint
        $uri = [Uri]$endpoint
        if (-not $uri.IsLoopback) { throw "Desktop local model endpoint must be loopback: $id" }
        $model = [string](Get-AiCliProperty (Get-AiCliProperty $profile 'models') 'primary')
        if (-not $seen.Add($model)) { continue }
        $catalogName = [string](Get-AiCliProperty $profile 'codexModelCatalog')
        if (-not $catalogName -or [IO.Path]::GetFileName($catalogName) -ne $catalogName) {
            throw "Desktop local model profile has no valid catalog: $id"
        }
        $catalogPath = Get-AiCliDataPath -Relative (Join-Path 'model-catalogs' $catalogName)
        $catalog = Get-Content -LiteralPath $catalogPath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 100
        $catalog = Update-AiCliCatalogModelRouting -Catalog $catalog
        $matches = @($catalog.models | Where-Object slug -CEQ $model)
        if ($matches.Count -ne 1) { throw "Desktop catalog does not identify the exact profile model: $id" }
        $info = $matches[0]
        # Profile display names are maintained with the model identity. Older
        # catalogs can still have internal labels such as "Local Qwen Main".
        $displayName = [string](Get-AiCliProperty $profile 'displayName')
        $info.display_name = ($displayName -replace '^Codex(?: CLI)?\s*\+\s*', '') -replace '\s*\uFF08[^\uFF09]*\uFF09\s*$', ''
        $providerId = [string](Get-AiCliProperty $profile 'codexProviderId')
        if (-not $providerId) { throw "Desktop local model profile has no provider ID: $id" }
        $entries.Add([ordered]@{
            profileId = $id
            model = $model
            providerId = $providerId
            routeProviderId = 'aicli_desktop_local'
            kind = 'local'
            provider = [ordered]@{
                name = [string](Get-AiCliProperty $profile 'displayName')
                base_url = $endpoint
                wire_api = 'responses'
                requires_openai_auth = $false
            }
            catalogModel = $info
            catalogPath = [IO.Path]::GetFullPath($catalogPath)
            contextWindow = [long]$info.context_window
            defaultEffort = [string]$info.default_reasoning_level
        })
    }
    foreach ($id in $(if ($OnlyUpstream) { @() } else { $CloudIds })) {
        $profile = Get-AiCliResolvedProfile -Id $id
        $cloudProvider = [string](Get-AiCliProperty $profile 'provider')
        if (-not [bool](Get-AiCliProperty $profile 'configured' $false)) { continue }
        if ((Get-AiCliProperty $profile 'engine') -ne 'codex' -or
            $cloudProvider -notin @('qwen','glm','deepseek') -or
            (Get-AiCliProperty $profile 'transport') -ne 'responses') {
            throw "Desktop cloud model profile must use an approved Codex Responses provider: $id"
        }
        if ((Get-AiCliProperty (Get-AiCliProperty $profile 'auth') 'type') -ne 'api-key' -or
            -not [bool](Get-AiCliProperty $profile 'secretConfigured' $false)) {
            throw "Desktop cloud model profile has no configured API key: $id"
        }
        $endpoint = [string](Get-AiCliProperty $profile 'endpoint')
        if ($cloudProvider -eq 'qwen') {
            $endpoint = Resolve-AiCliQwenWorkspaceResponsesEndpoint -Endpoint $endpoint
        } elseif ($cloudProvider -eq 'glm') {
            Assert-AiCliEndpointSafe -Url $endpoint
            $uri = [Uri]$endpoint
            if ($uri.Scheme -cne 'https' -or $uri.Port -ne 443 -or
                $uri.Host -cne 'open.bigmodel.cn' -or
                $uri.AbsolutePath.TrimEnd('/') -cne '/api/v1' -or
                $uri.Query -or $uri.Fragment -or $uri.UserInfo) {
                throw "Desktop GLM profile must use the official China Responses endpoint: $id"
            }
            $endpoint = 'https://open.bigmodel.cn/api/v1'
        } else {
            Assert-AiCliEndpointSafe -Url $endpoint
            $uri = [Uri]$endpoint
            if ($uri.Scheme -cne 'https' -or $uri.Port -ne 443 -or
                $uri.Host -cne 'api.deepseek.com' -or
                $uri.AbsolutePath.TrimEnd('/') -ne '' -or
                $uri.Query -or $uri.Fragment -or $uri.UserInfo) {
                throw "Desktop DeepSeek profile must use the official Responses endpoint: $id"
            }
            $endpoint = 'https://api.deepseek.com'
        }
        $model = [string](Get-AiCliProperty (Get-AiCliProperty $profile 'models') 'primary')
        if (-not $seen.Add($model)) { continue }
        $catalogName = [string](Get-AiCliProperty $profile 'codexModelCatalog')
        if (-not $catalogName -or [IO.Path]::GetFileName($catalogName) -ne $catalogName) {
            throw "Desktop cloud model profile has no valid catalog: $id"
        }
        $catalogPath = Get-AiCliDataPath -Relative (Join-Path 'model-catalogs' $catalogName)
        $catalog = Get-Content -LiteralPath $catalogPath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 100
        $catalog = Update-AiCliCatalogModelRouting -Catalog $catalog
        $matches = @($catalog.models | Where-Object slug -CEQ $model)
        if ($matches.Count -ne 1) { throw "Desktop cloud catalog does not identify the exact profile model: $id" }
        $info = $matches[0]
        $displayName = [string](Get-AiCliProperty $profile 'displayName')
        $info.display_name = ($displayName -replace '^Codex(?: CLI)?\s*\+\s*', '') -replace '\s*\uFF08[^\uFF09]*\uFF09\s*$', ''
        $providerId = [string](Get-AiCliProperty $profile 'codexProviderId')
        if (-not $providerId) { throw "Desktop cloud model profile has no provider ID: $id" }
        $tokenScript = [IO.Path]::GetFullPath((Join-Path $SupportRoot 'GetDesktopProviderToken.ps1'))
        if (-not (Test-Path -LiteralPath $tokenScript -PathType Leaf)) {
            throw 'Desktop provider token helper is unavailable.'
        }
        $entries.Add([ordered]@{
            profileId = $id
            model = $model
            providerId = $providerId
            routeProviderId = $providerId
            kind = 'cloud'
            reasoningMode = [string](Get-AiCliProperty $profile 'desktopReasoningMode' '')
            provider = [ordered]@{
                name = $displayName
                base_url = $endpoint
                wire_api = 'responses'
                requires_openai_auth = $false
                auth = [ordered]@{
                    command = 'pwsh'
                    args = @('-NoProfile', '-NonInteractive', '-File', $tokenScript, '-ProfileId', $id)
                    timeout_ms = 45000
                    refresh_interval_ms = 0
                }
            }
            catalogModel = $info
            catalogPath = [IO.Path]::GetFullPath($catalogPath)
            contextWindow = [long]$info.context_window
            defaultEffort = [string]$info.default_reasoning_level
        })
    }
    if ($entries.Count -eq 0 -and $Ids.Count) { throw 'No desktop local models were selected.' }
    $codexHome = Get-AiCliCodexHome
    $legacyModels = @()
    if ($Ids.Count) {
        foreach ($saved in @(Get-ChildItem -LiteralPath $codexHome -Filter 'aicli-codex-ollama-*.config.toml' -File -ErrorAction SilentlyContinue)) {
            if ($saved.Length -gt 65536) { continue }
            $text = Get-Content -LiteralPath $saved.FullName -Raw -Encoding utf8
            if ($text -notmatch '(?m)^# aicli-managed=true\s*$') { continue }
            $oldModel = [regex]::Match($text, '(?m)^model\s*=\s*"([^"]+)"').Groups[1].Value
            if (-not $oldModel -or $seen.Contains($oldModel)) { continue }
            $resolvedOld = (Resolve-AiCliModelSelection -Model $oldModel).model
            $sameFamily = @($entries | Where-Object { $_.model -ceq $resolvedOld })
            if ($sameFamily.Count -eq 1) {
                $legacyModels += [ordered]@{ model = $oldModel; canonicalModel = $sameFamily[0].model }
                [void]$seen.Add($oldModel)
            }
        }
    }
    . $EngineResolver
    $upstream = Resolve-AiCliDesktopEngine
    if ($null -eq $upstream) { throw 'The installed Codex engine could not be resolved.' }
    # Codex stores only major.minor.patch in the official cache, including for prereleases.
    $catalogVersion = if ($null -ne $upstream.Version) { '{0}.{1}.{2}' -f $upstream.Version.Major, $upstream.Version.Minor, $upstream.Version.Patch }
    foreach ($entry in $entries) {
        if ($entry.kind -eq 'cloud') { $entry.provider.auth.args += @('-ClientPath', [string]$upstream.FileName) }
    }
    [ordered]@{
        schemaVersion = 1
        ollamaProfilesEnabled = [bool]$Ids.Count
        codexHome = $codexHome
        upstreamFileName = [string]$upstream.FileName
        upstreamPrefixArgs = @($upstream.PrefixArgs)
        catalogVersion = $catalogVersion
        # The bridge may start from this plan again until one of these changes.
        inputs = @((Split-Path -Parent (Get-AiCliDataPath -Relative 'local-model-set.json')),
            (Get-AiCliAppPaths).ProfilesDir, (Get-AiCliAppPaths).SettingsFile)
        models = @($entries)
        legacyModels = @($legacyModels)
    }
} -Ids $ProfileId -CloudIds $CloudProfileId -OnlyUpstream $UpstreamOnly.IsPresent -EngineResolver $engineResolver -SupportRoot $PSScriptRoot
if (-not $UpstreamOnly) {
    # Ask the unmodified engine to refresh its online account catalog BEFORE
    # launching the desktop app-server. `debug models` can silently return the
    # bundled catalog when refresh fails, so its stdout is only a refresh trigger.
    # The native online cache (etag + fetched_at) is the authoritative result.
    # No official model IDs are embedded here.
    $officialModels = $null
    for ($attempt = 0; $attempt -lt 2 -and $null -eq $officialModels; $attempt++) {
        if (-not @(Read-DesktopEngineCatalog $plan).Count) { continue }
        try { $officialModels = @(Read-DesktopOfficialCatalog $plan.codexHome $plan.catalogVersion) } catch { }
    }
    if ($null -eq $officialModels) {
        # A slow network or another Codex version rewriting the shared cache must not
        # decide whether Desktop opens. Use the last online list any version saved, if
        # this engine can load it, else the list the engine ships with. The running
        # bridge updates the menu once the online list is reachable again.
        $source = 'saved'
        $trial = Join-Path ([IO.Path]::GetTempPath()) ('aicli-catalog-' + [Guid]::NewGuid().ToString('N') + '.json')
        try {
            $saved = @(Read-DesktopOfficialCatalog $plan.codexHome)
            [IO.File]::WriteAllText($trial, (@{ models = $saved } | ConvertTo-Json -Depth 100 -Compress), $utf8)
            $loaded = @(Read-DesktopEngineCatalog $plan @('-c', ('model_catalog_json=' + ($trial | ConvertTo-Json -Compress))))
            if ($loaded.Count -eq $saved.Count) { $officialModels = $saved }
        } catch { } finally { Remove-Item -LiteralPath $trial -Force -ErrorAction SilentlyContinue }
        if ($null -eq $officialModels) {
            $source = 'built-in'
            $shipped = @(Read-DesktopEngineCatalog $plan @('--bundled'))
            if (-not $shipped.Count) { throw 'The selected Codex engine could not load any official model list.' }
            $officialModels = @(ConvertTo-DesktopRoutedModels $shipped)
        }
        & $module { param($Text) Write-AiCliLog -Level Warn -Message $Text } "Codex Desktop starts with the $source official model list; the online list for $($plan.catalogVersion) was not available."
    }
    $plan['upstreamModels'] = $officialModels
}
$plan | ConvertTo-Json -Depth 100 -Compress
