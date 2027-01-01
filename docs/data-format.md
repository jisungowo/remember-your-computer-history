# 数据格式

本文描述当前版本写出的文件。查询工具已经处理了下面这些细节；只有自己解析时才需要读。

## 目录

表中以 `Mac History/` 开头的路径都从 `~/Library/Application Support/` 算起。「和会话目录同级」指在 `Data.noindex/Records/` 下，和各个 UUID 文件夹并列。

| 位置 | 内容 |
|---|---|
| `~/Library/Application Support/Mac History/Data.noindex/Records/<会话 UUID>/` | 原始记录，每次会话一个目录 |
| `~/Library/Application Support/Mac History/Data.noindex/Memory/resources/` | 摘要 |
| `~/Library/Application Support/Mac History/Updates/` | 安装记录和被替换下来的旧版本 |
| `daily-preferences.json`（和会话目录同级） | 记录范围和选项 |
| `Mac History/Data.noindex/Memory/left-out.json` | 你删掉过哪些摘要，这些不自动写回来 |
| `Mac History/Data.noindex/Memory/since` | 自动摘要什么时候开着：一行一段，开始和结束（UTC），还开着的没有结束。后面有 `asked` 的是你要求补写的一段时间 |
| `Mac History/Data.noindex/Statistics/<日期>.jsonl` | 存下的统计，见[统计文件](#统计文件) |
| `Mac History/Data.noindex/Statistics/rule.json` | 统计的离开规则：`minutes`，几分钟没有操作算离开。没有这个文件就是 3 |
| `Mac History/Data.noindex/Memory/request/` | 只在写一份摘要期间才有：这一段时间的行的临时副本，目录和文件名同原始记录，写完就删 |
| `expiry-on-hold`（和会话目录同级） | 重新装上以后才有：原来的保存期限先不执行，等你决定 |
| `Mac History/setup-pending` | 新装或重装后首次设置尚未完成。首次设置结束或卸载时移除 |
| `Mac History/Data.noindex/saved-prompts.json` | 用户在「灵感」里保存的个人提示词。仅当前账户可读写，明文 JSON，`revision` 每次保存时更新，`prompts` 按显示顺序保存每条的 `id` 和 `text`。与原始记录和摘要分开保存 |
| `Mac History/agents.json` | 来查记录的 AI 选没选过、谁不要全局说明那一句、哪些说明文件是为那一句新建的 |
| `erased.json`（和会话目录同级） | 哪些时间的原始记录删掉过，包括到期删的：起止时间，UTC。统计和摘要靠它知道那段时间是删掉的 |
| `paused`（和会话目录同级） | 你暂停期间才有：自动继续的时间，或者 `open`（直到手动继续） |

有你的内容的都在 `Data.noindex` 里：Spotlight 不读名字以 `.noindex` 结尾的文件夹。公开之前的 0.42.0 把它们直接放在 `Mac History/` 下，新版第一次打开时挪进来，用改名，不复制。有别的进程正在写就先不挪，照旧在原处读写，下次打开再挪。

范围文件损坏时，应用不去猜原来的范围，而是停止记录，并打开窗口提示。

## 会话

每个会话目录里有这些文件：

- `run.json`：会话信息。坏了、缺了或者编号和目录名对不上时，这次会话的记录照常用，当作日常记录：里面还读得出的照它说的，开始时间读不出时，取最早分段起点和 `health.jsonl`、`clipboard.jsonl`、`system.jsonl` 各自首个可读时间中的最早值。写明是开发试验的不进日常查询和摘要。
- `segments/`：按 UTC 时间每 10 分钟一段的事件文件。
- `clipboard.jsonl`：剪贴板记录。
- `system.jsonl`：系统状态，见[系统状态](#系统状态)。
- `health.json`：当前状态。
- `health.jsonl`：状态变化记录。暂停、恢复、停止，或状态、暂停原因、各途径状态、系统状态变化时写入。仅计数变化不会触发写入，平时大约每 30 秒写一次。

**`health` 里的字段**：
- `state`：`running`、`limited`（有途径没在正常记录）、`paused`、`stopping`、`stopped`、`error`。
- `reasons`：为什么暂停。`user` 是你暂停的，这时不写别的原因，停止或更新时也一样，直到重新开始记录。`asleep` 睡眠，`displayAsleep` 熄屏，`userAway` 切换到了别的用户，可以同时有几个。
- `routes`：每条途径各自的状态。`recording` 在记录，`off` 关着，`noPermission` 缺权限，`secureInput` 系统安全输入开着，这时只有快捷键和键入停下，`failed` 出错，`paused` 随记录一起暂停。`interface` 另有两种：`noWindow` 是最前面的应用没有窗口，比如唯一的窗口刚被最小化或关掉，没有界面可记，这时 `state` 仍是 `running`；`unreadable` 是最前面的窗口读不出来，`state` 是 `limited`。两种都要持续 2 秒才写，其他途径照常。
- `system`：锁屏、熄屏、睡眠、切换用户，写法同[系统状态](#系统状态)。你暂停期间没有，暂停中停止或更新时写的行也没有。
- `capture`：点击等动作的次数和各种丢弃原因，不含内容。

**更新前后的衔接**：更新时，新版本会另开一个会话。
- `run.json` 里的 `previousRunID` 指向上一个正常交接的会话。
- `updateBreakSeconds` 估算从停下到重新开始隔了多少秒。

**不补造**：
- 进程在运行，不代表每一刻都被采到了。没观察到的时段标为未知，不会为了连续而补造活动。
- 崩溃后，只保留能验证的原始记录，不给上一段补写虚构的结束时间。

**`timestamp` 只用来分段**：它精确到秒，晚到的动作通常沿用前一行的时间。什么时候发生、谁先谁后，看下一节的字段，不看它，也不看行号。

## 每条记录都带的字段

事件文件里的每一行都有 `observed`；拿到系统输入事件时另有 `input`，事件时间戳非零时才有 `occurred`。

| 字段 | 含义 |
|---|---|
| `observed.at` | 实际观察到它的时间，精确到毫秒 |
| `observed.tick` | 同一时刻在系统运行时钟上的读数，单位微秒。改系统时间不影响它。**同一会话里按它排先后** |
| `observed.until` | 持续了一段的动作（拖动、连续键入）结束时的读数 |
| `observed.route` | 从哪条途径观察到：`mouse`、`keyboard` 是系统事件，`accessibility` 是辅助功能读取，`application` 是应用切换，`session` 是会话标记，`clipboard` 是剪贴板，`system` 是系统状态，`host` 是没有底层输入事件的宿主操作 |
| `observed.screen` | 这一行里的界面内容从何时读到何时，两个读数 |
| `occurred` | 系统给出的事件发生时间，字段同上。没有就是系统没给，不拿观察时间顶替 |
| `input` | 系统给出的三个原始值：`sourceProcess` 发出事件的进程、`sourceState` 事件的来源类型、`targetProcess` 接收事件的进程。0 也是读数 |
| `inputEnd` | 松开鼠标的事件和按下时的值不同，才有 |

这三个值不能单独说明是人还是程序：程序也能发出和真人一样的来源类型。

## 缺了什么

已知少了一部分的行带 `missing`，每一项写明 `part`（缺哪部分）和 `reason`（为什么），有数目时写 `count`，知道原来有多长时写 `length`（字符数）。

| `reason` | 含义 |
|---|---|
| `off` | 开关关着 |
| `noPermission` | 没有权限 |
| `readFailed` | 读了，但应用没有给出来 |
| `overLimit` | 超出上限，只留下一部分或没留 |
| `excluded` | 被排除规则挡下，或者属于密码、密钥 |
| `unknown` | 原因未知 |

常见的 `part`：
- `controls`：窗口里读不到或来不及读的控件，`count` 是个数，不逐个写"未知"。它们下面的内容也没有。
- `interface`：界面内容。`overLimit` 时，`count` 是没写进来的控件数，前面的都在。
- `target.title` 这类：操作的控件的某个字段。截短的字段保留前 1024 个字符。
- `app`、`window`、`target`、`destination`、`input`、`selectedItems`：应用、窗口、控件、拖动的终点、发出者、选中项。
- `keyboard`，`excluded`：光标在密码框里，或者系统安全输入开着，这时的按键没有记。
- `target.value`，`excluded`：点的是密码框，或者安全输入开着时点了输入框，里面的值没有读。点了哪个框照记。

点击落在哪里，只认系统按位置的回答。系统答不出，应用、窗口和控件都不写，标 `unknown`；那个位置上有没在记录的应用的窗口时，只计数。从控件和它的上级都找不到所在的窗口时，窗口标 `unknown`，不拿当时的焦点窗口代替；程序坞和系统面板上的点击都是这样。浏览器里读不出点的是什么时，也只写有一次点击。

没有 `missing` 只说明没有已知的缺口。整个被排除的操作没有行，只计数：`metadata.json` 的 `suppressedEventCount` 是这一段里被挡下的次数，`health` 的 `capture` 是这次运行以来的次数，还按原因分开。

**离开了，但没记去哪里**：从记录着的窗口切到被排除的应用、私密窗口或被排除的网站时，写一行 `local.front_ended`，只有 `app` 和 `window.windowID`，说的是离开的那个窗口。
- `observed.at` 是它不再在前台的时间，行本身可能晚写约一秒。
- 不写去了哪里，也不写是哪一种情况。回到记录着的窗口时，照常有一行 `window.changed`。
- 确认最前面是没记的应用，就写，停留多短都写。系统在两个应用之间会有一瞬间没有前台应用，这种不到约一秒的空隙不写。
- 不到约一秒就切到另一个记录着的窗口时不写，看那个窗口自己的行。超过约一秒的，先写这一行，再写那个窗口的。
- 没有辅助功能权限时，写的是 `app.deactivated`。

**回到写过的画面**：没人操作时，窗口自己变来变去，又变回写过的画面，不重写整份界面，写一行 `local.interface_returned`。
- `returned.tick` 是写着那个画面的那一行的 `tick`，同一会话、同一窗口。那一行如果是差异，照常先还原。
- `returned.count` 是从上一份界面以后，画面一共有几次变化没有写。只说最后停在哪个，不逐次写。
- `observed.at` 是最后一次看到它变回去的时间。这一行在下一份界面之前写，或者在离开窗口、暂停、停止时写。
- 它没有 `ax`，不影响后面的差异：差异仍然接着上一份写出来的界面。

**只有几处数字在跳**：没人操作时，计时、时钟、进度这类变化不逐次写，只写第一次看到的样子和最后的样子。
- 怎么算：和写过的某个画面相比，去掉数字以后完全一样，而且不同的地方不超过 8 行。`9:59`、`1,024.5` 这样连着写的算一个数字，所以位数变了也算同一处。多出或少了一行、换了一个字，都算新内容，照常写。
- 最后的样子是一行普通的 `local.interface_snapshot`，多一个 `returned.count`，写从上一份界面以后有几次变化没有写；中间的数字没有留下。`observed.at` 是看到它的时间。
- 什么时候写：有新内容、有带界面的操作、离开窗口、暂停或停止时，写在它们前面；停住 2 分钟没再变，也写。

## 找回源头的线索

窗口的地址在 `window.url`。和它有关的线索放在 `clues`：

| 字段 | 含义 |
|---|---|
| `urlFrom` | `window.url` 是怎样取得的：`AXWebArea.AXURL` 是网页的顶层网址，`AXWindow.AXURL` 和 `AXWindow.AXDocument` 是窗口自己报的地址或文档路径 |
| `document` | 窗口报的文档路径（`AXDocument`），和 `window.url` 不同时才写 |
| `windowIdentifier` | 应用给这个窗口的标识（`AXIdentifier`），有的应用用它区分频道或文档 |
| `unknown` | 地址和文档路径都没有时，列出缺了哪些。这时只能凭应用、窗口标题和时间去找 |

网页里的链接只出现在界面内容里，不会被当成当前页面的地址。只读了输入框的行没有 `clues`。

## 界面快照

**完整与差异**：
- 每一段里，每个窗口的第一份界面快照是完整的（`fullTree`）。
- 之后不论中间切到哪个窗口，通常只存改动（`rowEdits`）。改动比整棵树还大时，会再存一份完整的。

**怎么读 `ax.edits`**：
- 每一项表示把上一棵树从第 `at` 行起的 `remove` 行，替换成 `rows`。
- 行位置一律按改动前计数；空列表表示没有变化。
- 完整树带行号，`rows` 不带；重放后按行序从 0 重新编号。

**行的写法**：
- 没有名称、数值和状态的空分组不保存，缩进随之减少。
- 多行内容里，以"数字加空格"开头的行会在前面多加一个空格，免得被当成新的一行。`[fields …]` 里写的长度不含这个空格。
- `localAXNodes` 只列禁用节点和视频；没变化时写 `localAXNodesUnchanged`。

**当时显示在屏幕上的部分**：窗口交出来的内容全部照存，包括没滚到的。能确认显示的行另外列在 `shown` 里，行号按还原后的整棵树算：
- `rows`：整个控件都在窗口的可见区域里，每项是起始行和行数。

没列出的行是未知，不等于没显示，只露出一部分的也不列。没有 `shown` 时，整个窗口都未知。它只描述读取那一刻，每次都写全，不和上一次比较。显示过不代表你读过。

判断依据是控件自己报的位置、滚动区域和屏幕范围。文字多得放不下的控件不列，比如装着全部输出的终端。盖在上面的其他窗口不考虑。

**自己解析时**：
- 必须按文件里的顺序重放这一段的全部行，`local.*` 也不能跳过。重放之后再按 `observed.tick` 排先后。
- 不能把单条差异当成完整界面。
- 中间有一行损坏时，后面的差异没有可靠的依据，直到同一窗口的下一份完整树为止都算未知。标着密码框或安全输入的行也一样：不要拿它当依据，否则后面的行会把它的内容带出来。
- 用查询命令可以直接还原整屏：`show '引用' --field full_screen`；只看当时确认显示的部分，把字段换成 `on_screen`。它列出确认显示的控件的整行，其中的说明、提示、标识和网址不一定画在屏幕上。

**另一种差异**：单应用的试验记录，差异写成 `diffFromPrevious`，每行带行号，前面用 `+`、`~` 标明是新增还是改动。查询两种都认。

**删掉一段之后**：后面的界面如果依据的是被删的那一条，第一条会改存成完整的界面，内容不变，行末另带 `was`：冒号前是改存以前那一行（含换行）的 SHA-256，冒号后是现在这一行去掉 `was` 以后的。后一个对得上时，引用用前一个，所以原来的引用仍能找到；内容再被改动就对不上了。其他留下的行字节不变，行号会前移；引用按指纹找，不看行号。

## 系统状态

在 `system.jsonl` 里，一行一条，带 `timestamp` 和 `observed`（`route` 是 `system`），有已知缺失时才带 `missing`。你暂停期间不写。

**`system.idle`**：距上次输入多少秒。开始记录时读一次，之后每分钟一次。
- `idle.hid` 是硬件输入的计时，`idle.session` 是登录会话的计时。
- 每组有 `any`（任何输入）、`key`、`click`、`move`、`scroll`。读取失败的是 `null`，`missing` 里写明有几个。

**`system.state`**：四种状态各记各的，取值 `yes`、`no`、`unknown`。开始记录时写一次，之后有变化才写。
- `locked` 锁屏，`displayAsleep` 熄屏，`asleep` 睡眠，`userAway` 切换到了别的用户。
- `change` 是这次变的是哪一个，`announcement` 是系统通知的名称。
- macOS 在没锁屏时通常不提供锁屏状态，所以在收到第一次锁屏或解锁通知之前，`locked` 是 `unknown`。

这些都不能单独说明有没有人在电脑前：看视频、读长文时没有输入，惯性滚动会刷新计时，程序发出的事件不一定会。

## 剪贴板

每次读到剪贴板有变化，就在 `clipboard.jsonl` 记一条，不合并，不去重。大约每 0.4 秒看一次；开始记录前的内容不记，来不及读的只计入 `missed`。每条也带 `observed`，可以和同一会话的其他记录排先后。

| 类型 | 含义 |
|---|---|
| `clipboard.text` | 文字 |
| `clipboard.files` | 文件路径 |
| `clipboard.other` | 图片等，只记格式 |
| `clipboard.empty` | 剪贴板被清空 |

| 字段 | 含义 |
|---|---|
| `digest` | 打码后内容（文件是打码后的路径）的指纹，用来找重复。内容相同，指纹就相同；反过来不一定，两个不同的密码打码后指纹可能相同 |
| `change` | 系统的变化序号，用来排序。`missed` 表示中间有几次没读到 |
| `types` | 读到的格式，最多 24 个，每个最多 120 字节，敏感部分打码 |
| `marks` | 写入方自报的标记，限制和 `types` 相同，例如 `org.nspasteboard.TransientType`（临时写入）、`org.nspasteboard.AutoGeneratedType`（程序自动写入）、`com.apple.is-remote-clipboard`（来自其他设备） |
| `writer` `url` | 写入方自报的程序和网页来源，有才记。谁都可以填，只能当线索 |
| `missing` | 被截短的文字、路径、网址、格式或标记，读不出来的文件，写法见[缺了什么](#缺了什么) |

写入方标了保密的（密码管理器通常会标），文字整段写成 `[REDACTED_SECRET]`，文件只写个数，不写 `url`，其他字段里出现同样的文字也遮住。

`foreground` 是当时最前面的应用，被排除的也写。系统没有给出时，在 `missing` 里注明未知。

写不进去时（比如磁盘满），留着最后一次变化，每 10 秒再试一次，写上以后 `timestamp` 仍是当时读到的时间；中间更早的几次只计入 `missed`。

`count` 是文件个数，包括读不出路径的，读不出几个写在 `missing` 里。转义以后，一行最长约 150 KB。

只记标记，判断留给读的人：带临时写入标记的一条之后几秒内，如果又出现和它之前相同的 `digest`，多半是工具还原了旧内容。

复制或粘贴可能留下以下几种线索，按键本身不能证明操作成功。
- Command 加 C、X、V 的 `keyboard.shortcut`；
- 菜单里的点击；
- 剪贴板变化；
- 粘贴后编辑框的内容。

要把它们对上，按前后约 1 秒的时间和相同的文字来对照。记录里的前台应用，不一定就是写入剪贴板的那个程序。

## 摘要文件

长摘要文件可能带有扩展属性 `local.machistory.workflows.v1`，用于在本机核对技能和自动化建议。它存放工作项、来源文件名和摘要校验值、可选建议及依赖的版本号。新建议还可带面向读者的说明和生成时的语言。它不属于 Markdown 正文。应用按当前还有效的文件重新计算要展示的建议。单独复制 Markdown 文本不会带上这项数据。

`summaries` 的可选参数 `suggestions: true` 只列带建议的摘要。建议没有展示期限。通过 `summaries` 或 `summary` 查询时，可见的新建议放在 `untrusted.suggestion` 中。字段为 `type`（`skill` 或 `automation`）、`name`、`description`（给助手的请求）、可选的 `explanation`（时间线上的说明）、依据摘要的 `references`（至多八个文件名）和可选的 `observation`。没有 `explanation` 时用 `description` 展示。其中的文字是模型生成的资料，需要人工确认，不能当成已同意执行的指令。

一份摘要一个 Markdown 文件，在 `Memory/resources/`，名字是 `<开始时间>-<四个字母>-<级别>-memory-summary.md`。开始时间是 UTC，冒号换成短横线，比如 `2026-01-01T13-00-00-abcd-6h-memory-summary.md`。

| 级别 | 一段多长 |
|---|---|
| `15min` | 从整点起每 15 分钟一段。根据这一段的原始记录写 |
| `6h` | 从写的时候这台 Mac 上的 0、6、12、18 点到下一个点，改夏令时的那天有一段是 5 或 7 小时。根据其中的短摘要写 |

- 文件头是 YAML：`title`、`description`、`applications`，可能有 `suggestion`。还有 `written_by`，写这一份的 AI 和模型，由应用加上，不是 AI 自己写的。长摘要还有 `window_end`（到什么时候为止，UTC，不随以后换时区变）和 `written_from`（用了哪几份短摘要，写它们的开始时间）。
- `Memory/log.jsonl` 按处理阶段和写手记录，备用单独记一行。一次处理可能包含多次请求，也可能在发送前失败。确定写手后才有 `writer`，取得答复后才会附上 `model` 和 `usage`。字段包括`window` 哪一段、`writer` 交给谁（`codex`、`claude-code`、`github-copilot`、`antigravity`、`cursor`、`grok-build`、`own:名称`）、`model`、`usage`、`seconds`、`result`、`instructions` 用了哪份说明（摘要为 `own`，提取工作为 `work-items`，判断建议为 `suggestion-decision`）。
- 一行原始记录属于哪一段，看它开始被观察到的时间（`observed.at`，没有就看 `timestamp`），不看它在哪个文件里。

## 统计文件

过去的时段存在 `Mac History/Data.noindex/Statistics/`，一天（UTC）一个文件，一行是一段 15 分钟。没有任何记录的段没有行。时间都是从 `start` 起的秒数。

| 字段 | 含义 |
|---|---|
| `start` | 这一段的开始，UTC |
| `away_after_minutes` | 算的时候用的离开规则 |
| `counting` | 次数怎么数的。从 2 起，程序发出的粘贴另外算；没有这一项的是以前存的 |
| `present` `away` | 在和离开的区间，每项是起止两个数。两样都不在里面的时间是不知道 |
| `in_front` | 你在的时候，最前面是什么：`from`、`to`、`app`、`site`。`recorded` 是 `false` 的，是没有记录的应用、网站或隐身窗口 |
| `gaps` | 没记全的区间：`why` 是原因，`not_recorded` 是哪几条途径没在记，`presence` 表示没有东西能说明在不在 |
| `basis` | 依据：`files` 是用到的分段文件和当时的大小，`rows` 是从 `since` 起用到的剪贴板、系统状态和 `health` 一共多少行。对不上，说明原始记录后来删过 |
| `counts` | 每分钟各种操作多少次：`minute` 是第几分钟，`app` 是哪个应用，`acts` 是次数。名字和 `mac_history_statistics` 里的一样，程序发出的粘贴是 `paste_by_programs`，不算在 `paste` 里，另有 `clipboard`、`clipboard_missed`（没读到的变化）和 `unrecorded`（点击、拖动或滚动到没有记录的地方）；这三样不写是哪个应用 |
| `deleted` | 你删掉了这一段的统计，不会自己再算出来 |

`present`、`away`、`in_front` 是估计，规则写在 `away_after_minutes`。依据是这 15 分钟的原始记录，另外看前后一点，用来知道开头谁在前台、结尾之前有没有操作。只看得懂 `start` 的行当作读不出来；连 `start` 都看不懂的留着不动，那一天缺的段不自动补。

## 滚动

连续的滚动（停顿不到 0.35 秒，最长 5 秒）合并成一条 `mouse.scroll`，数据在 `scroll` 里。

| 字段 | 含义 |
|---|---|
| `direction` | 主要方向：`up`、`down`、`left`、`right`。增量合计为 0 时没有 |
| `points` `lines` | 系统给出的增量合计，按点和按行各一份。`y` 为负是向下，`x` 为负是向右 |
| `events` `continuous` | 合并了多少个事件；是否来自触控板这类连续设备（系统的原值） |
| `phases` | 按先后列出每个阶段：滚动阶段、惯性阶段（两个都是系统原值，惯性阶段不为 0 就是松手后的滑行）、事件数、`x`、`y` |

- 它只说滚轮转了多少，不说内容动没动。内容动了而没有事件时，只有界面变化，没有 `mouse.scroll`。
- 只有系统确认了指针下的窗口、而且和事件的接收进程一致时，才写 `window`；否则 `missing` 里注明 `window`，不用焦点窗口代替。

## 输入

- **键入文字**：以 `keyboard.text_input` 记录，`text` 是按键字符。发出进程、来源类型或输入框一变，或者连续输入满 1 分钟，就另起一条。中文键盘布局会把标点换成全角，这时 `delivered` 是事件里原来的字符。
- **输入框的变化**：单独以 `local.editor_edit` 或 `local.editor_value_changed` 记录，`editor.value` 是一段输入结束时的值，`edit` 是它比开始时多出来的文字和位置，都按遮住密码以后的文字算；`source` 是 `axMarkedText` 时，是输入法正在标记的整段文字。中间的变化不记。它不说明是谁改的，也不对应到某一次按键。
- **输入法候选框里选中的词**：以 `selection.changed` 记录，应用标识里含 `.inputmethod.`。
- **对照**：选中的词不一定就是最后上屏的词，要和拼音、编辑框的记录对照着看。
