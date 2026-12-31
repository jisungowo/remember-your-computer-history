# 来查记录的 AI 各自接在哪

这份写每个 AI 接上时改哪里、为什么改那里，给改 `App/Sources/Agents.swift` 的人看。怎么加减见 [usage.md](usage.md#让-ai-查记录)。

共同的规则：

- 只加自己那一项 MCP 登记，名字是 `mac-history`，运行 `MacHistory --mcp`。设置文件里的其他内容和注释一个字不变，改不了就不改，并说明。
- Codex 通过 MCP 和技能拿到说明。接入、重接和更新都不写全局说明，也不提示补加。
- 对清单中会写全局说明的其他助手，接上以后才在末尾加一句。用户拒绝过的提示，重新接入时也不会添加。
- **只撤回自己加的。** 登记之后把那一项的原样、那句提示加进了哪个文件，记在 `Mac History/agents.json`。去掉时，登记和当时一样才删，那句话也只在记过的文件里删一行。用户自己登记的、后来改过的，留着，并说明在哪。
- 告诉用户要改哪个文件，改的就得是那个。加那句提示前文件换了，就不加，重新说一次。
- 设置文件是链接时，改它指向的文件，链接留着。
- 设置文件、全局说明原来没有、是为它新建的，去掉以后空了就删掉。
- 只认默认位置。用环境变量换过位置的要自己登记。运行它们自己的 `mcp add` 时，也把 `CODEX_HOME`、`CLAUDE_CONFIG_DIR` 去掉，免得检查一处、改了另一处。
- 桌面应用在用户和系统的 Applications 文件夹找，有应用标识的也通过系统查找。要能找到包里的可执行文件。只发现 VS Code 时，保留手动配置 GitHub Copilot 的入口，不预选。
- 查询用的 Codex 和 Claude Code 会查常见安装位置和 PATH。其余助手按应用或配置痕迹发现。仅有配置或旧登记时保留管理入口，无法据此确认程序还在。写摘要的菜单独立按实际调用路径检查命令行，见 [Writing.swift](../App/Sources/Writing.swift)。
- TOML 设置（Codex、Grok Build）只在整个文件的结构都看懂时才改：认得多行文字、注释和跨行的列表，里面像标题的行不算。`mcp_servers` 写成一整个值、或者用带点的键写的，加一段会让文件失效，所以不改，只说明。
- 位置都是相对用户目录的。

首次安装或卸载后重装，安装器先重置旧连接和摘要选择，再处理[已确认的查询助手](install.md#已经明确选择了查询助手)，最后打开应用。省略 `--agents` 时，`agents.json` 的 `chosen` 为假或不存在。明确指定助手或 `none` 都记为已选择。首次设置的进度另存为 `~/Library/Application Support/Mac History/setup-pending`，设置完成或卸载时移除。更新时不创建也不清除这个标记。

## 清单

| AI | `--agents` 里的名字 | MCP 登记 | 全局说明 | 依据 |
|---|---|---|---|---|
| Claude Code | `claude-code` | `.claude.json` 的 `mcpServers`，另放技能 `.claude/skills` | `.claude/CLAUDE.md` | 它自己的 `claude mcp add` |
| Codex | `codex` | `.codex/config.toml` 的 `mcp_servers`，另放技能 `.agents/skills` | 不写 | 它自己的 `codex mcp add` |
| Claude 桌面 App | `claude-desktop` | `Library/Application Support/Claude/claude_desktop_config.json` 的 `mcpServers` | 没有 | — |
| Cursor | `cursor` | `.cursor/mcp.json` 的 `mcpServers` | 没有 | — |
| Antigravity | `antigravity` | `.gemini/config/mcp_config.json` 的 `mcpServers` | 没有 | — |
| GitHub Copilot | `github-copilot` | `.copilot/mcp-config.json` 的 `mcpServers`，要写 `type`、`tools` | `.copilot/copilot-instructions.md` | [命令行](https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/add-mcp-servers)、[VS Code](https://code.visualstudio.com/docs/copilot/reference/mcp-configuration) |
| OpenCode | `opencode` | `.config/opencode/opencode.jsonc` 或 `opencode.json` 的 `mcp` | `.config/opencode/AGENTS.md` | [MCP](https://opencode.ai/docs/mcp-servers/)、[说明](https://opencode.ai/docs/rules/) |
| DSH（DeepSeek） | `dsh` | 不登记，放技能 `.dsh/skills` | `.dsh/AGENTS.md` | [技能](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/skill/skill-filesystem/README.md)、[说明](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/context/agent-instructions/README.md) |
| Kimi Code | `kimi-code` | `.kimi-code/mcp.json` 的 `mcpServers` | `.kimi-code/AGENTS.md` | [MCP](https://www.kimi.com/code/docs/en/kimi-code-cli/customization/mcp.html)、[说明](https://www.kimi.com/code/docs/en/kimi-code-cli/customization/agents.html) |
| Pi | `pi` | `.pi/agent/mcp.json` 的 `mcpServers` | `.pi/agent/` 里的 `AGENTS.override.md`、`AGENTS.md`、`CLAUDE.md`，它只读第一个有的 | [仓库里的文档](https://github.com/earendil-works/pi/tree/main/packages/coding-agent/docs) |
| Qwen Code | `qwen-code` | `.qwen/settings.json` 的 `mcpServers` | `.qwen/QWEN.md` | [MCP](https://qwenlm.github.io/qwen-code-docs/en/users/features/mcp/)、[说明](https://github.com/QwenLM/qwen-code/blob/main/docs/users/features/memory.md) |
| ZCode（智谱） | `zcode` | `.zcode/cli/config.json` 的 `mcp.servers` | `.zcode/AGENTS.md` | [常见问题](https://zcode.z.ai/en/docs/qa)、[MCP](https://github.com/zai-org/ZCode/blob/main/apps/zcode-cli/docs/usage/07-mcp.md) |
| MiniMax Code | `minimax-code` | `.minimax/mcp.json` 的 `mcpServers` | `.minimax/AGENTS.md` | [MCP](https://agent.minimaxi.com/docs/code/agents/mcp)；全局说明的位置文档没写，按[源码](https://github.com/MiniMax-AI/minimax-code/blob/main/packages/local-runtime-v2/src/service/turn-system/agent-host/preparation/static-prompt-reader.ts) |
| Grok Build | `grok-build` | `.grok/config.toml` 的 `mcp_servers` | `.grok/AGENTS.md` | [MCP](https://docs.x.ai/build/features/mcp-servers)、[说明](https://github.com/xai-org/grok-build/blob/main/crates/codegen/xai-grok-pager/docs/user-guide/12-project-rules.md) |

## 各家要留意的

- **OpenCode 有两种写法**：第 2 版起服务放在 `mcp.servers` 里，第 1 版直接放在 `mcp` 里。第 2 版两种都认，第 1 版只认旧的。所以文件里已经有 `mcp.servers` 时写新的，否则写旧的。
- **OpenCode 没有自己的 `AGENTS.md` 时，读的是 `.claude/CLAUDE.md`**。这时替它新建一份，会让它读不到用户写给 Claude Code 的内容，所以不建，也不往 `CLAUDE.md` 里加，只告诉用户。
- **OpenCode 和 Qwen Code 的设置文件可以有注释**，OpenCode 还允许多余的逗号。改的时候都保留。其他几家的设置文件里有注释时当作认不出，不动。
- **DSH 的 MCP 服务写在它各个配置档的补丁文件里**，是 YAML，还在变。它能运行命令，所以用技能查，不登记 MCP。
- **Grok Build 除了自己的设置，默认还读 `.claude.json` 里的 MCP、`.claude/skills` 和 `.claude/CLAUDE.md`**。同名的登记以它自己的为准，说明文件则全部都读，所以给它单独建一份 `AGENTS.md` 不会挡住别的。只去掉 Grok Build、还接着 Claude Code 时，它可能仍然能查，通过 `--agents disconnect grok-build` 去掉时，命令会提示这一点。
- **好几家也会读 `.agents/skills`**（Codex 的技能就放在那里），OpenCode 还会读 `.claude/skills`。所以接上 Codex 以后，没有选的 Kimi Code、Pi、Qwen Code、DSH、OpenCode、GitHub Copilot 也可能看到这份技能。
