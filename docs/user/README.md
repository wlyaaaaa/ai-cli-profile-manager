# 中文文档索引

请按下面顺序阅读。日常使用只需要前两项；CLI 学习内容已经放在第二本手册末尾，不会挡住快速开始。

1. 《[AI CLI Profile Manager 使用手册](<./AI CLI Profile Manager 使用手册.md>)》
   安装、setup、Profile、启动、Doctor、Live Test、Open Interpreter、更新、卸载、隐私和排障。

2. 《[Codex、Claude Code 与 Open Interpreter CLI 中文手册](<./Codex、Claude Code 与 Open Interpreter CLI 中文手册.md>)》
   先查三套 CLI 的常用命令、模型、思考、权限、上下文和会话；第一次看懂 CLI 的学习篇位于最后。

3. 《[兼容性与最终验收状态](../compatibility/VERIFIED-COMPATIBILITY.md)》
   区分“代码已实现”“文本 Live 已通过”“工具层跳过”“可用但有限制”和“不可用”，避免把能打开 CLI 当成 Provider 已通过。

4. 《[机器调用与任务续作（machine run）](MACHINE-RUN.md)》
   供上层 AI 使用的参数预检、输入输出协议、权限范围和 Codex 原会话续作。Codex 机器调用采用完全访问权限。

5. 《[Codex 桌面本地模型](<./Codex 桌面本地模型.md>)》
   安装、启动排障和桌面桥在原会话中的暂时故障自动重试。

用官方配置续接时，AICLI 不再把新对话的默认选择传给 Codex 的 resume、fork 或 Claude Code 的 --resume、--continue。原程序负责恢复会话设置。

当前版本看[项目首页](../../README.md)，当前用法和验证范围看本目录 Markdown。`0.3.18` 引入的 exact Codex/OpenCode Profile、MAX 映射、受管搜索、可恢复 machine run 和显式 Agent Live 验收属于发布历史。存量厂商接入的原生交付、受信设备撤销和旧桥兼容按 PasswordCenter 的厂商交付合同核对。根目录 PDF 发布时从同一提交的 Markdown 重新生成并逐页渲染验收：

- `AI CLI Profile Manager 使用手册.pdf`
- `Codex、Claude Code 与 Open Interpreter CLI 中文手册.pdf`

PDF 适合打印查阅，但不能替代当前 machine run 文档；每次重新发布 PDF 前必须再次生成并做视觉验收。
