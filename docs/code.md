# 代码结构

本文说明当前代码怎么分工、各部分放在哪里。

## 数据流

采集先落到本机。读者各自选择需要的时段，窗口和查询工具共用同一套读取规则。

```text
系统通知与输入 → 采集 → 脱敏和分段保存 → 原始记录
                                      ├─→ 统计 → 统计文件
                                      └─→ 按选择生成摘要 → 摘要文件 → 工作建议

原始记录、统计文件、摘要文件 → 查询 → 窗口、命令行、MCP

窗口与 MCP 管理请求 → Live → 暂停、范围、删除、助手接入等
```

| 部分 | 负责 | 代码位置 |
|---|---|---|
| 采集 | 观察界面、鼠标、键盘、剪贴板，产生事件 | `Sources/RecorderCapture/`，剪贴板在 `App/Sources/Clipboard.swift` |
| 存储 | 写分段文件、打码、校验、读回 | `Sources/RecorderStore/` |
| 摘要 | 打开以后定时让选定的 AI 写摘要 | `App/Sources/Summaries.swift`（安排任务、处理结果）、`SummarySchedule.swift`（哪些时段待写）、`SummaryInput.swift`（交给 AI 的资料）、`SummaryFile.swift`（文件名、版本和解析）、`SummaryRecords.swift`（时段怎么切、一段有哪些原始记录、哪些时间没记全）、`SummaryText.swift`（给不能自己翻记录的 AI，把一段记录转成文字）、`Writing.swift`（由谁写、怎么交给它、出错怎么说；Claude Code 在这里）、`Codex.swift`、`AssistantCLI.swift`（GitHub Copilot、Antigravity、Cursor、Grok Build）、`ModelService.swift`（自己的密钥：地址、请求、钥匙串）。提示词在 `App/Agent/Summarizer.md` |
| 技能和自动化建议 | 从长摘要对应的短摘要中发现重复的工作 | `App/Sources/Workflows/` 负责组装输入、挑选以往的任务、验证引用、合并和展示。两步说明分别为 `App/Agent/WorkItems.md` 和 `App/Agent/SuggestionDecision.md` |
| 统计 | 从原始记录算在不在电脑前、时长和次数 | `App/Sources/Statistics.swift`（怎么算，离开规则也在这里）、`Figures.swift`（合成一段时间的数、怎么给出去）、`StatisticsStore.swift`（存下、删、重算）、`Desktop/Stats.swift`、`Desktop/StatsData.swift`（窗口中的统计）、`Coverage.swift`（什么时候在记录、缺什么，摘要也用） |
| 查询 | 只读查询、技能、MCP 服务 | `App/Sources/Records.swift`（怎么读文件和时间）、`Record.swift`（一行记录是什么、有哪些文字）、`Query.swift`（查询）、`QueryCommand.swift`（`--query` 命令）、`App/Agent/Everywhere.md`（技能）、`App/Sources/Assistant.swift`（MCP）、`App/Sources/Agents.swift`（按助手分别放技能、登记 MCP 或添加全局提示，各家的位置和依据见 [agents.md](agents.md)）、`AgentTable.swift`（识别可管理的 TOML 配置段）、`OthersFiles.swift`（仅改自己写入的内容） |
| 桌面窗口 | 首次设置、页面、详情、搜索和界面偏好 | `App/Sources/Desktop/` 中的 `DesktopWindow.swift` 管窗口，`Welcome.swift` 管首次设置，`Model.swift`、`Navigation.swift` 管页面和返回。偏好设置在 `Preferences.swift`、`RecordingPreferences.swift`、`AssistantAccess.swift` 和 `WriterSettings.swift` |
| 应用 | 菜单栏、常驻、权限、设置、删除、更新交接 | `App/Sources/` 其余文件。AI 来的管理请求在 `Management.swift`；暂停什么时候结束在 `PauseEnd.swift`；应用不回答时从外面能看出什么，在 `Presence.swift`；只开一份、认不认识启动参数、每分钟看一次的后台程序，在 `Resident.swift` |
| 安装 | 本机签名、构建、原地更新 | `install.sh`（检查环境、编译）、`App/build.sh`、`App/release.sh`（打发布包）、`App/assemble.sh`（两者共用，把程序装进应用包）、`App/Sources/Signing.swift`（签名身份）、`App/Sources/Install.swift`（换上新版、交接、失败退回）、`App/Sources/Download.swift`（双击下载的应用时的安装窗口）。首次装好后要 AI 转告用户的话取自 `docs/installed-zh.md` 和 `installed-en.md`，打包时放进应用，不另写一份。交接里应用自己那一半在 `App/Sources/DailyUpdate.swift`。卸载在 `App/Sources/Uninstall.swift` |

## 桌面窗口

- `main.swift` 管应用和菜单栏的生命周期。关闭日常窗口只释放窗口内容和缓存，记录器与摘要任务继续工作。没有装到 `~/Applications` 的副本不打开窗口，只在命令行说一句就退出。`DailyMenu.swift` 和 `Desktop/RecordingBar.swift` 使用同一个 `Live` 控制暂停和恢复。登录启动与意外退出后的恢复由 `~/Library/LaunchAgents/local.machistory.app.keeper.plist` 每分钟检查一次。
- 开着面板或提示框时，macOS 会默默拒绝退出请求，更新因此等不到旧版退出。`Quit.swift` 先允许它们一起关，再退出。菜单里的「退出」、更新和关机都走它。
- 新装或重装时，`Install.swift` 在打开窗口前写入首次设置标记并处理已确认的查询助手。更新保留标记原状。是否已选助手看 `Agents.kept.chosen`，是否已选或跳过写摘要看 `Summaries`。完成后才清除标记。
- 两项权限不能同时请求：系统一次只显示一个询问，后来的那个会被丢掉，应用也就不进那份列表。`Live.requestAccess` 先问辅助功能，看到它开启以后再问输入监控。`CGRequestListenEventAccess` 在一个进程里只问系统一次，所以用 `IOHIDRequestAccess`，点按钮时能再问。
- 界面上只写用户要做决定或动手时用得着的话。「详情」列出没设好的项目。接入会改哪些文件，见 [agents.md](agents.md) 和 `--agents connect` 的输出。首次设置的每一步都要在窗口里放得下，由 `DesktopSetupCheck.swift` 检查。

### 一次界面操作会更新什么

采集、查询和界面的分工理由见[让窗口按数据变化更新](decisions/0010-window-refresh.md)。

- `Model.swift` 中的 `DesktopStore` 由窗口持有。SwiftUI 按视图读到的属性刷新。悬停由当前行和时间条处理，录制计数由状态详情观察。工具栏只订阅它需要的字段。
- `DesktopQuery.swift` 把查询交给后台任务，页面切换时取消过期读取。`RecordsIndex.swift` 负责应用与动作筛选、剪贴板和原始记录的分组。`RecordsSearch.swift` 在编辑关键词时短暂等待，主动翻页直接取下一批。首次全文搜索仍需读取范围内的文件。
- `SummarySource.swift` 在刷新时核对各文件的身份和修改情况，只重新解析需要更新的文件头。`NoteIndex.swift` 按标识和时间查找，`SummaryReader.swift` 让正文和目录共用同一次解析。搜索命中和建议只沿用仍有效的来源。`Topics.swift` 从标题和小标题提取重复词组，保留原摘要和段落入口。
- `HistoryDay.swift` 给时间条、列表和跳转提供共同的日期基准。`PageScroll.swift` 在内容更新时按可见行和行内偏移对齐。调整摘要时间列表的窗口宽度前也要先记住位置，换行会改变前面各行的高度。跳转后核对实际位置，手动滚动或后来的跳转优先。
- `Summary.swift` 先排好单日开头的几条摘要，余下的行随滚动加载。周、月列表也按行加载。
- `Pages.swift` 的 `PageStack` 给正文独立的滚动位置。从单日时间列表点进正文时，只保留已打开的这一天。底下的行不能拦截点击、朗读或参与正文定位。从搜索结果直接进入正文时，跳过日列表。使用 `./check.sh reader` 检查返回位置、换日和后台新增内容。
- `StatsData.swift` 从同一份时段结果计算各列和应用高亮，先用微秒合计，最后再取整。`Figures.swift` 每次查询只列一次统计目录，分别处理主动删除、文件损坏和未记录。目录不可读时不能假定从未保存过统计。

### 后台变动怎样到达窗口

- `Model.swift` 的 `versions` 分别跟踪摘要、记录和统计。正常刷新保留原列表直至替换，视图标识不带版本，尽量保留展开项和阅读位置。
- 删除记录时 `Live.erase` 通知窗口，`forget` 当场清掉可能含有那段时间的列表、搜索结果、统计和选中项，再重新读取。摘要全文和建议草稿保留。删除统计只让受影响的统计失效。离开规则、删除和重算在窗口和 AI 工具里走同一条更新路径。
- 窗口重新激活时，开着的设置项检查应用外的变化。`AssistantAccess.swift` 在后台读取助手配置。写入与回读的状态由 `Live` 持有，切换标签页不会发起第二次写入。保存时仍能展开其他助手的名单。
- `Live.updateMessage` 既说做成了什么，也说没做成什么，只有 `updateFailed` 时才算警告。
- `Desktop/Ideas.swift` 和 `PromptGroup.swift` 负责灵感页的常用提示词与编辑。`SuggestionFeed.swift` 按来源读取既有建议。复制建议附上摘要的本机路径，不启动外部助手。
- `DesktopOptions.swift` 负责界面偏好和个人提示词。设置工具和窗口共用页面顺序、界面语言、菜单栏图标和剪贴板显示偏好。个人提示词单独写入私有文件，更新和保留记录的卸载都会保留它。

## 边界

- 原始记录由存储部分写入，只由 `App/Sources/Erase.swift` 删除。
- 哪些窗口不能记，由 `TitlePolicy.swift`（标题和窗口标识）和网站规则决定，有两条读法各自核对：按下鼠标或键盘那一刻读控件的 `PressPins.swift`，读整个窗口的 `SystemNode.swift` 和 `Snapshot.swift`。改规则时两边都要改、都要测。安全输入开着时只停按键，读窗口照常；光标在的那个框当作没有焦点，所以选中、编辑和按键都不会从它那里来。
- 问系统“这一点上是谁的控件”时，如果是我们自己的，AppKit 会在提问的那个线程上回答，和正在开菜单的主线程撞上就会崩溃。所以自己的窗口和菜单栏那一层只在主线程问（`PressPins.owner`）。菜单栏图标在窗口列表里归控制中心，按窗口归属认不出来。
- 要用户同意的操作都走 `Previews.swift`：每次告知发一个编号，`Live.word` 核对并用掉，同一刻在主线程接着做。数记录放在后台时先记下 `turn`，数完有变化就作废。统计的计划写入前在存储的锁里再核对一次（`Plan.carryOut`）。
- 控制通道（`Control.swift`）每个调用者单独处理，费时的排成一队；对方走了就不再做。`SO_NOSIGPIPE` 设不上说明对方已断开，这时往里写会结束整个进程。
- 一次会话的 `run.json` 只在 `Query.run(in:)` 读，查询、窗口、摘要和统计共用。坏了或缺了照常用那段记录，只有写明是开发试验的不用。
- macOS 只让后台程序启动登记时的那一版应用（按签名认，自签名的每次构建都不同）。换应用前后要取下再登记（`Resident.rest`），否则换完第一次启动会被结束。
- 没人操作时哪些画面不写，都由 `Repeats.swift` 判断：和写过的完全一样，或者只有几处数字不同。要留到以后才写的那份界面，先过完全部隐私核对才留下。
- 哪些单行框虽然没写明、其实是密码框，由 `SecretFields.swift` 记着，两条读法共用一份。
- 核对要赶在读值之前和之后各一次：按键到达时先在单独的队列里记下当时的焦点和窗口，读完值再核对，对不上就不写。后台预读的窗口交回来时，也要先确认它还是当时那个窗口。
- 摘要和查询只读原始记录。摘要只写自己的产物。
- 时段只在 `SummaryLevel` 里切一次，自动写、手动写、删、查询的 `periods`、按时间排列的摘要都用它。15 分钟的格子每个时区都一样；6 小时的用日历算当地的 0、6、12、18 点，不能用固定秒数。
- 交给写摘要的 AI 的，总是从原始文件里挑出这一段的行另存的副本，不是原始文件：原始文件每 10 分钟一个，和 15 分钟对不齐，晚写的行也会落进后一个文件。界面差异的底稿不在这一段里时，第一份改存成完整的。
- 写摘要的说明只在维护者要求时改。每一段特有的、每个 AI 不同的事（哪些时间没记全、能打开哪些文件），写在交给它的内容里（`SummaryInput`），不写进说明。唯一的例外是以前的摘要在哪：说明里留着占位 `{{EARLIER_SUMMARIES_LOCATION}}`，发出去之前按写的那个 AI 填上（`SummaryInput.earlierPlace`）。
- 请求只从 `Writing.send` 出去，只交给传进来的那一个 AI。先交给谁、用不了时交给备用的，只在 `Summaries.write` 里定。每一份请求有一张票：换 AI、撤备用、关掉、删记录、删摘要都会作废它，发送的那一方在真正发出之前核对这张票，不管那时整理到了哪一步；回来的答案也不用。检查看的是接收端收到了什么。
- 删原始记录要不要叫停正在写的那份，用每一行的起止时间判断，和删除本身同一套（`Seen.meets`），不能只看时段的边。
- 四个命令行各自登录。只给空的临时工作目录，说明和时段文字走标准输入。命令行可能在报错里回显输入，所以只保留出错类别和恢复时间。要更新参数或返回格式时，核对 [Copilot](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-command-reference)、[Antigravity](https://antigravity.google/docs/cli/headless/)、[Cursor](https://cursor.com/changelog/cli-jan-16-2026) 和 [Grok Build](https://docs.grok.com/build/cli/headless-scripting) 各自的接口。Copilot 的空工具列表会恢复所有工具，因此显式指定一个不存在的名字。Cursor 的工作目录每次用同一个路径，因为它按路径各留一个文件夹。Antigravity 的会话用 `conversations clean --yes <id>` 删，`--yes` 要写在 id 前面；这条命令不删 `brain/<id>` 里的全文，所以再删这一个文件夹，路径里有链接就不动。Grok 的工具白名单还保留 MCP 元工具，需要单独排除。
- Claude Code 用 `--safe-mode`，不用 `--bare`：`--bare` 不认 claude.ai 的登录。环境变量里的 `ANTHROPIC_*` 要去掉，否则会用那里的密钥和地址，不用你的登录。它不读系统代理，所以把代理写进环境变量。
- OpenCode 的一个密钥对应几种接口，按公开清单里模型的 `api` 选（`ModelService.route`），清单在内存里留一小时。清单给的地址不在 `https://opencode.ai/inference/` 下时不用，密钥不会发到别处。
- 密钥以地址为名存在钥匙串里，只在发请求前按地址取出，不跟着重定向走。`ModelService` 没有密钥字段。`Secret` 检查名称、地址、模型名及服务回传的内容，能识别转义过的写法，留下或转交之前先去掉。密钥不足 8 个 UTF-16 码元时跳过这项检查，不会遮盖回传值。检查用自己建的钥匙串，或者 `Keys()` 这种不进钥匙串的，不碰登录钥匙串。
- 哪些时段自动写，只看文件，不靠内存：`since` 里开着的时间段，减去已有的摘要和 `left-out.json`。重启、断了很久，都从这两样接着算。`left-out.json` 读不了就停，不当作没有。`since` 可能因为写不进去而过时，所以最后一次打开的时间另存一份在设置里（`summariesSince`），对不上就丢掉文件里那段没有结束的。
- 从最近的往回写。一份 6 小时的等它里面的短的：15 分钟内会再试的也等，免得刚恢复就漏掉一段。
- 要写哪些只在 `Summaries.due` 里算，自动写、补写前数多少、状态里的段数都用它。长摘要记着用了哪些短的（`written_from`），所以补上的认得出来，一份跨过边界的旧摘要也不会让同一份长的反复写。
- 失败分四种：AI 用不了（`Failure.isOut`），马上交给备用的；限流、过载说了时间的等到那时，不计次数；凡是说了时间的，中间每小时试一次（`Health.probing`）；没说的，以及服务端出错，各自重试 3 次（`Health.retries`，隔 1、2、4 分钟）再交给备用的。先看状态码，再看文字，有速率字样的先当限流（`Failure.kind`）。恢复时间和下次试的时间存在设置里（`summaryRests`），重启也照旧。这两种都记在那一家上，等它恢复，不算在这一段头上，否则恢复后最近的一段反而最后写；这一段自己的问题只推迟这一段；说不清的，整个停一会儿。
- 写摘要只有一条任务在跑：先写你点名要的那份，再写自动的。删记录时只叫停用到那段记录的。
- 长摘要写入成功后，按窗口时间先后排队寻找建议，沿用这份摘要的写手和撤销条件。摘要和手动重写优先。Cursor 仍可以读文件，跳过建议处理。先保存提取出的工作项，以后还能用到没有形成建议的工作。只把已结束的较早窗口用于比较。灵感页和查询按时间顺序合并有共同任务的建议。技能累计三个不同任务编号才展示。后续有共同引用的技能通常只补充依据。切换语言或给没有说明的技能补上面向读者的说明时，标题、说明和请求一起更新。确认有自动触发条件的建议可以取代按需技能。
- 展示时，`SuggestionBoard.distinct` 对已有足够依据的建议，比较开始条件、标题和给助手的请求，忽略部分格式和措辞差异。只保留最近一条，互相不借用依据。给用户看的解释不参加比较。
- `Query.summary` 先看目标文件有无写在文件头里的建议或已保存的提案。没有就直接返回。文件头里的建议同名时优先取按时间排列时可见的摘要。短摘要收起后仍可查到它独有的建议。新提案通过 `WorkflowBatch` 的索引查找提交过建议的长摘要和依赖，核对文件内容，沿用列表的合并和去重规则。按时间查只限定返回的摘要范围，不缩短依据的范围。
- 更新交接时，新版先接手记录、恢复暂停，再起摘要（`DailyUpdate.swift` 的 `succeed`）。
- 数据文件夹在哪只问 `DataFolder.of`（`App/Sources/DataFolder.swift`），不自己拼路径：没挪完之前，算数的是原来的位置。挪动只在上一版退出以后做，更新退回时再挪回去。
- 删掉的时间由 `Live.erase` 记进 `erased.json`：几秒的删除在 `health.jsonl` 里看不出来。
- 哪些时间没记全，从 `health.jsonl` 算（`Coverage.swift`），它每半分钟写一次，前后两次隔了 40 秒以上就是中间没记；删记录时它一起删，所以删过的时间也算没记全。
- 统计分两步：`timeline` 从原始记录得出一段时间里的区间和次数，`Figures` 再相加。分成几段算再相加，和一次算完的一样，检查守着这一条。
- 存下的是区间和每分钟的次数，不是总数，所以任意一段都能取，删了原始记录也一样；存下的和现算的必须完全相等，检查守着。取的时候按整分钟。
- 存统计的只有正在记录的应用（`StatisticsKeeper`），只补没有的，不覆盖。删和重算才覆盖，而且只动告知过的那些段。
- 依据还在不在，看分段文件的大小和小文件的行数（`Statistics.Basis`），不比算出来的数。所以分段文件写完以后才存那一段。
- 改动统计先算出全部要写的（`Statistics.plan`），确认时再算一遍，和告知的一样才写。
- 到期删原始记录之前，`Live.expire` 等统计存好。有文件读不出来就不算存好。命令和 MCP 只读，没存下的自己现算。
- 只有计时器说过没有输入的时间才算离开，没有证据的写成不知道。计时器每分钟读一次，所以离开规则最短 2 分钟，再短会编出没有的离开。
- 哪个窗口在前台，只看窗口切换和界面记录。对话框、聚焦搜索和输入法盖在上面时，后面那个窗口仍算在前台；点到别的窗口不等于它到了前台。一段时间开头的前台可能是几小时前切过去的，要往前找到为止，否则切成几段算会和一次算完不一样。跨过没记录的时间（`Coverage` 说没在记录、暂停或删掉），之前的前台作废。
- 记录、摘要和统计查询直接读文件，应用没开也能查。窗口里看原始记录和搜索走的也是这份查询，删除时判断时间用同一套读法。
- 窗口通过 `Live.edit` 合并实际改动的记录范围，AI 通过 `Settings.applied` 合并指定字段。两者先保存再生效。
- 别人的文件只撤回有证据是自己加的：登记时把那一项当时的样子、那句提示加进了哪个文件，都记在 `agents.json`。对不上的留着，并说明在哪。卸载同样只删认得出、类型也对的，不顺着链接走。
- **不能让别的应用变卡。** 读界面就是去问那个应用，它要在处理按键和画面的同一个线程上回答，问一句它就停一下。日常记录用 `CaptureConfiguration.readsLightly`：
  - 键入、选中和快捷键只读有焦点的控件和它的上级（`Snapshot.swift` 的 `walkUp`），窗口里有哪些网页用上次整窗读取的结果，地址当场再问。对不上就退回整窗读取。
  - 整个窗口在后台线程读（`SlowWindows.swift` 的 `gently`），问几毫秒歇五倍的时间，有人在打字就先停。
  - `CaptureSession.swift` 的 `syncPins` 观察应用清单的变化。`refreshInactiveMice` 仍要核对非前台接收者。`ActivationWatch.swift` 在后台注册通知，主线程接收结果时核对进程、会话和监听者是否仍然匹配。
  - 明确发往自身等范围外进程的滚动，在检查窗口和控件前就能排除。系统没有给出目标时仍要核对指针下的窗口。
  - 改这里要量被问的应用，不能只看自己占多少 CPU。`LightChecks.swift` 守着打字时不去问窗口的其他部分。
- 要先确认的操作，应用在 `App/Sources/Management.swift` 里记着告知过什么。**告知以后，请求涉及的状态有任何变化，确认就作废，重新告知。** 不去判断变化要不要紧：按情况放行的写法，每加一条就冒出一个新反例。变化包括暂停、设置、记录，以及 AI 的设置文件这些应用外面的东西；参数照 `Assistant.swift` 里工具声明的格式核对，两边只写一份。
- `CaptureTimer.swift` 让延迟采样跟着发起任务结束。`AXSubscription.swift` 在回调到达时按登记号找接收者。暂停、换窗或重启可能发生在等待系统答复的过程中，旧回调返回时要重新核对归属，尤其不能把旧任务的重试时间写回新窗口。
- `Live.configuration()` 排除应用自身。用源码直接运行自检时没有应用包，使用安装时的应用标识做同一项检查。剪贴板有独立开关，前台应用被排除也不会改变这项设置。`DailyStatus.swift` 读取当时的剪贴板，`Clipboard.Preparation` 在后台给大段普通文本打码并编码，一次只处理一份。写入前后顺序由日常记录器控制。暂停、停止、收到下一次变化或删除时可能需要等上一份处理完成。删除预览和确认还要检查范围内有没有等待重试的写入。
- `Control.swift` 把应用状态与需要查看助手文件的工作分开。`Management.swift` 的助手配置写入和设置页共用串行队列，排队后再次核对调用方及要写入的配置。读取状态无需等待这条写队列。
- MCP 服务和应用通过只有本人能访问的 `control.sock` 交换状态和控制指令。普通记录查询不走这里。个人提示词由 `Management.swift` 单独处理，确认请求与文件版本后才经这个连接返回。每次确认只用一次，`Control.swift` 不把选择条件、确认编号或回答写入状态记录。
- 给 AI 的说明只有一份全文，在 `App/Agent/Everywhere.md`：装成技能，也由 `mac_history_guide` 给出。MCP 开头那段短说明在 `Assistant.swift`，要在 2000 字节以内，有的客户端会截断。
- 给 AI 看的文字用英文：技能、MCP 的说明和返回、`--query` 和 `--agents` 的输出、全局说明里的那一句。同一件事窗口里也要说时，各有一份，不共用：写摘要的 AI 出了什么问题，窗口用 `Summaries.trouble`，AI 用 `troubleForAgent`；接上和去掉助手的结果，AI 用 `Agents.forAgent`。安装和卸载的输出是给用户看的，用中文。

## 检查

在源码根目录运行 `./check.sh`，执行默认的合成检查。除 Swift 6 工具链外，`Tests/spec_index.py` 还需要 Python 3.8 或更新版本。安装应用本身不需要 Python。

开发时只构建所选组用到的程序。改动小的时候，先按需要选一组，检查不需要重新安装。

| 改了什么 | 先运行 |
|---|---|
| 窗口文案、排版、首次设置或设置页 | `./check.sh ui` |
| 摘要列表、跨天滚动、阅读或返回位置 | `./check.sh reader` |
| 记录、剪贴板、搜索、统计页面或后台状态 | `./check.sh lists` |
| 同时改到这两类页面或通用滚动逻辑 | `./check.sh refresh` |
| 采集依赖、网络或输入操作的边界 | `./check.sh audit` |

以上是现有检查的子集。`reader` 和 `lists` 合起来覆盖 `refresh`。`ui` 和 `refresh` 都包含在 `desktop` 里，`audit` 包含在 `capture` 里。改升级和安装时可以运行 `./check.sh daily-update install package`。组名见 `./check.sh --help`。指定分组只报告这些组的结果。发版前仍跑一次不带参数的完整检查，再用 `App/release.sh` 生成并检验双架构安装包。

常规 Swift 构建和 `./check.sh` 保留全部测试入口。`App/build.sh` 和 `App/release.sh` 编译应用时设置 `MAC_HISTORY_DISTRIBUTION=1`，SwiftPM 会跳过 `DevelopmentChecks` 目录及对应命令，手动发往模型的开发测试也不随包分发。安装前的自检、包内验收和现场诊断仍能运行。测试打包流程用 `./check.sh package`。

只在本机测试已有程序的打包过程时，可以运行 `/bin/bash App/release.sh --from "$(swift build --show-bin-path)/MacHistory"`。带 `--from` 的包使用传入的程序，跳过双架构校验和本机信息扫描，请勿分发。发布时省去 `--from` 和程序路径，让脚本重新编译并验证双架构发布包。

| 检查 | 位置 |
|---|---|
| 存储 | `Tests/RecorderStoreChecks/` |
| 采集 | `Tests/RecorderCaptureChecks/`，按 `spec/capture.md` 分的在 `CaptureSpec/` |
| 应用自检 | `App/Sources/SessionCheck.swift` 分发 `MacHistory --check-session`。安装与升级会用到的检查和通用样本 `FixtureCheck.swift` 留在应用里。剪贴板、暂停和恢复的样本单独放在 `DailyStatusCheck.swift` 里 |
| 开发阶段的应用检查 | `App/Sources/DevelopmentChecks/` 包括清除和写入边界、权限、统计、窗口、刷新及首次设置 |
| 从窗口采集到读回文件 | `Tests/RecorderE2E/` |
| 安装 | `App/Sources/DevelopmentChecks/InstallCheck.swift` 检查源码安装脚本和升级回退，`App/Sources/PackageCheck.swift` 随包验证安装，两者共用隔离环境。`StandIn.swift` 代替记录器进程 |

本机工具链没有 XCTest，所以 Swift 的测试都写成可执行的检查目标，每项通过时打印 `PASS`。

检查文件里，类型以外的函数、静态函数和函数之外的每组检查，上面都写一行，写法固定：

- `Spec: capture.md 记录项, 排除`：spec 的哪个文件、哪几节；
- `Mechanism: …`：只验证某个实现机制，机制删掉时一起删。两种都有的，分两行写。
- `Helper`：自己不验证什么，只供别的检查用。

`MouseChecks.swift` 里的 `checkNothingLeaves` 扫描源代码：能用的系统框架、能联网的文件和能启动其他程序的文件都列在那里，屏幕捕获、录音、使用统计和崩溃报告的调用一出现就失败。要新增外发入口，先对照 [spec/privacy.md](../spec/privacy.md)，再改名单。

`python3 -B Tests/spec_index.py` 检查每项都写了、写的节都存在，`check.sh` 会先跑它；加 `--list` 列出每节直接关联的检查。目录标题、概念等可能没有直接引用。索引只查引用关系，实际覆盖情况还要看断言和运行结果。

只查隐私边界可运行 `swift run recorder-capture-checks --privacy`，只查凭据脱敏用 `swift run recorder-capture-checks --redaction`。输入了未知的选项会直接报错。

耗时较长的诊断按改动单独运行。`swift run recorder-capture-checks --cut-click` 在点击后前两轮检查的每次回调中分别暂停或停止，另在最后一轮内容读取时检查暂停、停止、恢复和重启。`swift run recorder-capture-checks --ax-limits` 检查大文本、宽控件树和密码框。这两项不计入默认的 `capture` 组。

`Tests/RecorderE2E/` 用隐藏窗口走完采集、写文件、读回。默认还会在测试进程内重复启动、暂停、恢复和停止 12 次，检查每次的录制对象和存储都能释放，文件描述符没有持续增加。`check.sh` 只跑默认的那组；`swift run recorder-e2e --system-ax` 用系统辅助功能接口读本进程的窗口，`--soak` 和 `--soak-long` 模拟连续 6 小时和 7 天，查占用和漏放。这三个要在没有安全输入时单独运行。

## 其他

- 程序名是 `MacHistory`，bundle id 是 `local.machistory.app`，见 [0007](decisions/0007-named-mac-history.md)。改了 bundle id，已经授予的系统权限就会失效，所以保持不变。
