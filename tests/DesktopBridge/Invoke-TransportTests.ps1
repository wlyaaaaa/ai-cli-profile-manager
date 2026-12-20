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
        [string]$FakeCodexPath,
        [string]$UpstreamOnlyPlanPath
    )

    BeforeAll {
        $script:BridgePath = [IO.Path]::GetFullPath($BridgePath)
        $script:FakeCodexPath = [IO.Path]::GetFullPath($FakeCodexPath)
        $script:UpstreamOnlyPlanPath = [IO.Path]::GetFullPath($UpstreamOnlyPlanPath)
        $script:PowerShellPath = (Get-Command pwsh -ErrorAction Stop).Source
        $script:Utf8NoBom = [Text.UTF8Encoding]::new($false)

        function New-DesktopBridgePlan {
            param(
                [Parameter(Mandatory)][string]$Root,
                [Parameter(Mandatory)][ValidateSet('--fake-app-server', '--fake-passthrough', '--fake-app-server-stuck')][string]$Mode,
                [ValidateSet('None', 'Valid', 'DeepSeek', 'Invalid')][string]$ModelState = 'None'
            )

            $codexHome = Join-Path $Root 'codex-home'
            New-Item -ItemType Directory -Path $codexHome -Force | Out-Null

            $models = @()
            if ($ModelState -eq 'Valid') {
                $models = @([ordered]@{
                    model = 'local-model'
                    providerId = 'aicli_ollama_local'
                    routeProviderId = 'aicli_desktop_local'
                    kind = 'local'
                    provider = [ordered]@{
                        name = 'Ollama'
                        base_url = 'http://127.0.0.1:11434/v1'
                        wire_api = 'responses'
                        requires_openai_auth = $false
                    }
                    catalogModel = [ordered]@{
                        slug = 'local-model'
                        display_name = 'Local Model'
                        description = 'Transport fixture model'
                        base_instructions = 'Use skills and tools from the model catalog.'
                        context_window = 4096
                        effective_context_window_percent = 95
                        default_reasoning_level = 'high'
                        supported_reasoning_levels = @([ordered]@{ effort = 'high'; description = 'High' })
                        input_modalities = @('text')
                        supports_personality = $false
                    }
                    catalogPath = Join-Path $codexHome 'catalog.json'
                    contextWindow = 4096
                    defaultEffort = 'high'
                })
            }
            elseif ($ModelState -eq 'DeepSeek') {
                $models = @([ordered]@{
                    profileId = 'codex-deepseek-flash'
                    model = 'deepseek-flash'
                    reasoningMode = 'deepseek'
                    providerId = 'aicli_deepseek_flash'
                    routeProviderId = 'aicli_deepseek_flash'
                    kind = 'cloud'
                    provider = [ordered]@{
                        name = 'DeepSeek Flash'
                        base_url = 'https://api.deepseek.com/v1'
                        wire_api = 'responses'
                        requires_openai_auth = $false
                    }
                    catalogModel = [ordered]@{
                        slug = 'deepseek-flash'
                        display_name = 'DeepSeek Flash'
                        description = 'DeepSeek transport fixture'
                        base_instructions = 'Keep public reasoning summaries visible.'
                        context_window = 1048576
                        effective_context_window_percent = 95
                        default_reasoning_level = 'max'
                        supported_reasoning_levels = @([ordered]@{ effort = 'max'; description = 'Max' })
                        input_modalities = @('text')
                        supports_personality = $false
                    }
                    catalogPath = Join-Path $codexHome 'deepseek-catalog.json'
                    contextWindow = 1048576
                    defaultEffort = 'max'
                })
            }
            elseif ($ModelState -eq 'Invalid') {
                $models = @([ordered]@{
                    model = 'broken-model'
                    providerId = 'aicli_ollama_broken'
                    provider = [ordered]@{}
                })
            }

            $plan = [ordered]@{
                schemaVersion = 1
                codexHome = $codexHome
                upstreamFileName = $script:PowerShellPath
                upstreamPrefixArgs = @('-NoProfile', '-File', $script:FakeCodexPath, $Mode)
                models = $models
            }
            $planPath = Join-Path $Root 'plan.json'
            $json = $plan | ConvertTo-Json -Depth 100 -Compress
            [IO.File]::WriteAllText($planPath, $json, $script:Utf8NoBom)
            return [pscustomobject]@{ Path = $planPath; CodexHome = $codexHome; Root = $Root }
        }

        function New-BridgeProcess {
            param(
                [Parameter(Mandatory)][string]$Executable,
                [Parameter(Mandatory)][AllowEmptyString()][string]$PlanPath,
                [Parameter(Mandatory)][string[]]$Arguments,
                [hashtable]$Environment = @{}
            )

            $startInfo = [Diagnostics.ProcessStartInfo]::new()
            $startInfo.FileName = $Executable
            $startInfo.UseShellExecute = $false
            $startInfo.RedirectStandardInput = $true
            $startInfo.RedirectStandardOutput = $true
            $startInfo.RedirectStandardError = $true
            $startInfo.StandardInputEncoding = $script:Utf8NoBom
            $startInfo.StandardOutputEncoding = $script:Utf8NoBom
            $startInfo.StandardErrorEncoding = $script:Utf8NoBom
            if ([string]::IsNullOrWhiteSpace($PlanPath)) {
                $null = $startInfo.Environment.Remove('AICLI_DESKTOP_PLAN_FILE')
            }
            else {
                $startInfo.Environment['AICLI_DESKTOP_PLAN_FILE'] = $PlanPath
            }
            foreach ($entry in $Environment.GetEnumerator()) {
                $startInfo.Environment[$entry.Key] = [string]$entry.Value
            }
            foreach ($argument in $Arguments) {
                $startInfo.ArgumentList.Add($argument)
            }

            $process = [Diagnostics.Process]::Start($startInfo)
            if ($null -eq $process) { throw 'Desktop bridge did not start.' }
            return $process
        }

        function Write-BridgeLine {
            param([Parameter(Mandatory)][Diagnostics.Process]$Process, [Parameter(Mandatory)][string]$Line)
            $Process.StandardInput.WriteLine($Line)
            $Process.StandardInput.Flush()
        }

        function Read-BridgeLine {
            param([Parameter(Mandatory)][Diagnostics.Process]$Process)
            $task = $Process.StandardOutput.ReadLineAsync()
            $line = $task.WaitAsync([TimeSpan]::FromSeconds(10)).GetAwaiter().GetResult()
            if ($null -eq $line) { throw 'Desktop bridge stdout closed before returning a JSON-RPC line.' }
            return $line
        }

        function Stop-BridgeProcess {
            param([Diagnostics.Process]$Process)
            if ($null -eq $Process) { return }
            try {
                if (-not $Process.HasExited) {
                    $Process.Kill($true)
                    $null = $Process.WaitForExit(5000)
                }
            }
            catch { }
            $Process.Dispose()
        }

        function New-TestRoot {
            $root = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            return $root
        }

        function Read-ProcessBytes {
            param([Parameter(Mandatory)][Diagnostics.Process]$Process)
            $capture = [IO.MemoryStream]::new()
            try {
                $copyTask = $Process.StandardOutput.BaseStream.CopyToAsync($capture)
                $null = $copyTask.WaitAsync([TimeSpan]::FromSeconds(10)).GetAwaiter().GetResult()
                return ,$capture.ToArray()
            }
            finally { $capture.Dispose() }
        }
    }

    Describe 'Codex desktop bridge stdio transport' {
        It 'records forwarded owner approvals only and closes them by request id or engine exit' {
            $root = New-TestRoot
            $plan = New-DesktopBridgePlan -Root $root -Mode '--fake-app-server' -ModelState Valid
            $events = Join-Path $root 'events.jsonl'
            [IO.File]::WriteAllText($events, '')
            $process = New-BridgeProcess -Executable $script:BridgePath -PlanPath $plan.Path -Arguments @('app-server', '--stdio') -Environment @{ EAGENT_AI_TURN_EVENTS = $events }
            try {
                $thread = [Guid]::NewGuid().ToString()
                $nativeParams = @{ threadId = $thread; mode = 'form'; serverName = 'codex_app'; _meta = @{ codex_approval_kind = 'mcp_tool_call'; tool_name = 'send_message_to_thread' }; command = 'keep-on-desktop' }
                $messages = @(
                    @{ id = 101; method = 'item/tool/requestUserInput'; params = $nativeParams }
                    @{ id = 102; method = 'mcpServer/elicitation/request'; params = $nativeParams }
                    @{ id = 103; method = 'item/commandExecution/requestApproval'; params = $nativeParams }
                    @{ method = 'serverRequest/resolved'; params = @{ threadId = $thread; requestId = 103 } }
                )
                Write-BridgeLine $process (@{ id = 20; method = 'test/approval-notices'; params = @{ messages = $messages } } | ConvertTo-Json -Depth 9 -Compress)
                foreach ($message in $messages) { (Read-BridgeLine $process | ConvertFrom-Json).method | Should -Be $message.method }
                (Read-BridgeLine $process | ConvertFrom-Json).result | Should -Be '1'
                $process.StandardInput.Close()
                $process.WaitForExit(5000) | Should -BeTrue
                $rows = @(Get-Content -LiteralPath $events | Where-Object { $_ } | ConvertFrom-Json)
                ($rows.action -join ',') | Should -Be 'wait,wait,reply,reply'
                $rows[1].question_id | Should -Be $rows[2].question_id
                $rows[0].question_id | Should -Be $rows[3].question_id
                (Get-Content -Raw -LiteralPath $events) | Should -Not -Match 'keep-on-desktop'
            } finally { Stop-BridgeProcess $process }
        }

        It 'routes app-server after global option values and hides internal replies while passing requests and server replies' {
            $root = New-TestRoot
            $plan = New-DesktopBridgePlan -Root $root -Mode '--fake-app-server' -ModelState Valid
            $expectedLinePath = Join-Path $root 'expected-ping.json'
            $process = $null
            try {
                $arguments = @(
                    '--config', 'model=local-model',
                    '--profile', 'desktop-test',
                    '-p', 'second-profile',
                    '--enable', 'feature-a',
                    '--disable=feature-b',
                    '--add-dir', (Join-Path $root 'directory with spaces'),
                    'app-server', '--config', '--print-startup-config',
                    '--startup-client-info', '--print-startup-config', '--stdio'
                )
                $process = New-BridgeProcess -Executable $script:BridgePath -PlanPath $plan.Path -Arguments $arguments -Environment @{
                    AICLI_TEST_EXPECTED_LINE_FILE = $expectedLinePath
                }

                Write-BridgeLine $process '{"id":"startup-check","method":"test/startup","params":{}}'
                $startup = (Read-BridgeLine $process) | ConvertFrom-Json
                $startup.result.startupInstructions | Should -Be 'Use skills and tools from the model catalog.'

                Write-BridgeLine $process '{"jsonrpc":"2.0","id":7,"method":"thread/resume","params":{"threadId":"thread-1"}}'
                $serverRequestLine = Read-BridgeLine $process
                $serverRequest = $serverRequestLine | ConvertFrom-Json
                $serverRequest.method | Should -Be 'server/need_input'
                $serverRequest.id | Should -Be 'server-need-client'

                $clientReply = '{"jsonrpc":"2.0","id":"server-need-client","result":{"accepted":true}}'
                Write-BridgeLine $process $clientReply
                $resumeLine = Read-BridgeLine $process
                $resume = $resumeLine | ConvertFrom-Json
                $resume.id | Should -Be 7
                $resume.result.modelProvider | Should -Be 'aicli_desktop_local'
                $resume.result.clientReplyRaw | Should -Be $clientReply

                $clientNotification = '{"jsonrpc":"2.0", "method":"client/notice", "params":{"text":"雪"}}'
                Write-BridgeLine $process $clientNotification
                $upstreamNotification = (Read-BridgeLine $process) | ConvertFrom-Json
                $upstreamNotification.method | Should -Be 'engine/notice'
                $upstreamNotification.params.receivedRaw | Should -Be $clientNotification

                $pingRequest = '{"jsonrpc":"2.0", "id":"id-雪", "method":"ping", "params":{"text":"雪"}}'
                Write-BridgeLine $process $pingRequest
                $pingLine = Read-BridgeLine $process
                $ping = $pingLine | ConvertFrom-Json
                $ping.id | Should -Be 'id-雪'
                $ping.result.echo | Should -Be 'pong'
                $ping.result.receivedRaw | Should -Be $pingRequest
                $pingLine | Should -Be (Get-Content -LiteralPath $expectedLinePath -Raw -Encoding utf8)

                $process.StandardInput.Close()
                $process.WaitForExit(10000) | Should -BeTrue
                $process.ExitCode | Should -Be 0
                $process.StandardError.ReadToEnd() | Should -Not -Match '__aicli_desktop_internal_'
            }
            finally { Stop-BridgeProcess $process }
        }

        It 'refreshes official membership without restarting or dropping managed models and pins pagination' {
            function Write-RefreshPlan([string]$Json) {
                # A background refresh can still hold the fixture open for reading.
                for ($attempt = 0; ; $attempt++) {
                    try { [IO.File]::WriteAllText($plan.Path, $Json, $script:Utf8NoBom); return }
                    catch [IO.IOException] {
                        if (($_.Exception.HResult -band 0xffff) -ne 32 -or $attempt -ge 10) { throw }
                        Start-Sleep -Milliseconds 20
                    }
                }
            }
            $root = New-TestRoot
            $plan = New-DesktopBridgePlan -Root $root -Mode '--fake-app-server' -ModelState Valid
            $data = Get-Content $plan.Path -Raw | ConvertFrom-Json -AsHashtable
            $official = $data.models[0].catalogModel | ConvertTo-Json -Depth 50 | ConvertFrom-Json -AsHashtable
            $official.slug = 'official-before'
            $official.display_name = 'Official Before'
            $data.upstreamModels = @($official)
            [IO.File]::WriteAllText($plan.Path, ($data | ConvertTo-Json -Depth 100 -Compress), $script:Utf8NoBom)
            $process = $null
            try {
                $process = New-BridgeProcess -Executable $script:BridgePath -PlanPath $plan.Path -Arguments @('app-server', '--stdio')
                $originalPid = $process.Id
                Write-BridgeLine $process '{"id":"old-page","method":"model/list","params":{"includeHidden":true,"limit":1}}'
                $before = Read-BridgeLine $process | ConvertFrom-Json
                $before.result.data[0].id | Should -Be 'official-before'
                $cursor = $before.result.nextCursor
                $cursor | Should -Not -BeNullOrEmpty

                $official.slug = 'official-after'
                $official.display_name = 'Official After'
                $hidden = $official | ConvertTo-Json -Depth 50 | ConvertFrom-Json -AsHashtable
                $hidden.slug = 'official-hidden'
                $hidden.visibility = 'hide'
                $data.upstreamModels = @($official, $hidden)
                $data.models = @() # refreshed official discovery cannot erase startup managed models
                Write-RefreshPlan ($data | ConvertTo-Json -Depth 100 -Compress)
                $until = [DateTime]::UtcNow.AddMinutes(2)
                do {
                    Write-BridgeLine $process '{"id":"new-page","method":"model/list","params":{"includeHidden":true}}'
                    $after = Read-BridgeLine $process | ConvertFrom-Json
                    if ($after.result.data.id -contains 'official-after') { break }
                    Start-Sleep -Milliseconds 250
                } while ([DateTime]::UtcNow -lt $until)
                $after.result.data.id | Should -Contain 'official-after'
                $after.result.data.id | Should -Contain 'official-hidden'
                $after.result.data.id | Should -Contain 'local-model'
                $after.result.data.id | Should -Not -Contain 'official-before'
                @($after.result.data).Count | Should -Be 3
                $after.result.nativeFutureMetadata | Should -Be 'unchanged'
                @($after.result.data | Where-Object id -eq 'local-model')[0].nativeFutureField.preserved | Should -BeTrue
                $process.Id | Should -Be $originalPid
                $process.HasExited | Should -BeFalse

                $request = @{id='old-next';method='model/list';params=@{includeHidden=$true;cursor=$cursor;limit=10}} | ConvertTo-Json -Compress
                Write-BridgeLine $process $request
                $oldNext = Read-BridgeLine $process | ConvertFrom-Json
                @($oldNext.result.data).Count | Should -Be 1
                $oldNext.result.data[0].id | Should -Be 'local-model'
                Write-BridgeLine $process '{"id":"visible","method":"model/list","params":{}}'
                $visible = Read-BridgeLine $process | ConvertFrom-Json
                $visible.result.data.id | Should -Not -Contain 'official-hidden'
                $visible.result.data.id | Should -Contain 'local-model'

                # Collision and corrupt/empty discovery preserve the last complete generation.
                foreach ($bad in @('collision', 'empty', 'corrupt')) {
                    if ($bad -eq 'corrupt') { $json = '{bad-json' }
                    else {
                        if ($bad -eq 'collision') { $official.slug = 'local-model'; $data.upstreamModels = @($official) }
                        else { $data.upstreamModels = @() }
                        $json = $data | ConvertTo-Json -Depth 100 -Compress
                    }
                    Write-RefreshPlan $json
                    Write-BridgeLine $process '{"id":"fallback","method":"model/list","params":{"includeHidden":true}}'
                    $fallback = Read-BridgeLine $process | ConvertFrom-Json
                    ($fallback.result.data | ConvertTo-Json -Depth 50 -Compress) | Should -Be ($after.result.data | ConvertTo-Json -Depth 50 -Compress)
                }
                Write-BridgeLine $process '{"id":"bad-cursor","method":"model/list","params":{"cursor":"invalid"}}'
                $invalid = Read-BridgeLine $process | ConvertFrom-Json
                $invalid.error.code | Should -Be -32602
                $process.StandardInput.Close()
                $process.WaitForExit(10000) | Should -BeTrue
                $process.ExitCode | Should -Be 0
            }
            finally { Stop-BridgeProcess $process }
        }

        It 'keeps ordinary account rate-limit exhaustion visible but does not hard-disable Desktop send' {
            $root = New-TestRoot
            $plan = New-DesktopBridgePlan -Root $root -Mode '--fake-app-server' -ModelState Valid
            $process = $null
            try {
                $process = New-BridgeProcess -Executable $script:BridgePath -PlanPath $plan.Path -Arguments @('app-server', '--stdio')

                Write-BridgeLine $process '{"jsonrpc":"2.0","id":"limits","method":"account/rateLimits/read","params":{}}'
                $notification = (Read-BridgeLine $process) | ConvertFrom-Json
                $notification.method | Should -Be 'account/rateLimits/updated'
                $notification.params.rateLimits.rateLimitReachedType | Should -BeNullOrEmpty
                $notification.params.rateLimits.primary.usedPercent | Should -Be 100
                $notification.params.rateLimits.spendControlReached | Should -BeFalse

                $response = (Read-BridgeLine $process) | ConvertFrom-Json
                $response.id | Should -Be 'limits'
                $response.result.rateLimits.rateLimitReachedType | Should -BeNullOrEmpty
                $response.result.rateLimits.primary.usedPercent | Should -Be 100
                $response.result.rateLimitsByLimitId.ordinary.rateLimitReachedType | Should -BeNullOrEmpty
                $response.result.rateLimitsByLimitId.workspace.rateLimitReachedType | Should -Be 'workspace_member_usage_limit_reached'

                $process.StandardInput.Close()
                $process.WaitForExit(10000) | Should -BeTrue
                $process.ExitCode | Should -Be 0
            }
            finally { Stop-BridgeProcess $process }
        }
        It 'keeps real DeepSeek summaries visible while structural reasoning bridges output gaps' {
            $root = New-TestRoot
            $plan = New-DesktopBridgePlan -Root $root -Mode '--fake-app-server' -ModelState DeepSeek
            $process = $null
            try {
                $process = New-BridgeProcess -Executable $script:BridgePath -PlanPath $plan.Path -Arguments @('app-server', '--stdio')

                Write-BridgeLine $process '{"jsonrpc":"2.0","id":"deep-start","method":"thread/start","params":{"model":"deepseek-flash","config":{}}}'
                $started = (Read-BridgeLine $process) | ConvertFrom-Json
                $started.id | Should -Be 'deep-start'
                $started.result.modelProvider | Should -Be 'aicli_deepseek_flash'
                $started.result.thread.id | Should -Be 'deep-thread'

                Write-BridgeLine $process '{"jsonrpc":"2.0","id":"deep-events","method":"test/deepseek-events","params":{}}'
                $events = @(1..22 | ForEach-Object { (Read-BridgeLine $process) | ConvertFrom-Json })

                $events[0].method | Should -Be 'item/started'
                $events[0].params.item.id | Should -Be 'reason-a'
                $events[1].method | Should -Be 'item/reasoning/summaryPartAdded'
                $events[1].params.itemId | Should -Be 'reason-a'
                $events[2].method | Should -Be 'item/reasoning/summaryTextDelta'
                $events[2].params.itemId | Should -Be 'reason-a'
                $events[2].params.delta | Should -Be '第一段思考'
                $events[3].method | Should -Be 'item/reasoning/summaryTextDelta'
                $events[3].params.itemId | Should -Be 'reason-a'

                $events[4].method | Should -Be 'item/completed'
                $events[4].params.item.id | Should -Be 'reason-a'
                $events[4].params.item.summary[0] | Should -Be '第一段完整思考'

                $events[5].method | Should -Be 'item/started'
                $events[5].params.item.id | Should -Be 'progress-a'
                $events[5].params.item.type | Should -Be 'agentMessage'
                $events[6].method | Should -Be 'item/started'
                $events[6].params.item.type | Should -Be 'reasoning'
                $keepAlive1 = [string]$events[6].params.item.id
                $keepAlive1 | Should -Match '^__aicli_deepseek_keepalive_'
                @($events[6].params.item.summary).Count | Should -Be 0
                @($events[6].params.item.content).Count | Should -Be 0
                $events[7].method | Should -Be 'item/agentMessage/delta'
                $events[8].method | Should -Be 'item/completed'
                $events[8].params.item.type | Should -Be 'agentMessage'

                $events[9].method | Should -Be 'item/started'
                $events[9].params.item.id | Should -Be 'reason-b'
                $events[10].method | Should -Be 'item/completed'
                $events[10].params.item.id | Should -Be $keepAlive1

                $events[11].method | Should -Be 'item/reasoning/summaryPartAdded'
                $events[11].params.itemId | Should -Be 'reason-b'
                $events[12].method | Should -Be 'item/reasoning/summaryTextDelta'
                $events[12].params.itemId | Should -Be 'reason-b'
                $events[12].params.delta | Should -Be '第二段思考'

                $events[13].method | Should -Be 'item/started'
                $events[13].params.item.type | Should -Be 'reasoning'
                $keepAlive2 = [string]$events[13].params.item.id
                $keepAlive2 | Should -Match '^__aicli_deepseek_keepalive_'
                $keepAlive2 | Should -Not -Be $keepAlive1
                $events[14].method | Should -Be 'item/completed'
                $events[14].params.item.id | Should -Be 'reason-b'
                $events[14].params.item.summary[0] | Should -Be '第二段思考'

                $events[15].method | Should -Be 'item/started'
                $events[15].params.item.id | Should -Be 'message-final'
                $events[15].params.item.text | Should -Be ''
                $events[16].method | Should -Be 'item/started'
                $events[16].params.item.type | Should -Be 'reasoning'
                $keepAlive3 = [string]$events[16].params.item.id
                $keepAlive3 | Should -Match '^__aicli_deepseek_keepalive_'
                $events[17].method | Should -Be 'item/completed'
                $events[17].params.item.id | Should -Be $keepAlive2
                $events[18].method | Should -Be 'item/completed'
                $events[18].params.item.id | Should -Be 'message-final'
                $events[18].params.item.text | Should -Be 'FINAL'
                $events[19].method | Should -Be 'item/completed'
                $events[19].params.item.id | Should -Be $keepAlive3
                $events[20].method | Should -Be 'turn/completed'
                $events[21].id | Should -Be 'deep-events'
                $events[21].result.ok | Should -BeTrue

                @($events | Where-Object { $_.method -eq 'item/reasoning/summaryTextDelta' -and $_.params.itemId -like '__aicli_deepseek_keepalive_*' }).Count | Should -Be 0

                $process.StandardInput.Close()
                $process.WaitForExit(10000) | Should -BeTrue
                $process.ExitCode | Should -Be 0
            }
            finally { Stop-BridgeProcess $process }
        }


        It 'routes an authorized OpenAI child through the OpenAI provider without leaking hidden child notifications' {
            $root = New-TestRoot
            $plan = New-DesktopBridgePlan -Root $root -Mode '--fake-app-server' -ModelState DeepSeek
            $resultPath = Join-Path $root 'openai-child-result.json'
            $process = $null
            try {
                $process = New-BridgeProcess -Executable $script:BridgePath -PlanPath $plan.Path -Arguments @('app-server', '--stdio') -Environment @{
                    AICLI_TEST_OPENAI_CHILD_RESULT_FILE = $resultPath
                    AICLI_TEST_OPENAI_CHILD_AGENT_TYPE = 'openai_child'
                    AICLI_TEST_OPENAI_CHILD_MODEL = 'gpt-6-luna'
                    AICLI_TEST_OPENAI_CHILD_EFFORT = 'high'
                }

                Write-BridgeLine $process '{"jsonrpc":"2.0","id":"openai-parent","method":"thread/start","params":{"model":"deepseek-flash","config":{}}}'
                $started = (Read-BridgeLine $process) | ConvertFrom-Json
                $started.id | Should -Be 'openai-parent'
                $started.result.modelProvider | Should -Be 'aicli_deepseek_flash'
                $started.result.openAiChildToolPresent | Should -BeTrue

                for ($attempt = 0; $attempt -lt 100 -and -not (Test-Path -LiteralPath $resultPath); $attempt++) {
                    Start-Sleep -Milliseconds 50
                }
                Test-Path -LiteralPath $resultPath | Should -BeTrue
                $toolReply = Get-Content -LiteralPath $resultPath -Raw -Encoding utf8 | ConvertFrom-Json
                $toolReply.id | Should -Be 'server-openai-child'
                $toolReply.result.success | Should -BeTrue
                $payload = $toolReply.result.contentItems[0].text | ConvertFrom-Json
                $payload.agent_type | Should -Be 'openai_child'
                $payload.model_provider | Should -Be 'openai'
                $payload.model | Should -Be 'gpt-6-luna'
                $payload.reasoning_effort | Should -Be 'high'
                $payload.final_text | Should -Be 'CHILD_OK'
                $payload.persistent | Should -BeTrue

                Write-BridgeLine $process '{"jsonrpc":"2.0","id":"after-child","method":"ping","params":{}}'
                $next = (Read-BridgeLine $process) | ConvertFrom-Json
                $next.id | Should -Be 'after-child'
                $next.result.echo | Should -Be 'pong'
            }
            finally { Stop-BridgeProcess $process }
        }

        It 'keeps a protected Astra OpenAI child durable and returns real host evidence fields' {
            $root = New-TestRoot
            $plan = New-DesktopBridgePlan -Root $root -Mode '--fake-app-server' -ModelState DeepSeek
            $resultPath = Join-Path $root 'astra-child-result.json'
            $process = $null
            try {
                $process = New-BridgeProcess -Executable $script:BridgePath -PlanPath $plan.Path -Arguments @('app-server', '--stdio') -Environment @{
                    AICLI_TEST_OPENAI_CHILD_RESULT_FILE = $resultPath
                    AICLI_TEST_OPENAI_CHILD_AGENT_TYPE = 'gpt6_astra_high_protected_judgment'
                    AICLI_TEST_OPENAI_CHILD_MODEL = 'gpt-6-astra'
                    # The evidence fields are under test here, not this PC's model succession.
                    AICLI_MODEL_ROUTING_PROVIDER = ''
                    AICLI_TEST_OPENAI_CHILD_EFFORT = 'high'
                }

                Write-BridgeLine $process '{"jsonrpc":"2.0","id":"astra-parent","method":"thread/start","params":{"model":"deepseek-flash","config":{}}}'
                $started = (Read-BridgeLine $process) | ConvertFrom-Json
                $started.result.openAiChildToolPresent | Should -BeTrue

                for ($attempt = 0; $attempt -lt 100 -and -not (Test-Path -LiteralPath $resultPath); $attempt++) {
                    Start-Sleep -Milliseconds 50
                }
                Test-Path -LiteralPath $resultPath | Should -BeTrue
                $toolReply = Get-Content -LiteralPath $resultPath -Raw -Encoding utf8 | ConvertFrom-Json
                $toolReply.result.success | Should -BeTrue
                $payload = $toolReply.result.contentItems[0].text | ConvertFrom-Json
                $payload.agent_type | Should -Be 'gpt6_astra_high_protected_judgment'
                $payload.model_provider | Should -Be 'openai'
                $payload.model | Should -Be 'gpt-6-astra'
                $payload.reasoning_effort | Should -Be 'high'
                $payload.persistent | Should -BeTrue
                $payload.transcript_path | Should -Be 'E:\fixture\rollout-protected.jsonl'
                $payload.host_event.turn_id | Should -Be 'openai-child-turn'
                $payload.host_event.transcript_path | Should -Be 'E:\fixture\rollout-protected.jsonl'
            }
            finally { Stop-BridgeProcess $process }
        }
        It 'passes one-shot command bytes, full arguments and upstream exit code unchanged: <Label>' -TestCases @(
            @{ Label = 'version'; Arguments = @('--version') }
            @{ Label = 'startup config'; Arguments = @('app-server', '--print-startup-config', '--startup-client-info', '{"client":"雪"}') }
            @{ Label = 'startup sign-out'; Arguments = @('app-server', '--startup-sign-out', '--startup-client-info', '{"flag":"--print-startup-config"}', '--print-startup-config') }
        ) {
            param($Arguments)
            $root = New-TestRoot
            $plan = New-DesktopBridgePlan -Root $root -Mode '--fake-passthrough' -ModelState Valid
            $argsFile = Join-Path $root 'args.json'
            $process = $null
            try {
                $process = New-BridgeProcess -Executable $script:BridgePath -PlanPath $plan.Path -Arguments $Arguments -Environment @{
                    AICLI_TEST_ARGS_FILE = $argsFile
                }
                $payload = [byte[]]@(0x00, 0xff, 0x0a, 0x0d, 0x80, 0x41, 0xe9)
                $process.StandardInput.BaseStream.Write($payload, 0, $payload.Length)
                $process.StandardInput.Close()
                $output = Read-ProcessBytes $process
                $process.WaitForExit(10000) | Should -BeTrue
                [Convert]::ToBase64String($output) | Should -Be ([Convert]::ToBase64String($payload))
                $process.ExitCode | Should -Be 23
                $capturedArgs = Get-Content -LiteralPath $argsFile -Raw -Encoding utf8 | ConvertFrom-Json
                ConvertTo-Json -InputObject @($capturedArgs.args) -Compress | Should -Be (ConvertTo-Json -InputObject @($Arguments) -Compress)
            }
            finally { Stop-BridgeProcess $process }
        }

        It 'keeps debug app-server transparent because debug is the first subcommand' {
            $root = New-TestRoot
            $plan = New-DesktopBridgePlan -Root $root -Mode '--fake-passthrough'
            $argsFile = Join-Path $root 'args.json'
            $process = $null
            try {
                $process = New-BridgeProcess -Executable $script:BridgePath -PlanPath $plan.Path -Arguments @('debug', 'app-server') -Environment @{
                    AICLI_TEST_ARGS_FILE = $argsFile
                }
                $payload = [byte[]]@(0x00, 0xf1, 0x0a, 0x42)
                $process.StandardInput.BaseStream.Write($payload, 0, $payload.Length)
                $process.StandardInput.Close()
                $output = Read-ProcessBytes $process
                $process.WaitForExit(10000) | Should -BeTrue
                [Convert]::ToBase64String($output) | Should -Be ([Convert]::ToBase64String($payload))
                $process.ExitCode | Should -Be 23
                $capturedArgs = Get-Content -LiteralPath $argsFile -Raw -Encoding utf8 | ConvertFrom-Json
                @($capturedArgs.args).Count | Should -Be 2
                $capturedArgs.args[0] | Should -Be 'debug'
                $capturedArgs.args[1] | Should -Be 'app-server'
            }
            finally { Stop-BridgeProcess $process }
        }

        It 'keeps one-shot plans separate from full model startup: <Label>' -TestCases @(
            @{ Label = 'version'; Arguments = @('--version') }
            @{ Label = 'full plan failure'; Arguments = @('app-server', '--stdio'); FullPlanFailure = $true }
        ) {
            param($Arguments, [bool]$FullPlanFailure = $false)
            $root = New-TestRoot
            $bridgeCopyRoot = Join-Path $root 'bridge-copy'
            $bridgeDirectory = Join-Path $bridgeCopyRoot 'debug'
            New-Item -ItemType Directory -Path $bridgeDirectory -Force | Out-Null
            $sourceDirectory = Split-Path -Parent $script:BridgePath
            Get-ChildItem -LiteralPath $sourceDirectory -File | Copy-Item -Destination $bridgeDirectory

            $planScript = Join-Path $bridgeCopyRoot 'GetDesktopModelPlan.ps1'
            Copy-Item -LiteralPath $script:UpstreamOnlyPlanPath -Destination $planScript
            $codexHome = Join-Path $root 'upstream-only-home'
            New-Item -ItemType Directory -Path $codexHome -Force | Out-Null
            $argsFile = Join-Path $root 'args.json'
            $process = $null
            try {
                $process = New-BridgeProcess -Executable (Join-Path $bridgeDirectory (Split-Path -Leaf $script:BridgePath)) -PlanPath '' -Arguments $Arguments -Environment @{
                    AICLI_TEST_PLAN_HOME = $codexHome
                    AICLI_TEST_PLAN_PWSH = $script:PowerShellPath
                    AICLI_TEST_FAKE_CODEX_SCRIPT = $script:FakeCodexPath
                    AICLI_TEST_ARGS_FILE = $argsFile
                }
                if ($FullPlanFailure) {
                    $process.StandardInput.Close()
                    $process.WaitForExit(15000) | Should -BeTrue
                    $process.ExitCode | Should -Be 1
                    $process.StandardOutput.ReadToEnd() | Should -BeNullOrEmpty
                    $process.StandardError.ReadToEnd() | Should -Match 'full model launch plan'
                    Test-Path -LiteralPath $argsFile | Should -BeFalse
                    return
                }
                $payload = [byte[]]@(0x51, 0x00, 0xfe, 0x0a)
                $process.StandardInput.BaseStream.Write($payload, 0, $payload.Length)
                $process.StandardInput.Close()
                $output = Read-ProcessBytes $process
                $process.WaitForExit(15000) | Should -BeTrue
                [Convert]::ToBase64String($output) | Should -Be ([Convert]::ToBase64String($payload))
                $process.ExitCode | Should -Be 23
                $process.StandardError.ReadToEnd() | Should -Not -Match 'Local desktop model discovery failed'
            }
            finally { Stop-BridgeProcess $process }
        }

        It 'fails before starting upstream when configured model routing is invalid' {
            $root = New-TestRoot
            $plan = New-DesktopBridgePlan -Root $root -Mode '--fake-passthrough' -ModelState Invalid
            $argsFile = Join-Path $root 'args.json'
            $process = $null
            try {
                $process = New-BridgeProcess -Executable $script:BridgePath -PlanPath $plan.Path -Arguments @('app-server') -Environment @{
                    AICLI_TEST_ARGS_FILE = $argsFile
                }
                $process.StandardInput.Close()
                $process.WaitForExit(10000) | Should -BeTrue
                $process.ExitCode | Should -Be 1
                $process.StandardOutput.ReadToEnd() | Should -BeNullOrEmpty
                $process.StandardError.ReadToEnd() | Should -Match 'app-server transport failed'
                Test-Path -LiteralPath $argsFile | Should -BeFalse
            }
            finally { Stop-BridgeProcess $process }
        }

        It 'closes a descendant process when the app-server client reaches EOF' {
            $root = New-TestRoot
            $plan = New-DesktopBridgePlan -Root $root -Mode '--fake-app-server-stuck'
            $pidPath = Join-Path $root 'child.pid'
            $process = $null
            try {
                $process = New-BridgeProcess -Executable $script:BridgePath -PlanPath $plan.Path -Arguments @('app-server') -Environment @{
                    AICLI_TEST_CHILD_PID_FILE = $pidPath
                }
                $process.StandardInput.Close()
                $process.WaitForExit(12000) | Should -BeTrue
                Test-Path -LiteralPath $pidPath | Should -BeTrue
                $childPid = [int](Get-Content -LiteralPath $pidPath -Raw)
                $childExited = $false
                for ($attempt = 0; $attempt -lt 50; $attempt++) {
                    try {
                        $child = [Diagnostics.Process]::GetProcessById($childPid)
                        try { if ($child.HasExited) { $childExited = $true; break } }
                        finally { $child.Dispose() }
                    }
                    catch [ArgumentException] { $childExited = $true; break }
                    Start-Sleep -Milliseconds 100
                }
                $childExited | Should -BeTrue
            }
            finally { Stop-BridgeProcess $process }
        }
    }
}

$container = New-PesterContainer -ScriptBlock $testContainer -Data @{
    BridgePath = [IO.Path]::GetFullPath($BridgePath)
    FakeCodexPath = Join-Path $PSScriptRoot 'transport-fixtures/FakeCodex.ps1'
    UpstreamOnlyPlanPath = Join-Path $PSScriptRoot 'transport-fixtures/UpstreamOnlyPlan.ps1'
}
Invoke-Pester -Container $container -CI
