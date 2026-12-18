#Requires -Version 7.0
Set-StrictMode -Version Latest

function Get-AiCliDesktopEngineHash {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    }
    catch { return $null }
}


function Test-AiCliOpenAICodexSignature {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    try {
        $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
        $certificate = $signature.SignerCertificate
        return (
            [string]$signature.Status -ceq 'Valid' -and
            $null -ne $certificate -and
            [string]$certificate.Subject -cmatch
                '^CN="OpenAI OpCo, LLC", O="OpenAI OpCo, LLC"(?:, [^\r\n]+)?$'
        )
    }
    catch { return $false }
}

function Get-AiCliCodexCliVersion {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-AiCliOpenAICodexSignature -Path $Path)) { return $null }
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = [IO.Path]::GetFullPath($Path)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    [void]$start.ArgumentList.Add('--version')
    $process = $null
    try {
        $process = [Diagnostics.Process]::Start($start)
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        # A cold start of this 400 MB program takes 4-7 seconds on a busy PC.
        if (-not $process.WaitForExit(30000)) {
            $process.Kill($true)
            return $null
        }
        # Codex also writes harmless warnings to stderr (for example when it cannot
        # create its PATH aliases). Signature, exit code and version line decide.
        [void]$stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { return $null }
        $match = [regex]::Match(
            $stdout.GetAwaiter().GetResult().Trim(),
            '^codex-cli\s+([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?)$'
        )
        if (-not $match.Success) { return $null }
        return [System.Management.Automation.SemanticVersion]::Parse($match.Groups[1].Value)
    }
    catch { return $null }
    finally { if ($null -ne $process) { $process.Dispose() } }
}

function Get-AiCliOfficialCodexCacheCandidate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OfficialCache,
        [Parameter(Mandatory)][semver]$MinimumVersion,
        [string]$PreferredHash
    )

    if (-not (Test-Path -LiteralPath $OfficialCache -PathType Container)) {
        return $null
    }
    $root = [IO.Path]::GetFullPath($OfficialCache).TrimEnd('\')
    $rejected = @{}
    $statePath = $null
    $changed = $false
    try {
        $statePath = Join-Path ([string](Get-AiCliAppPaths).LocalRoot) 'desktop\upstream\rejected-versions.json'
        if (Test-Path -LiteralPath $statePath -PathType Leaf) {
            $stored = Get-Content -LiteralPath $statePath -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if ($stored -is [System.Collections.IDictionary]) { $rejected = $stored }
        }
    } catch { $rejected = @{} }
    $candidates = @()
    foreach ($directory in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction Stop)) {
        if ($directory.Name -cnotmatch '^[a-f0-9]{16}$' -or
            ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            continue
        }
        $candidate = Join-Path $directory.FullName 'codex.exe'
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        $item = Get-Item -LiteralPath $candidate -Force
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        $full = [IO.Path]::GetFullPath($candidate)
        if (-not $full.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) {
            continue
        }
        # Metadata only avoids re-running known obsolete engines; eligible engines
        # still require the signature, live version and hash checks on every call.
        try {
            $known = $rejected[$full]
            if ($null -ne $known -and $known.length -eq $item.Length -and
                $known.writeTicks -eq $item.LastWriteTimeUtc.Ticks -and
                ([semver]$known.version -lt $MinimumVersion -or
                    ($PreferredHash -and [semver]$known.version -eq $MinimumVersion))) { continue }
        } catch { }
        # A duplicate of the already-verified active engine cannot improve on
        # it. Check the bytes instead of launching the same version twice.
        if ($PreferredHash -and $directory.Name -ceq $PreferredHash.Substring(0, 16) -and
            (Get-AiCliDesktopEngineHash -Path $full) -ceq $PreferredHash) { continue }
        $version = Get-AiCliCodexCliVersion -Path $full
        if ($null -eq $version) { continue }
        if ($version -lt $MinimumVersion -or ($PreferredHash -and $version -eq $MinimumVersion)) {
            $rejected[$full] = @{ length = $item.Length; writeTicks = $item.LastWriteTimeUtc.Ticks; version = $version.ToString() }
            $changed = $true
            continue
        }
        $hash = Get-AiCliDesktopEngineHash -Path $full
        if ([string]::IsNullOrWhiteSpace($hash)) { continue }
        $candidates += [pscustomobject]@{
            FileName = $full
            Version = $version
            Hash = $hash
            LastWriteTimeUtc = $item.LastWriteTimeUtc
        }
    }
    if ($changed -and $statePath) {
        $temporary = $statePath + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
        try {
            [IO.Directory]::CreateDirectory((Split-Path $statePath -Parent)) | Out-Null
            [IO.File]::WriteAllText($temporary, ($rejected | ConvertTo-Json -Depth 5 -Compress), [Text.UTF8Encoding]::new($false))
            [IO.File]::Move($temporary, $statePath, $true)
        } catch { }
        finally { if (Test-Path -LiteralPath $temporary -ErrorAction SilentlyContinue) { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue } }
    }
    if ($candidates.Count -eq 0) { return $null }
    return @($candidates | Sort-Object -Property @(
        @{ Expression = 'Version'; Descending = $true },
        @{ Expression = 'LastWriteTimeUtc'; Descending = $true },
        @{ Expression = 'FileName'; Descending = $true }
    ))[0]
}

function New-AiCliDesktopEngineResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FileName,
        [Parameter(Mandatory)][string]$Resolution,
        [string]$ContentHash,
        [string]$PackageFullName,
        [semver]$Version
    )

    return [pscustomobject]@{
        FileName       = [IO.Path]::GetFullPath($FileName)
        PrefixArgs     = @()
        Version        = $Version
        Kind           = 'desktop-codex'
        Resolution     = $Resolution
        ContentHash    = $ContentHash
        PackageFullName = $PackageFullName
    }
}

function Get-AiCliDesktopEngineFallback {
    [CmdletBinding()]
    param()

    try {
        $resolved = Resolve-AiCliLaunchExecutable -Name 'codex'
        if ($null -eq $resolved -or
            [string]::IsNullOrWhiteSpace([string]$resolved.FileName) -or
            -not (Test-Path -LiteralPath $resolved.FileName -PathType Leaf)) {
            return $null
        }
        return [pscustomobject]@{
            FileName        = [IO.Path]::GetFullPath([string]$resolved.FileName)
            PrefixArgs      = @($resolved.PrefixArgs | ForEach-Object { [string]$_ })
            Version         = $null
            Kind            = 'desktop-fallback'
            Resolution      = 'fallback'
            ContentHash     = $null
            PackageFullName = $null
            FallbackKind    = [string]$resolved.Kind
        }
    }
    catch { return $null }
}

function Resolve-AiCliPhysicalDirectory {
    <#
    .SYNOPSIS
      Follows every junction or symbolic link in an existing directory path.

    .DESCRIPTION
      The upstream cache is commonly redirected to another volume.  Creating a
      subdirectory through such a junction has been observed to report success
      while no directory appears, even though files and reads pass through, so
      new directories are created beneath the physical target instead.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $root = [IO.Path]::GetPathRoot($full)
    $current = $root.TrimEnd('\')
    foreach ($part in $full.Substring($root.Length).Split('\', [StringSplitOptions]::RemoveEmptyEntries)) {
        $current = Join-Path ($current + '\') $part
        $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { continue }
        $target = $item.ResolveLinkTarget($true)
        if ($null -eq $target -or -not (Test-Path -LiteralPath $target.FullName -PathType Container)) {
            throw 'The Desktop engine cache link has no reachable target.'
        }
        $current = [IO.Path]::GetFullPath($target.FullName).TrimEnd('\')
    }
    return $current
}

function Get-AiCliPackagedCodexCandidate {
    param([string]$Root, [string]$Resolution, [string]$ExpectedRelease, [semver]$MinimumVersion, [switch]$NewerOnly)

    try {
        $target = 'x86_64-pc-windows-msvc'
        $metadata = Get-Content -LiteralPath (Join-Path $Root 'codex-package.json') -Raw -ErrorAction Stop |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($metadata.layoutVersion -ne 1 -or $metadata.target -cne $target -or $metadata.variant -cne 'codex' -or
            $metadata.entrypoint -cne 'bin/codex.exe' -or $metadata.resourcesDir -cne 'codex-resources' -or
            $metadata.pathDir -cne 'codex-path') { return $null }
        $version = [semver]::Parse([string]$metadata.version)
        $release = if ($Resolution -eq 'official-npm-package') { [string]$metadata.version }
            else { "$($metadata.version)-$target" }
        if ($release -cne $ExpectedRelease -or $version -lt $MinimumVersion -or
            ($NewerOnly -and $version -eq $MinimumVersion)) { return $null }

        $signedHelpers = @('bin/codex-code-mode-host.exe', 'codex-resources/codex-command-runner.exe',
            'codex-resources/codex-windows-sandbox-setup.exe')
        if ($metadata.Contains('execServer')) {
            if ($metadata.execServer -cne 'bin/codex-exec-server.exe') { return $null }
            $signedHelpers += $metadata.execServer
        }
        foreach ($relative in @('bin', 'codex-resources', 'codex-path', $metadata.entrypoint, 'codex-path/rg.exe') + $signedHelpers) {
            $item = Get-Item -LiteralPath (Join-Path $Root $relative) -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                ($item.PSIsContainer -ne ($relative -notlike '*.exe'))) { return $null }
        }
        $engine = Join-Path $Root $metadata.entrypoint
        $reported = Get-AiCliCodexCliVersion -Path $engine
        if ($null -eq $reported -or $reported.ToString() -cne $metadata.version) { return $null }
        foreach ($relative in $signedHelpers) {
            if (-not (Test-AiCliOpenAICodexSignature -Path (Join-Path $Root $relative))) { return $null }
        }
        $hash = Get-AiCliDesktopEngineHash -Path $engine
        if (-not $hash) { return $null }
        return [pscustomobject]@{ FileName = $engine; Version = $reported; Resolution = $Resolution; Hash = $hash }
    }
    catch { return $null }
}

function Get-AiCliActiveCodexPackages {
    # Read the updater's active link once. The engine and its resources remain
    # together even when the updater activates a different release.
    try {
        $homePath = Get-AiCliCodexHome
        foreach ($channel in @('app-server-daemon', 'standalone')) {
            try {
                $base = Join-Path $homePath "packages/$channel"
                $current = Join-Path $base 'current'
                if (-not (Test-Path -LiteralPath $current -PathType Container)) { continue }
                $root = Resolve-AiCliPhysicalDirectory -Path $current
                $releases = Resolve-AiCliPhysicalDirectory -Path (Join-Path $base 'releases')
                if ((Split-Path -Parent $root) -ne $releases) { continue }
                [pscustomobject]@{ Root = $root; Resolution = "official-$channel-package"; Release = Split-Path -Leaf $root }
            } catch { continue }
        }
    } catch { }

    # Use command discovery only to locate a non-default npm prefix. Never run
    # its shim or a PATH executable to qualify an engine for Desktop.
    try {
        $shim = Find-AiCliCommandPath -Name 'codex'
        $prefix = if ($shim -and (Split-Path -Leaf $shim) -match '^codex\.(ps1|cmd)$') { Split-Path -Parent $shim }
            else { Join-Path (Get-AiCliKnownFolder RoamingAppData) 'npm' }
        $modules = Join-Path $prefix 'node_modules'
        $npm = Join-Path $modules '@openai/codex'
        $package = Get-Content -LiteralPath (Join-Path $npm 'package.json') -Raw -ErrorAction Stop |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($package.name -cne '@openai/codex' -or $package.bin.codex -cne 'bin/codex.js') { return }
        foreach ($scope in @((Join-Path $npm 'node_modules'), $modules)) {
            $platform = Join-Path $scope '@openai/codex-win32-x64'
            if (-not (Test-Path -LiteralPath $platform -PathType Container)) { continue }
            $native = Get-Content -LiteralPath (Join-Path $platform 'package.json') -Raw -ErrorAction Stop |
                ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if ($native.name -ceq '@openai/codex' -and $native.version -ceq "$($package.version)-win32-x64") {
                $root = Resolve-AiCliPhysicalDirectory -Path (Join-Path $platform 'vendor/x86_64-pc-windows-msvc')
                [pscustomobject]@{ Root = $root; Resolution = 'official-npm-package'; Release = [string]$package.version }
            }
            break # Match npm's nested-before-hoisted package resolution.
        }
    } catch { }
}

function Get-AiCliStagedAppxEngine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceDirectory,
        [Parameter(Mandatory)][string]$SourceHash,
        [System.Management.Automation.SemanticVersion]$VerifiedSourceVersion
    )

    $paths = Get-AiCliAppPaths
    $cacheRoot = [IO.Path]::GetFullPath((Join-Path ([string]$paths.LocalRoot) 'desktop\upstream'))
    $destination = Join-Path $cacheRoot $SourceHash
    $cachedEngine = Join-Path $destination 'codex.exe'
    $companions = @(
        Get-ChildItem -LiteralPath $SourceDirectory -File -Filter 'codex*.exe' -ErrorAction Stop |
            Sort-Object Name
    )
    if ($companions.Count -eq 0 -or -not ($companions.Name -contains 'codex.exe')) {
        throw 'The installed Desktop package has no complete Codex engine.'
    }
    if ((Get-AiCliDesktopEngineHash -Path $cachedEngine) -eq $SourceHash) {
        foreach ($companion in $companions) {
            if ((Get-AiCliDesktopEngineHash -Path (Join-Path $destination $companion.Name)) -ne
                (Get-AiCliDesktopEngineHash -Path $companion.FullName)) {
                throw "The staged Desktop engine companion changed: $($companion.Name)"
            }
        }
        # Identical verified bytes retain the source's verified signature/version.
        $version = if ($null -ne $VerifiedSourceVersion) { $VerifiedSourceVersion }
            else { Get-AiCliCodexCliVersion -Path $cachedEngine }
        if ($null -eq $version) { throw 'The staged Desktop engine could not be verified.' }
        return [pscustomobject]@{ FileName = $cachedEngine; Version = $version; Hash = $SourceHash }
    }
    if (Test-Path -LiteralPath $destination) {
        throw 'The staged Desktop engine directory is incomplete or changed.'
    }

    New-Item -ItemType Directory -Path $cacheRoot -Force -ErrorAction Stop | Out-Null
    $physicalRoot = Resolve-AiCliPhysicalDirectory -Path $cacheRoot
    $physicalDestination = Join-Path $physicalRoot $SourceHash
    $staging = [IO.Path]::GetFullPath((Join-Path $physicalRoot ('.' + $SourceHash + '.' + [Guid]::NewGuid().ToString('N') + '.tmp')))
    if (-not $staging.StartsWith($physicalRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The Desktop engine staging path is outside its cache.'
    }
    $publishLock = Enter-AiCliFileLock -TargetPath $physicalRoot
    try {
        New-Item -ItemType Directory -Path $staging -ErrorAction Stop | Out-Null
        if (-not (Test-Path -LiteralPath $staging -PathType Container)) {
            throw 'The Desktop engine staging directory was reported created but is missing.'
        }
        foreach ($companion in $companions) {
            $target = Join-Path $staging $companion.Name
            # Store resources can carry EFS attributes. Copy the verified bytes,
            # not the source file attributes, into the managed executable cache.
            $inputStream = [IO.File]::OpenRead($companion.FullName)
            try {
                $outputStream = [IO.File]::Create($target)
                try { $inputStream.CopyTo($outputStream) }
                finally { $outputStream.Dispose() }
            }
            finally { $inputStream.Dispose() }
            if ((Get-AiCliDesktopEngineHash -Path $target) -ne (Get-AiCliDesktopEngineHash -Path $companion.FullName)) {
                throw "Desktop engine companion hash mismatch: $($companion.Name)"
            }
        }
        if ((Get-AiCliDesktopEngineHash -Path (Join-Path $staging 'codex.exe')) -ne $SourceHash) {
            throw 'Desktop engine staging hash mismatch.'
        }
        $version = if ($null -ne $VerifiedSourceVersion) { $VerifiedSourceVersion }
            else { Get-AiCliCodexCliVersion -Path (Join-Path $staging 'codex.exe') }
        if ($null -eq $version) { throw 'The installed Desktop engine has no valid OpenAI signature or version.' }
        if (-not (Test-Path -LiteralPath $destination)) {
            Move-Item -LiteralPath $staging -Destination $physicalDestination -ErrorAction Stop
            $staging = $null
        }
    }
    finally {
        try {
            if ($staging -and (Test-Path -LiteralPath $staging)) {
                Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction Stop
            }
        }
        finally { Exit-AiCliFileLock -Lock $publishLock }
    }
    if ((Get-AiCliDesktopEngineHash -Path $cachedEngine) -ne $SourceHash) {
        throw 'The staged Desktop engine did not retain the package bytes.'
    }
    return [pscustomobject]@{ FileName = $cachedEngine; Version = $version; Hash = $SourceHash }
}

function Remove-AiCliObsoleteUpstreamCache {
    [CmdletBinding()]
    param($Result, $Package, [string]$SourceHash, [string]$PackageName = 'OpenAI.Codex')

    $lock = $null
    try {
        $logicalRoot = Join-Path ([string](Get-AiCliAppPaths).LocalRoot) 'desktop\upstream'
        if (-not (Test-Path -LiteralPath $logicalRoot -PathType Container)) { return }
        $root = Resolve-AiCliPhysicalDirectory -Path $logicalRoot
        $lock = Enter-AiCliFileLock -TargetPath $root -TimeoutMs 250
        $samePackage = {
            $latest = @(Get-AppxPackage -Name $PackageName -ErrorAction Stop | Sort-Object Version -Descending)
            $latest.Count -gt 0 -and $latest[0].PackageFullName -ceq $Package.PackageFullName -and
                (Get-AiCliDesktopEngineHash -Path (Join-Path $latest[0].InstallLocation 'app\resources\codex.exe')) -ceq $SourceHash
        }
        $packageVerified = $false
        $expected = @('codex.exe', 'codex-code-mode-host.exe', 'codex-command-runner.exe',
            'codex-windows-sandbox-service.exe', 'codex-windows-sandbox-setup.exe')
        foreach ($directory in @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction Stop)) {
            # Staging uses this same lock, so a leftover seen here was interrupted.
            # A partial copy can never be used again; complete ones are verified first.
            $residual = $directory.Name -cmatch '^\.([a-f0-9]{64})\.[a-f0-9]{32}\.(retiring|tmp)$'
            $hash = if ($residual) { $Matches[1] } else { $directory.Name }
            if ($hash -cnotmatch '^[a-f0-9]{64}$' -or
                $hash -in @($SourceHash, $Result.ContentHash) -or
                ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            if (-not $packageVerified) {
                if (-not (& $samePackage)) { return }
                $packageVerified = $true
            }
            $retired = $directory.FullName
            $renamed = $false
            $deletionStarted = $false
            $handles = [Collections.Generic.List[IDisposable]]::new()
            try {
                $entries = @(Get-ChildItem -LiteralPath $directory.FullName -Force -ErrorAction Stop)
                $partial = $residual -and $entries.Count -lt 5
                $safe = ($partial -or $entries.Count -eq 5) -and @($entries | Where-Object { $_.PSIsContainer -or $_.Name -cnotin $expected }).Count -eq 0
                foreach ($item in @($directory) + $entries) {
                    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or
                        @(Get-Item -LiteralPath ('\\?\' + $item.FullName) -Stream * -ErrorAction Stop | Where-Object Stream -NE ':$DATA').Count) { $safe = $false; break }
                }
                if (-not $safe) { Write-AiCliLog -Level Debug -Message "Upstream cache retained: $($directory.Name) (unverified)."; continue }
                # Busy images are detected before renaming or expensive signature
                # checks, and are retried on the next refresh with the same source.
                foreach ($file in $entries) {
                    [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None).Dispose()
                }
                if (-not $partial) {
                    foreach ($file in $entries) {
                        if (-not (Test-AiCliOpenAICodexSignature -Path $file.FullName)) { $safe = $false; break }
                    }
                    if ((Get-AiCliDesktopEngineHash -Path (Join-Path $directory.FullName 'codex.exe')) -cne $hash) { $safe = $false }
                }
                if (-not $safe) {
                    Write-AiCliLog -Level Debug -Message "Upstream cache retained: $($directory.Name) (unverified)."
                    continue
                }
                $fresh = @(Get-ChildItem -LiteralPath $directory.FullName -Force -ErrorAction Stop)
                if ($fresh.Count -ne $entries.Count -or @($fresh | Where-Object { $_.PSIsContainer -or $_.Name -cnotin $expected -or ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) }).Count -or
                    -not (& $samePackage)) { continue }
                if (-not $residual) {
                    # Windows refuses the parent rename while these writable
                    # handles are held, so recheck, close, then rename under lock.
                    foreach ($file in $fresh) {
                        [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None).Dispose()
                    }
                    $retired = Join-Path $root ('.' + $hash + '.' + [Guid]::NewGuid().ToString('N') + '.retiring')
                    Rename-Item -LiteralPath $directory.FullName -NewName ([IO.Path]::GetFileName($retired)) -ErrorAction Stop
                    $renamed = $true
                }
                # A late image/open is caught before any deletion. Hold every
                # file through deletion, restoring the intact name on open failure.
                foreach ($file in $fresh) {
                    $handles.Add([IO.File]::Open((Join-Path $retired $file.Name), [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Delete))
                }
                $deletionStarted = $true
                Remove-Item -LiteralPath $retired -Recurse -Force -ErrorAction Stop
                Write-AiCliLog -Level Info -Message "Retired upstream cache: $($directory.Name)."
            }
            catch { Write-AiCliLog -Level $(if ($deletionStarted) { 'Warn' } else { 'Debug' }) -Message "Upstream cache retained: $($directory.Name); cleanup deferred." }
            finally {
                foreach ($handle in $handles) { $handle.Dispose() }
                if ($renamed -and -not $deletionStarted -and (Test-Path -LiteralPath $retired)) {
                    try { Rename-Item -LiteralPath $retired -NewName $directory.Name -ErrorAction Stop }
                    catch { Write-AiCliLog -Level Warn -Message "Upstream cache name could not be restored: $retired." }
                }
            }
        }
    }
    catch { Write-AiCliLog -Level Debug -Message 'Upstream cache retention deferred; inspection or lock unavailable.' }
    finally { Exit-AiCliFileLock -Lock $lock }
}

function Resolve-AiCliDesktopEngine {
    <#
    .SYNOPSIS
      Resolves a Desktop Codex executable that matches the registered AppX package.

    .DESCRIPTION
      The registered AppX package sets the minimum version. Prefer the newest
      verified official engine. For equal versions prefer an active complete
      package so its original companion programs and resources stay available.
    #>
    [CmdletBinding()]
    param([string]$PackageName = 'OpenAI.Codex')

    try {
        $packages = @(
            Get-AppxPackage -Name $PackageName -ErrorAction Stop |
                Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.InstallLocation) } |
                Sort-Object -Property Version -Descending
        )
    }
    catch { throw 'The installed Desktop package could not be inspected.' }

    if ($packages.Count -eq 0) { return Get-AiCliDesktopEngineFallback }
    $package = $packages[0]
    $sourceDirectory = Join-Path ([string]$package.InstallLocation) 'app\resources'
    $source = Join-Path $sourceDirectory 'codex.exe'
    $sourceHash = Get-AiCliDesktopEngineHash -Path $source
    if ([string]::IsNullOrWhiteSpace($sourceHash)) {
        throw 'The installed Desktop engine could not be read.'
    }
    $sourceVersion = Get-AiCliCodexCliVersion -Path $source
    $staged = $null
    if ($null -eq $sourceVersion) {
        $staged = Get-AiCliStagedAppxEngine -SourceDirectory $sourceDirectory -SourceHash $sourceHash
        $sourceVersion = $staged.Version
    }

    $active = $null
    foreach ($candidate in @(Get-AiCliActiveCodexPackages)) {
        $minimum = if ($null -eq $active) { $sourceVersion } else { $active.Version }
        $verified = Get-AiCliPackagedCodexCandidate -Root $candidate.Root -Resolution $candidate.Resolution `
            -ExpectedRelease $candidate.Release -MinimumVersion $minimum -NewerOnly:($null -ne $active)
        if ($null -ne $verified) { $active = $verified }
    }

    try {
        $localAppData = Get-AiCliKnownFolder -Name LocalAppData
        $officialCache = Join-Path $localAppData 'OpenAI\Codex\bin'
        $current = Get-AiCliOfficialCodexCacheCandidate `
            -OfficialCache $officialCache `
            -MinimumVersion $(if ($null -eq $active) { $sourceVersion } else { $active.Version }) `
            -PreferredHash $(if ($null -ne $active) { $active.Hash })
        if ($null -ne $current) {
            $resolution = if ($current.Hash -ceq $sourceHash) {
                'official-cache'
            }
            else {
                'official-cache-self-updated'
            }
            $result = New-AiCliDesktopEngineResult `
                -FileName $current.FileName `
                -Resolution $resolution `
                -ContentHash $current.Hash `
                -PackageFullName ([string]$package.PackageFullName) -Version $current.Version
            Remove-AiCliObsoleteUpstreamCache -Result $result -Package $package -SourceHash $sourceHash -PackageName $PackageName
            return $result
        }
    }
    catch {
        # A blocked or malformed official cache must not prevent a valid signed
        # package resource from being staged in the AICLI-owned cache below.
    }

    if ($null -ne $active) {
        $result = New-AiCliDesktopEngineResult -FileName $active.FileName -Resolution $active.Resolution `
            -ContentHash $active.Hash -PackageFullName ([string]$package.PackageFullName) -Version $active.Version
        Remove-AiCliObsoleteUpstreamCache -Result $result -Package $package -SourceHash $sourceHash -PackageName $PackageName
        return $result
    }

    if ($null -eq $staged) {
        $staged = Get-AiCliStagedAppxEngine -SourceDirectory $sourceDirectory -SourceHash $sourceHash `
            -VerifiedSourceVersion $sourceVersion
    }
    $result = New-AiCliDesktopEngineResult -FileName $staged.FileName -Resolution 'aicli-upstream-cache' `
        -ContentHash $sourceHash -PackageFullName ([string]$package.PackageFullName) -Version $staged.Version
    Remove-AiCliObsoleteUpstreamCache -Result $result -Package $package -SourceHash $sourceHash -PackageName $PackageName
    return $result
}
