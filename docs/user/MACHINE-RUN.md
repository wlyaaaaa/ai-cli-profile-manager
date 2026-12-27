# Codex harness 与 machine run

## 不启动模型的参数预检

用 `aicli profile list` 查看当前配置。把下文的 `$profileId` 设为已启用的配置 ID，`$workspace` 设为已有的工作目录。需要后台运行或在原会话续作时，选用 Codex 配置。

```powershell
aicli run start $profileId --project $workspace --stdin --json --watchdog-only --timeout-seconds 900 --dry-run
```

`--dry-run` 不等待或读取 stdin，不创建运行目录、恢复任务或事件文件，也不调用模型。返回 `aicli.machine-run-preflight.v1`，明确实际模型、Profile、模块版本/位置、策略与预算。它验证的是配置和接口，`authenticationChecked=false`、`liveAcceptance=not_checked`，不是凭据可用性或能力实测证明。

当前 Codex machine 接口使用 `danger-full-access`，拒绝其他策略。非 Codex runner 默认以 `danger-full-access` 在宿主上普通执行，网络正常；显式选择 `read-only` / `workspace-write` 时才使用禁网的外层 Codex 沙箱。非 Codex runner 不支持 Codex 恢复专用 `--event-file`。工具调用者应传结构化参数，不再拼接 `exec --disable plugins` 或原生 `--image`。原生图片当前不属于该机器入口支持能力。

## 启动和续作 Codex 任务

由上层 AI 或程序选择配置并将任务正文放入 `$task`。`aicli run` 调用原生智能体，不自动改用其他配置。下面的启动和能力验证命令会实际调用模型。`$eventFile` 指向工作目录外的全新 `.jsonl` 文件，使用绝对路径，父目录须已存在。无需记录事件时，去掉 `--event-file` 整行。

将 `$runId` 设为启动回执中的 `run.recoveryRunId`。接手时先查 `status`，看 `recovery.status` 和 `recovery.resumeSupported`。任务中断或暂停且支持恢复时，用 `resume` 继续。取消任务时才用 `abort`。

```powershell
$task | aicli run start $profileId `
  --project $workspace `
  --stdin --json --background `
  --event-file $eventFile `
  --timeout-seconds 900 `
  --max-steps 30 `
  --max-tool-calls 120

aicli run status $runId --json
aicli run resume $runId --json --background
aicli run abort $runId --json

# 显式验证 exact Profile 的真实 Agent 能力（不是 CACB 重跑）
aicli test $profileId --live --level agent --yes --json
```

下表列举配置示例。若当前机器停用了 Ollama，相关配置不会列出，指定其 ID 运行也会被拒绝。

| Profile | 智能体 | 端点/模型 |
| --- | --- | --- |
| `codex-qwen3-7-max-paygo` | Codex CLI（百炼 Workspace） | Responses / `qwen3.7-max-2026-06-08` / requested `max` → effective `xhigh` |
| `codex-qwen3-8-max-paygo` | Codex CLI（百炼 Workspace） | Responses / `qwen3.8-max-0902` / requested `max` → effective `xhigh` |
| `codex-deepseek-flash` | Codex CLI | Responses / `deepseek-flash` / 自动升级 Flash / 1M / `max` |
| `codex-deepseek-v4-pro` | Codex CLI | Responses / `deepseek-v4-pro` / Pro 0813 / 1M / `max` |
| `codex-ollama-main` | Codex CLI | `127.0.0.1:32100` / `qwen3.8-27b:256k` / 262144 / `max` |
| `codex-ollama-review` | Codex CLI | `127.0.0.1:32100` / `qwen3.6-35b:256k` / 262144 / `max` |
| `codex-ollama-qwen3-8-27b` | Codex CLI | `127.0.0.1:32100` / `qwen3.8-27b:256k` / 262144 / `max` |
| `claude-ollama-main` | Claude Code | `qwen3.8-27b:256k`；MAX/AUTO 262144（Claude Code 2.1.193+） |
| `qwen-code-ollama-main` | Qwen Code | 同上 |
| `opencode-ollama-main` | OpenCode | 同上；262144 context/input / 32768 output / 20000 compaction reserve |
| `opencode-ollama-qwen3-8-27b` | OpenCode | 同一 256K 运行标签/权重；262144 context/input / 32768 output / 20000 compaction reserve |

安全边界：

- 调用接口只从 stdin 接收任务正文，不把正文放入 argv、环境变量、工作区或临时任务文件。返回值是一个 JSON envelope。
- `run start/resume/status/abort` 是稳定的恢复控制面。`--background` 只用于 `start` 或 `resume`，立即返回 run id；首次任务通过仅当前 Windows 用户可连接的命名管道交给隐藏控制器，正文不写入恢复状态。同步形式保留给简单调用。
- 每个 Codex run 在 `%LOCALAPPDATA%\AiCliProfileManager\state\recoverable-runs\<run-id>` 保存独立持久 `CODEX_HOME`、带 `stateHash` 的状态、前向 hash-chain journal，以及按 attempt 不可变的 `.events.jsonl` / `.receipt.json`。检测到重写、孤儿、重复 sequence、迟到终态或哈希漂移后 `resumeSupported=false`。
- 瞬态 upstream/process/stream 错误可在同一控制器内自动 exact-resume，最多 3 次。额度/会话预算只依据 app-server 公开 `codexErrorInfo` 进入 `quota_paused`，不消耗恢复次数；硬预算、用户 abort、上下文超限、认证/策略/沙箱错误、协议结构错误不重试。显式 `--level agent` 直接复用此控制器，在全新临时目录运行确定性文件任务，并以独立 verifier 而非模型自述判定通过。
- `accounting` 分开 wall time、已验证 attempt active time、quota pause、重复 continuation 字节、累计 provider usage 与恢复差分。控制器丢失的分段无法证明精确 active duration 时，`activeAttemptEvidence=partial-after-controller-loss`，不用 0 或 wall time 伪装模型有效工作时间。
- 重启或控制器消失后，`status` 先等待旧事件 writer 关闭，再对账最后分段。`resume` 必须调用真实 `thread/resume`，并现场回读同一 thread/session、workspace、Profile fingerprint、model/provider、requested/effective effort、CLI 与五项完全访问权限。任何字段变化或恢复成新 thread 都失败关闭；调用方必须创建新 workspace/new attempt 全量重跑，旧 partial 永不合并。
- **所有当前和未来 Codex 模型一律完全访问。** AICLI 在 `thread/start` 与 `turn/start` 都选择命名权限 `permissions=:danger-full-access`；规则按 `engine=codex` 生效，不维护模型 allowlist。省略 `--sandbox-policy` 时自动选择全访问；显式传 `read-only` / `workspace-write` 会失败关闭，不能静默降权。
- `approvalPolicy=never` 表示 harness 不等待权限弹窗；它不会缩小 `danger-full-access`，也不能被描述成沙箱或只读隔离。调用方应只传可信工作区与任务，并对可能产生的全部本机副作用负责。
- 所有当前和未来 Codex harness 默认在 `thread/start.dynamicTools` 注册受管函数 `public_web_search`；无需按模型逐项登记。它只访问固定的 `https://cn.bing.com/search` RSS，拒绝重定向、Cookie、模型指定 URL/Header/Key，并将结果标为不可信公共文本。Windows 系统代理仅用于固定 HTTPS 出口且不带默认凭据。显式 `--no-web-search` 可关闭本次 run；不会改变 `danger-full-access` 权限。
- 运行时身份是独立硬门：app-server 的 `thread/start` 结果必须提供 exact actual model、modelProvider、CLI version、`activePermissionProfile=:danger-full-access` 与 `sandbox.type=dangerFullAccess`；公开回执同时必须证明 `requested_policy=danger-full-access`。缺失、错配或随后收到 `model/rerouted` 时整次 run 失败。
- `codex-deepseek-flash` 只允许官方自动升级 ID `deepseek-flash`；`codex-deepseek-v4-pro` 只允许 `deepseek-v4-pro` 且仅作为 CLI-only Profile。旧 `codex-deepseek` / `deepseek-v4-flash` 失败关闭。Qwen3.7 Max 06-08 与 Qwen3.8 Max 各自只允许自己的 Workspace paygo route。Qwen、GLM、DeepSeek 的 Key 从密码中心按厂商即时交付，仅以 `env_key` 对应环境变量注入目标 Codex 子进程，不进入参数或模型目录。同厂商显式换模型不重新录入或复制 Key；exact 预设身份仍保留。
- 除 `codex-qwen3-7-max-paygo` → exact 06-08 外，Qwen3.7 Max/Plus 的 Cloud Agent route、Profile、目录和导入入口均已退役；旧身份记录不能通过 native model/fallback 参数恢复。
- 本地 Ollama 的 Codex harness 同样使用全访问；LocalGpuBroker 的 lease/capability 绑定仍负责证明请求确实命中 exact 本地模型，但不再被表述为文件系统权限沙箱。
- machine child 的父环境从 Windows、PowerShell、Node/TLS 运行所需的 allowlist 重建，不继承完整父环境或调试变量。受管运行计划仍可通过 `EnvironmentDelta` 显式注入目标 Profile 必需的 Provider/运行时变量，因此调用方不得把无关变量放入该显式增量。
- 官方云端 Codex 可恢复 run 同时忽略用户配置和规则。run 独占的持久 `CODEX_HOME` 只复制现有 `auth.json`，不需要付费 API Key；不会复制用户 `config.toml`、rules、skills 或其他 sessions/history。状态终态后保留它是为了证据与显式恢复判断，不得当作通用聊天历史库。
- Codex harness 本来就是全访问，因此应传入隔离 worktree 或暂存目录；canonical raw 数据和无关秘密应保留在边界外。AICLI 不自动 fallback 到另一个 Profile。
- 非 Codex runner 在宿主模式下仍使用一次性运行根和临时配置，重定向 TEMP/TMP，并保留步数预算、超时、进程树清理和凭据输出过滤。只有 `workspace-write` 的运行根放在工作区，其余策略放在系统临时目录；结束后清理。
- Qwen Code/OpenCode 是 machine-only，参数和临时配置按机器模式生成；交互式 `start` 会拒绝这两个 Profile。
- OpenCode 的 inline 配置只启用 `aicli_ollama`，主/小/压缩模型都固定为当前 exact Profile 的模型；`opencode-ollama-main` 使用 `qwen3.8-27b:256k`，`opencode-ollama-qwen3-8-27b` 使用固定 256K 运行标签。两者显式 `auto=true`、`prune=false`、20000 reserve、最近 4 轮/16384 token 原样保留。`agent.build.steps=maxSteps` 只是上游软收尾，`maxToolCalls` 仍未获得硬映射，不能标成 AICLI `hard`。
- OpenCode 的 XDG config/data/cache/state 位于一次性 `.aicli-runtime-*` 并在结束时清理，所以 session summary/checkpoint 不能跨 run 继承。一个 run 只做一个里程碑；压缩前把目标与验收、约束/授权/owner、规则与关键文件、改动和脏改动归属、决定、测试/Live 缺口、阻塞与下一步写入项目已有状态，再开新 run。自动压缩后把摘要当线索，重读项目规则（`AGENTS.md`/`CLAUDE.md`）、状态文件和 `git status` / `git diff`；不得建立第二事实源。
- Codex harness 以 npm `codex-cli 0.147.0` 为当前最低身份验证基线，由内部桥使用 app-server JSON-RPC v2 的 `thread/start`、`turn/start` 与通知流。CLI 更新后默认尝试运行，但每次仍严格验证初始化、actual identity、全访问权限、通知 allowlist、thread/turn 归属、item 生命周期、成功轮次 `status=completed` 和清理结果；必要协议缺失、结构漂移、歧义事件或清理不可靠就明确失败。
- Codex 的 `max-steps` 采用 `distinct-non-output-thread-item-v2`：统计不同的推理、计划、工具、压缩等非输出 ThreadItem；公开 `agentMessage` 增量和最终消息不占用行动步骤，避免“一边汇报”挤掉实际执行预算。`max-tool-calls` 仍统计命令、文件、MCP、collab、web 等工具项；墙钟、输出上限和事件安全门也保持独立。machine run 逐行解析桥接后的安全事件并硬执行，越限会终止桥、app-server 和全部后代进程。
- 有界 machine run 显式关闭 Codex `multi_agent` / `multi_agent_v2`，避免一次 collab 调用在事件边界后隐藏未计数的子智能体工具循环；若仍出现 collab 事件，会先计为一次工具调用，再按配置不变量失效而失败关闭。
- Codex 输出采用版本化的 `eventProjection=codex-public-v1`：公开 `agentMessage` 增量会先按短语聚合，再投影为 `output.delta`；对模型目录明确声明支持的公开 reasoning summary，`item/reasoning/summaryTextDelta` 会独立投影为有界 `reasoning.summary.delta`，不混入回答草稿。公开进度、粗粒度工具事件和最终结果可见。隐藏 reasoning 正文、命令正文、工具输入输出和原始 stderr 只在内存中识别后丢弃，不进入 JSON envelope 或事件文件。
- Codex 的 `turn.failed` 与最终非零进程退出是当前 attempt 的终态失败。桥只把公开 `codexErrorInfo` 映射成封闭的额度、瞬态或结构性代码；错误正文和原始 stderr 不进入公开回执或事件文件。只有额度暂停或明确瞬态错误能触发同 thread 恢复。顶层 `error` 和 `item.type=error` 仍只作为待确认观察：其后同时出现公开 final、`turn.completed` 且进程 exit 0 才算本 attempt 成功。
- 最终 JSON envelope 的 `run.usage` 只投影上游明确提供的安全字段。Codex app-server 桥接把同一完整快照中的 `tokenUsage.total` 投影为当前持久 thread 的累计 `input_tokens` / `cached_input_tokens` / `output_tokens` / `reasoning_output_tokens` / `total_tokens`。恢复账本的 `providerUsage` 只保留最新累计快照，`initialAttemptUsage` 保存首次快照，`recoveryAttemptUsage` 只累加相邻单调快照的差值；计数回退会失败关闭，绝不把累计快照再次求和。累计字段缺失或无效时省略，不回退到 `tokenUsage.last` 冒充累计值。`current_context_tokens` 与 `context_window_tokens` 仍只取 `last.totalTokens` 和 `modelContextWindow`，不按字符数或配置上限估算。缓存 Token 是输入子集，不再次加入总计；推理输出保持独立。费用没有供应商回执时明确为 unavailable。
- Codex 同步回执的 `stdout` 优先保留最后一条非空公开消息。超过 `--max-output-chars` 时，先舍去早先的进度，必要时省去线程头，线程号仍可从 `threadId` 读取。若最后一条消息单独编码成 JSON 仍超限，回执标记 `outputTruncated=true` 且不返回旧进度充当结果。只交文件的任务可正常静默完成，仍按任务约定核实产物。
- `--event-file` 是可选的机器观察 side-channel，必须是父目录已存在、位于模型工作区之外的绝对 `.jsonl` 路径。并行任务各用独立路径。新 run 要求起始游标为 0，之后各恢复 attempt 按同一单调 sequence 追加；AICLI 不覆盖旧段。`aicli version --json` 可用于无模型调用的 `aicli.recoverable-run.v1` 能力探测。
- side-channel 只投影线程/轮次、`reasoning.activity` 活动状态、模型明确公开且有界的 `reasoning.summary.delta`、粗粒度工具类型与状态、限制/失败状态、有界公开 agent message，以及真实上下文信号。受管搜索固定投影 `tool.activity` / `item_type=web_search`、`tool_name=public_web_search`、`search_provider=bing-rss-v1`、状态与计数；查询和结果正文永不进入事件。`context.usage.updated` 只含 `current_tokens` / `context_window_tokens`；`context.compaction.completed` 只含 `status` / 单调的 `compaction_count`。压缩信号来自 app-server `contextCompaction` item，不从消息长度或历史记录推断。
- app-server 原始通知只在内存中按封闭 allowlist 识别，并逐条绑定当前 thread / turn。只有 `item/reasoning/summaryTextDelta` 的显式公开摘要会进入 `reasoning.summary.delta`；raw `item/reasoning/textDelta` 与结构未知的 `summaryPartAdded` 始终丢弃。0.145 的 `subAgentActivity` 是 completion-only 点事件，只允许首次 `item/completed`；其他受支持 item 必须按同一 ID、同一类型严格 started → completed。真实复测确认 Codex CLI 0.145 和 0.147 会在连续公开进度时留下多个 started `agentMessage`，但仍随后闭合同轮次的非空 final；因此仅允许把全部早于该 final 的消息 orphan 标记为 superseded。该兼容按严格事件形态而非版本号生效，后续保持同一结构的高版本可直接使用；没有后续公开 final、final 之后仍有 orphan，或出现 reasoning/命令/文件/工具等非消息 orphan 时仍明确失败。任务 prompt、raw reasoning、命令、工具输入输出、压缩前后 history、文件内容、环境变量、秘密和原始 stderr 都不会进入 JSON envelope 或事件文件；观察器可将有明确字段标识的 summary 显示为“公开工作思路”，但不能标注为原始思维链。
- 结束时桥接器主动终止并确认 app-server 完整进程树；若 app-server 提前退出或无法确认完整清理，会向父进程发出安全的 `cleanup.failed` 内部信号并把整次 run 判为失败，不能用成功的 bridge 退出掩盖孤儿进程。
- 最终回执通过 `machineEventProjection`、`machineEventStatus` 与 `machineEventCount` 标明观察级别。事件写入失败时状态为 `degraded`，已完成的模型结果不会被重跑；调用方也不得用失败后的自动重试制造重复副作用。
- JSONL 事件类型使用封闭 allowlist。未知事件、未知 item、持续输出超过墙钟或无法确认完整进程树终止时，`limitEnforcement` 会失败关闭；回执用 `limitUsage`、`limitHit`、`cleanupConfirmed` 与 `stepDefinition` 说明原因。
- 其他 CLI 只有在自身回执能证明相同硬边界时才可被上层当作有限预算 runner；`upstream` 或 `not-enforced` 不能冒充 `hard`。
- CLI 更新不应直接等同于受管 machine runtime 晋升。应先校验包内可执行文件与资源闭包、版本/协议、actual identity、全访问权限对象和少量 smoke，再按当前版本与 Profile 指纹重新验收。

当前源码版本见[模块 Manifest](../../src/AiCliProfileManager/AiCliProfileManager.psd1)，安装版本用 `aicli version --json` 回读；已有接口包含 exact Qwen3.7 06-08/Qwen3.8/DeepSeek/local Codex Profile、Qwen3.8-27B 256K Codex/OpenCode Profile、MAX 映射、统一 `danger-full-access`、actual identity/no-reroute、同 thread 持久恢复、后台控制面、独立 verifier Agent 验收，以及同一未完成 item 的幂等 `item/started` 兼容。源代码验收必须明确使用仓库入口并在回执中保留来源；正式安装/晋升前，不得把 source 结果宣称为 installed 或 runtime current。

2026-07-29 的 Spark 源代码入口真实任务证明工作区写权限已生效；但 `code_repair` 在硬上限 `maxSteps=80` 下到达 `81/80` 并终止，确定性得分为 `2/9`。这属于模型/Agent 能力验收不通过，不是权限链仍然只读，也不应通过重复复测改变结论。

产品边界：aicli 只启动、约束并在 exact identity 闭合时恢复同一 thread，不判断低级模型是否胜任，也不在额度、限流或失败时 fallback 到其他 Profile/model/thread。上层模型应给出确定性验收器，依据最终文件、exit code、墙钟时间和结果回执裁决；若必须新建 attempt，使用新工作区从头执行并保留两份回执，旧 partial 不得并入结果。可以持续读取上述安全公共事件，但不要读取、保存或伪装隐藏思考流。

上下文边界：原生 ChatGPT + Codex 保持上游默认。第三方模型不要为省上下文提前手动 `/compact`；达到配置阈值的自动压缩与上游溢出保护照常保留。各引擎的窗口、阈值、未知型号处理及压缩前后接续要求统一见[维护契约](../maintainer/项目设计与实施归档.md#profile-身份与模型边界)，不把有损摘要当作无损恢复。

## 厂商凭据与显式型号

需要 Key 的 Profile 一律使用 `passwordcenter:<vendor>`；厂商须已在密码中心登记并提供 `native_hosts`，如 `passwordcenter:qwen`、`passwordcenter:openrouter`。
配置 Profile 不录入 Key、不创建本地 DPAPI 副本；未登记厂商时会提示先登记。旧 hex 引用只在迁移期兼容读取，可用 `Import-Module AiCliProfileManager; Invoke-AiCliSecretMigration -DryRun` 预览，再去掉 `-DryRun` 迁移引用。命令按端点主机匹配厂商，同值才改写 Profile，缺条目时经标准输入存入密码中心并回读比对，值不同时保持原状；旧密文保留。
`configured` 表示引用和路由已配置，真实账号权限须以实际请求判断。

同厂商换型可在交互启动时显式传 `-- --model <厂商型号>`；保存新型号用独立 Profile：

```powershell
aicli profile configure codex-glm-5-3 --id codex-vendor-new-model --model <厂商型号>
```

已有 exact 预设 ID 保留其默认身份，自定义 ID 可重新 configure 换模型，仍用同一厂商引用。
未知型号不继承旧型号的上下文容量或目录能力。需要在 Desktop 显示新型号时，在普通
`data/model-catalogs` 准备已核实元数据，并配置 `--model-catalog <文件名.json>`；它是模型
展示数据，不是取密名单。Desktop 默认集合在 `data/desktop-cloud-model-set.json`。
修改这些数据不重发桥、不重录 Key；修改真正的凭据交付 helper 才需要新桥版本。
