import Foundation
enum Words {
    enum mainUI {
        static var `whatYouWorkedOn`: String { isEnglish ? "What you worked on" : "那时在做什么" }
        static var `timeByAppAndWebsite`: String { isEnglish ? "Time by app and website" : "时间花在哪些应用和网站" }
        static var `itemsYouCopied`: String { isEnglish ? "Items you copied" : "复制过的内容" }
        static var `activityByTimeAndApp`: String { isEnglish ? "Activity by time and app" : "按时段和应用查看操作" }
        static var `promptsAndWorkflowSuggestions`: String { isEnglish ? "Prompts and workflow suggestions" : "提示词和来自摘要的建议" }
        static var `sevenDays`: String { isEnglish ? "7 Days" : "7 天" }
        static var `thirtyDays`: String { isEnglish ? "30 Days" : "30 天" }
        static var `custom`: String { isEnglish ? "Custom" : "自选" }
        static var `copied`: String { isEnglish ? "Copied" : "已复制" }
        static var `searchResults`: String { isEnglish ? "Search Results" : "搜索结果" }
        static var `summary`: String { isEnglish ? "Summary" : "摘要全文" }
        static var `searchSummariesClipboardAndRecords`: String { isEnglish ? "Search summaries, clipboard and records" : "搜索摘要、剪贴板和记录" }
        static var `done`: String { isEnglish ? "Done" : "完成" }
        static var `closeSearchEsc`: String { isEnglish ? "Close Search  Esc" : "返回上一步  Esc" }
        static var `backTo`: String { isEnglish ? "Back to " : "返回" }
        static var `backEsc`: String { isEnglish ? "Back  Esc" : "返回  Esc" }
        static var `backToTop`: String { isEnglish ? "Back to Top" : "回到开头" }
        static var `contents`: String { isEnglish ? "Contents" : "目录" }
        static var `jumpToASection`: String { isEnglish ? "Jump to a section" : "跳转到摘要中的章节" }
        static var `copySummary`: String { isEnglish ? "Copy Summary" : "复制摘要全文" }
        static var `copyFilePath`: String { isEnglish ? "Copy File Path" : "复制文件路径" }
        static var `more`: String { isEnglish ? "More" : "更多操作" }
        static var `ideas`: String { isEnglish ? "Ideas" : "灵感" }
        static var `day`: String { isEnglish ? "Day" : "日" }
        static var `viewRecords`: String { isEnglish ? "View Records" : "查看原始记录" }
    }
    enum sharedUI {
        static var `unknownSource`: String { isEnglish ? "Unknown source" : "来源未知" }
        static var `notifications`: String { isEnglish ? "Notification Center" : "通知中心" }
        static var `panels`: String { isEnglish ? "Open and Save" : "打开与存储面板" }
        static var `dock`: String { isEnglish ? "Dock" : "程序坞" }
        static var `finder`: String { isEnglish ? "Finder" : "访达" }
        static var `pinyin`: String { isEnglish ? "Pinyin" : "简体拼音" }
        static var `monitor`: String { isEnglish ? "Activity Monitor" : "活动监视器" }
        static var `spotlight`: String { isEnglish ? "Spotlight" : "聚焦" }
        static var `yesterday`: String { isEnglish ? "Yesterday" : "昨天" }
    }
    enum appMenu {
        static func `movePlabelLeft`(pLabel: String) -> String { isEnglish ? "Move \(pLabel) Left" : "向左移动“\(pLabel)”" }
        static func `movePlabelRight`(pLabel: String) -> String { isEnglish ? "Move \(pLabel) Right" : "向右移动“\(pLabel)”" }
        static func `hidePlabel`(pLabel: String) -> String { isEnglish ? "Hide \(pLabel)" : "隐藏“\(pLabel)”" }
        static func `addPlabel`(pLabel: String) -> String { isEnglish ? "Add \(pLabel)" : "添加“\(pLabel)”" }
        static var `customizeTabs`: String { isEnglish ? "Customize Tabs…" : "自定页面…" }
        static var `searchF`: String { isEnglish ? "Search  ⌘F" : "搜索  ⌘F" }
        static var `view`: String { isEnglish ? "View" : "显示" }
        static var `goToLatest`: String { isEnglish ? "Go to Latest" : "回到最近日期" }
        static var `previousPeriod`: String { isEnglish ? "Previous Period" : "上一个时段" }
        static var `nextPeriod`: String { isEnglish ? "Next Period" : "下一个时段" }
        static var `refresh`: String { isEnglish ? "Refresh" : "刷新" }
        static var `macHistory`: String { isEnglish ? "Mac History" : "电脑历史" }
        static var `quitMacHistory`: String { isEnglish ? "Quit Mac History" : "退出电脑历史" }
        static var `close`: String { isEnglish ? "Close" : "关闭" }
    }
    enum retention {
        static func `countRecords`(count: Int) -> String { isEnglish ? (count == 1 ? "\(count.formatted(.number.locale(interfaceLocale))) record" : "\(count.formatted(.number.locale(interfaceLocale))) records") : "\(count.formatted(.number.locale(interfaceLocale))) 条" }
        static var `forever`: String { isEnglish ? "Forever" : "一直保留" }
        static var `recordRetention`: String { isEnglish ? "Keep Records For" : "原始记录保留" }
        static var `save`: String { isEnglish ? "Save" : "保存" }
        static func `shortenTo`(count: Int) -> String { isEnglish ? (count == 1 ? "Keep records for \(count.formatted(.number.locale(interfaceLocale))) day" : "Keep records for \(count.formatted(.number.locale(interfaceLocale))) days") : "缩短到 \(count.formatted(.number.locale(interfaceLocale))) 天" }
        static func `applyDays`(count: Int) -> String { isEnglish ? (count == 1 ? "Keep \(count.formatted(.number.locale(interfaceLocale))) day" : "Keep \(count.formatted(.number.locale(interfaceLocale))) days") : "改为 \(count.formatted(.number.locale(interfaceLocale))) 天" }
        static var `keepSummaries`: String { isEnglish ? "Older records will be deleted daily. Your summaries and saved stats will be kept." : "以后每天清理。摘要和已保存的统计仍会保留。" }
        static var `about`: String { isEnglish ? "About" : "关于" }
        static var `uninstall`: String { isEnglish ? "Uninstall" : "卸载电脑历史" }
    }
    enum statistics {
        static var `thisTimeIsInTheFuture`: String { isEnglish ? "This time is in the future" : "还没到这个时段" }
        static var `couldnTLoadStatistics`: String { isEnglish ? "Couldn’t load statistics" : "未能读取统计" }
        static var `loadingStatistics`: String { isEnglish ? "Loading statistics…" : "正在读取统计…" }
        static var `noStatisticsAvailable`: String { isEnglish ? "No statistics available" : "没有可用的统计" }
        static var `active`: String { isEnglish ? "Active" : "在电脑前" }
        static var `noUsageTimesAvailable`: String { isEnglish ? "No usage times available" : "没有可用的时长记录" }
        static var `showFullDay`: String { isEnglish ? "Show full day" : "查看全天" }
        static var `copies`: String { isEnglish ? "Copies" : "复制" }
        static var `pastes`: String { isEnglish ? "Pastes" : "粘贴" }
        static var `clicks`: String { isEnglish ? "Clicks" : "点击" }
        static var `scrolls`: String { isEnglish ? "Scrolls" : "滚动" }
        static var `charactersTyped`: String { isEnglish ? "Characters typed" : "输入字符数" }
        static var `websites`: String { isEnglish ? "Websites" : "网站" }
        static func `showTop`(listCount: String, name: String) -> String { isEnglish ? "Show top \(listCount) \(name)" : "显示前 \(listCount) 个\(name)" }
        static func `showAll`(listCount: String, name: String) -> String { isEnglish ? "Show all \(listCount) \(name)" : "显示全部 \(listCount) 个\(name)" }
        static var `showLess`: String { isEnglish ? "Show less" : "收起" }
        static var `separator`: String { isEnglish ? ", " : "，" }
        static var `clearHighlight`: String { isEnglish ? "Clear highlight" : "取消高亮" }
        static var `highlightUsageInTheChart`: String { isEnglish ? "Highlight usage in the chart" : "在图中高亮使用时段" }
        static func `highlightItemlabelInTheChart`(itemLabel: String) -> String { isEnglish ? "Highlight \(itemLabel) in the chart" : "在图中高亮 \(itemLabel) 的使用时段" }
        static var `usageByQuarterHour`: String { isEnglish ? "Usage by quarter hour" : "每 15 分钟用时" }
        static var `hourlyUsage`: String { isEnglish ? "Hourly usage" : "每小时用时" }
        static var `usage`: String { isEnglish ? "Usage" : "所选时段用时" }
        static var `dailyUsage`: String { isEnglish ? "Daily usage" : "每日用时" }
        static var `noRecords`: String { isEnglish ? "No records" : "无记录" }
        static var `noDetails`: String { isEnglish ? "No details" : "暂无明细" }
        static func `clearHighlightForFocuslabel`(focusLabel: String) -> String { isEnglish ? "Clear highlight for \(focusLabel)" : "取消高亮 \(focusLabel)" }
        static var `loadingDetails`: String { isEnglish ? "Loading details" : "正在读取明细" }
        static var `someDetailsUnavailable`: String { isEnglish ? "Some details unavailable" : "部分明细不可用" }
        static var `howUsageIsEstimated`: String { isEnglish ? "How usage is estimated" : "查看用时估算规则" }
        static var `howUsageIsEstimated2`: String { isEnglish ? "How usage is estimated" : "如何估算用时" }
        static func `awayTimeStartsAfterPruleMin`(pRule: String) -> String { isEnglish ? "Away time starts after \(pRule) min of inactivity, or when the Mac locks, sleeps, switches users or turns off the display." : "连续 \(pRule) 分钟无操作、锁屏、熄屏、睡眠或切换用户后，算作离开。" }
        static var `readingOrWatchingVideosCanCount`: String { isEnglish ? "Reading or watching videos can count as time away. Automated input can count as activity." : "长时间阅读或看视频可能算作离开，程序操作也可能计入用时。" }
        static var `appsCountOnlyWhileInFront`: String { isEnglish ? "Apps count only while in front and in use. Website time is included in browser time." : "应用只计你在电脑前时的前台用时，网站用时包含在浏览器中。" }
        static func `usageSinceWhenMayChange`(when: String) -> String { isEnglish ? "Usage since \(when) may change." : "\(when) 起的用时还可能调整。" }
        static var `somePeriodsUseAnEarlierTimeout`: String { isEnglish ? "Some periods use an earlier timeout setting." : "部分时段沿用原来的离开时间设置。" }
        static func `usagetimepunknownOfUnknownActivityIsExcluded`(usagetimePUnknown: String) -> String { isEnglish ? "\(usagetimePUnknown) of unknown activity is excluded from both active and away time." : "有 \(usagetimePUnknown) 无法判断是否在使用电脑，不计入使用或离开时间。" }
        static func `excludedAppsAndWebsitesWereIn`(usagetimePUnrecorded: String) -> String { isEnglish ? "Excluded apps and websites were in front for \(usagetimePUnrecorded)." : "有 \(usagetimePUnrecorded) 的前台活动不在记录范围内。" }
        static func `theFrontmostAppWasUnknownFor`(usagetimePUnnamed: String) -> String { isEnglish ? "The frontmost app was unknown for \(usagetimePUnnamed)." : "有 \(usagetimePUnnamed) 无法确定前台应用。" }
        static var `someRecordsWereDeletedAfterThese`: String { isEnglish ? "Some records were deleted after these statistics were saved." : "部分原始记录已删除，统计仍保留。" }
        static func `unreadableFilesPunreadableMayLowerTotals`(pUnreadable: String) -> String { isEnglish ? "Unreadable files (\(pUnreadable)) may lower totals." : "未能读取 \(pUnreadable) 个文件，统计结果可能偏低。" }
        static func `clipboardChangesWithoutReadableContentPunreadclips`(pUnreadclips: String) -> String { isEnglish ? "Clipboard changes without readable content: \(pUnreadclips)" : "剪贴板有 \(pUnreadclips) 次变化未读到内容。" }
        static func `briefInterruptionsTotalUsagetimepbriefAndAre`(usagetimePBrief: String) -> String { isEnglish ? "Brief interruptions total \(usagetimePBrief) and are omitted below." : "未列出的短暂中断共 \(usagetimePBrief)。" }
        static func `incompleteRecordsLastPgapscountPeriods`(pGapsCount: String) -> String { isEnglish ? "Incomplete records (last \(pGapsCount) periods)" : "记录不全的时段（最近 \(pGapsCount) 段）" }
        static var `incompleteRecords`: String { isEnglish ? "Incomplete records" : "记录不全的时段" }
        static func `valueMin`(value: String) -> String { isEnglish ? "\(value) min" : "\(value) 分" }
        static var `min`: String { isEnglish ? "7.5 min" : "7.5 分" }
        static func `valueHr`(value: String) -> String { isEnglish ? "\(value) hr" : "\(value) 小时" }
        static var `unavailable`: String { isEnglish ? "Unavailable" : "无明细" }
        static var `loading`: String { isEnglish ? "Loading…" : "读取中…" }
        static var `usage2`: String { isEnglish ? "Usage" : "用时" }
        static func `secSec`(sec: String) -> String { isEnglish ? "\(sec) sec" : "\(sec) 秒" }
        static func `minutesMin`(minutes: String) -> String { isEnglish ? "\(minutes) min" : "\(minutes) 分钟" }
        static func `hoursHr`(hours: String) -> String { isEnglish ? "\(hours) hr" : "\(hours) 小时" }
        static func `minutesMin2`(minutes: String) -> String { isEnglish ? " \(minutes) min" : " \(minutes) 分" }
        static var `recordingPaused`: String { isEnglish ? "Recording paused" : "记录已暂停" }
        static var `recordsDeleted`: String { isEnglish ? "Records deleted" : "记录已删除" }
        static var `statisticsDeleted`: String { isEnglish ? "Statistics deleted" : "统计已删除" }
        static var `statisticsUnavailable`: String { isEnglish ? "Statistics unavailable" : "无法读取统计" }
        static var `activityUnknown`: String { isEnglish ? "Activity unknown" : "无法判断使用状态" }
        static var `screenContentUnavailable`: String { isEnglish ? "Screen content unavailable" : "未读到界面内容" }
        static var `clipboardUnavailable`: String { isEnglish ? "Clipboard unavailable" : "未读到剪贴板" }
        static var `someContentUnavailable`: String { isEnglish ? "Some content unavailable" : "部分内容未记录" }
        static var `noRecords2`: String { isEnglish ? "No records" : "没有记录" }
        static var `longestSession`: String { isEnglish ? "Longest session" : "最长连续使用" }
        static var `away`: String { isEnglish ? "Away" : "离开" }
        static var `clipboardChanges`: String { isEnglish ? "Clipboard changes" : "剪贴板变化" }
    }
    enum timeline {
        static var `previous`: String { isEnglish ? "Previous  ⇧⌘[" : "往前  ⇧⌘[" }
        static var `chooseEndDate`: String { isEnglish ? "Choose end date" : "选择结束日期" }
        static var `next`: String { isEnglish ? "Next  ⇧⌘]" : "往后  ⇧⌘]" }
        static var `goToToday`: String { isEnglish ? "Go to today" : "回到今天" }
        static func `latestDays`(storeLength: String) -> String { isEnglish ? "Latest \(storeLength) days" : "回到最近 \(storeLength) 天" }
        static func `latest`(storeLength: String) -> String { isEnglish ? "Last \(storeLength) Days" : "最近 \(storeLength) 天" }
        static var `showFullDay`: String { isEnglish ? ", show full day" : "，查看全天" }
        static var `separator`: String { isEnglish ? "≈ " : "约 " }
        static func `countRecords`(count: Int) -> String { isEnglish ? (count == 1 ? "\(count.formatted(.number.locale(interfaceLocale))) record" : "\(count.formatted(.number.locale(interfaceLocale))) records") : "\(count.formatted(.number.locale(interfaceLocale))) 条记录" }
        static var `chooseDate`: String { isEnglish ? "Choose date" : "选择日期" }
        static var `dateRange`: String { isEnglish ? "Date range" : "时间范围" }
    }
    enum summaries {
        static var `nextDay`: String { isEnglish ? "–next day " : "–次日 " }
        static var `earlyMorning`: String { isEnglish ? "Early morning" : "凌晨" }
        static var `afternoon`: String { isEnglish ? "Afternoon" : "下午" }
        static var `evening`: String { isEnglish ? "Evening" : "晚上" }
        static func `viewCountApps`(count: Int) -> String { isEnglish ? (count == 1 ? "View app" : "View \(count.formatted(.number.locale(interfaceLocale))) apps") : "查看 \(count.formatted(.number.locale(interfaceLocale))) 个应用" }
        static var `viewApps`: String { isEnglish ? "View apps" : "查看应用" }
        static var `sortTopics`: String { isEnglish ? "Sort topics" : "主题排序" }
        static var `mostSummaries`: String { isEnglish ? "Most summaries" : "摘要最多" }
        static var `mostRecent`: String { isEnglish ? "Most recent" : "最近出现" }
        static var `howAreTopicsGrouped`: String { isEnglish ? "How are topics grouped?" : "主题是怎么分的？" }
        static var `topicsComeFromRepeatedPhrasesIn`: String { isEnglish ? "Topics come from repeated phrases in titles and headings. A summary can appear in up to two topics. Within each topic, a recap and the summaries it includes count as one." : "按标题和小标题中重复的词组归类。一份摘要最多出现在两个主题中。同一主题下，汇总和它包含的短摘要只计一份。" }
        static var `loadingSummaries`: String { isEnglish ? "Loading summaries…" : "正在读取摘要…" }
        static var `pressRToTryAgain`: String { isEnglish ? "Press ⌘R to try again." : "请按 ⌘R 重试。" }
        static var `automaticSummariesAreOff`: String { isEnglish ? "Automatic summaries are off" : "未开启自动摘要" }
        static var `noSummariesForThisPeriod`: String { isEnglish ? "No summaries for this period" : "这段时间没有摘要" }
        static var `previousSummary`: String { isEnglish ? "Previous summary" : "查看上一份摘要" }
        static var `previousDay`: String { isEnglish ? "Previous day " : "前一天 " }
        static func `countShortSummaries`(count: Int) -> String { isEnglish ? (count == 1 ? "\(count.formatted(.number.locale(interfaceLocale))) short summary" : "\(count.formatted(.number.locale(interfaceLocale))) short summaries") : "\(count.formatted(.number.locale(interfaceLocale))) 份短摘要" }
        static var `hide`: String { isEnglish ? "Hide " : "收起 " }
        static var `show`: String { isEnglish ? "Show " : "展开 " }
        static var `showLess`: String { isEnglish ? "Show less" : "收起简介" }
        static var `showMore`: String { isEnglish ? "Show more" : "展开简介" }
        static var `readSummary`: String { isEnglish ? "Read summary" : "阅读摘要" }
        static var `copyIntroduction`: String { isEnglish ? "Copy introduction" : "复制简介" }
        static var `copyFullText`: String { isEnglish ? "Copy full text" : "复制全文" }
        static var `earlierProgress`: String { isEnglish ? "Earlier progress" : "此前的进展" }
        static var `background`: String { isEnglish ? "Background" : "相关背景" }
        static var `details`: String { isEnglish ? "Details" : "详细记录" }
        static var `sources`: String { isEnglish ? "Sources" : "引用文件" }
        static var `introduction`: String { isEnglish ? "Introduction" : "简介" }
        static func `byWriter`(writer: String) -> String { isEnglish ? "By \(writer)" : "由 \(writer) 整理" }
        static var `viewRecords`: String { isEnglish ? "  View Records" : "  查看原始记录" }
        static var `viewActivityForThisTimePeriod`: String { isEnglish ? "View activity for this time period" : "查看这个文件对应时段内的所有记录" }
        static var `viewClipboard`: String { isEnglish ? "View clipboard" : "同期剪贴板" }
        static var `viewClipboardEntriesForThisTime`: String { isEnglish ? "View clipboard entries for this time period" : "查看摘要时段内的剪贴板记录" }
        static var `copyFilePath`: String { isEnglish ? "Copy file path" : "复制文件路径" }
        static var `noRecurringTopics`: String { isEnglish ? "No recurring topics" : "没有重复的主题" }
        static var `viewByTime`: String { isEnglish ? "View by time" : "按时间查看" }
        static var `otherSummaries`: String { isEnglish ? "Other summaries" : "其他摘要" }
        static func `countSummaries`(count: Int) -> String { isEnglish ? (count == 1 ? "\(count.formatted(.number.locale(interfaceLocale))) summary" : "\(count.formatted(.number.locale(interfaceLocale))) summaries") : "\(count.formatted(.number.locale(interfaceLocale))) 份摘要" }
        static var `latest`: String { isEnglish ? "Latest " : "最近 " }
        static var `section`: String { isEnglish ? "Section" : "相关章节" }
        static var `morning`: String { isEnglish ? "Morning" : "上午" }
        static var `groupSummaries`: String { isEnglish ? "Group summaries" : "摘要浏览方式" }
        static var `byTime`: String { isEnglish ? "By time" : "按时间" }
        static var `byTopic`: String { isEnglish ? "By topic" : "按主题" }
        static var `earlierSummaries`: String { isEnglish ? "Summarize Past Activity…" : "补写以前的摘要…" }
    }
    enum provider {
        static var `invalidURL`: String { isEnglish ? "Use an HTTPS URL without a username, password, query string, or fragment. HTTP is allowed on localhost." : "请填 HTTPS 地址，不含账号、密码、查询参数或片段。本机可用 HTTP。" }
        static var `nameTooLong`: String { isEnglish ? "Use a name with 60 characters or fewer." : "名称最多 60 个字符。" }
        static var `duplicateURL`: String { isEnglish ? "Use different URLs for the primary and backup services." : "首选和备用不能使用同一个服务地址。" }
        static var `invalidModel`: String { isEnglish ? "Use up to 200 printable ASCII characters, with no spaces or leading hyphens." : "模型名不能包含空格、以短横线开头或超过 200 个英文字符。" }
        static var `otherCompatibleProvider`: String { isEnglish ? "Other Compatible Provider" : "自定义兼容服务" }
        static var `keyDenied`: String { isEnglish ? "The provider rejected this API key. Try a different key." : "服务拒绝了密钥，请更换后重试。" }
        static var `offline`: String { isEnglish ? "Couldn’t connect. Check the URL and try again." : "连不上这个地址，请检查地址后重试。" }
        static var `noModels`: String { isEnglish ? "No models were listed. Enter a model name." : "服务未提供列表，请直接填写模型名。" }
        static var `modelError`: String { isEnglish ? "Couldn’t load the models. Try again or enter a model name." : "读取失败，可以重试或直接填写模型名。" }
        static var `chooseModel`: String { isEnglish ? "Choose Model" : "选择模型" }
        static var `retry`: String { isEnglish ? "Retry" : "重试" }
        static var `backupAi`: String { isEnglish ? "Backup AI" : "备用 AI" }
        static var `primaryAi`: String { isEnglish ? "Primary AI" : "首选 AI" }
        static var `service`: String { isEnglish ? "Service" : "服务" }
        static var `name`: String { isEnglish ? "Name" : "名称" }
        static var `url`: String { isEnglish ? "URL" : "地址" }
        static var `serviceUrl`: String { isEnglish ? "Service URL" : "服务地址" }
        static var `apiKey`: String { isEnglish ? "API Key" : "密钥" }
        static var `getModels`: String { isEnglish ? "Get Models" : "获取模型" }
        static var `modelName`: String { isEnglish ? "Model Name" : "模型名" }
        static var `optional`: String { isEnglish ? "Optional" : "可不填" }
    }
    enum aiPrefs {
        static var `missingApiKey`: String { isEnglish ? "Missing API key" : "缺少密钥" }
        static var `defaultLabel`: String { isEnglish ? "Default" : "默认" }
        static var `allowSearch`: String { isEnglish ? "Search access" : "可以查记录的 AI" }
        static var `aboutHistoryAccess`: String { isEnglish ? "About access" : "接入说明" }
        static var `searchPrivacy`: String { isEnglish ? "What an assistant finds goes into the chat, and to its model provider if it runs in the cloud." : "AI 查到的内容会进入对话。用云端模型时，也会发给模型提供方。" }
        static var `accessChanges`: String { isEnglish ? "Ticking an assistant adds a search tool and, for some, a short reminder to its settings. Unticking removes them." : "勾选后，会在它的设置里加上查询工具，有的还会加一句提示。取消勾选就去掉。" }
        static var `empty`: String { isEnglish ? "No supported assistants found on this Mac" : "这台 Mac 上没找到支持的 AI" }
        static var `otherSupportedAssistants`: String { isEnglish ? "Other Supported Assistants" : "其他支持的 AI" }
        static var `unverifiedConnection`: String { isEnglish ? "Couldn’t verify connection" : "无法确认连接" }
        static var `summaries`: String { isEnglish ? "Summaries" : "写摘要的 AI" }
        static var `primary`: String { isEnglish ? "Primary" : "首选 AI" }
        static var `backup`: String { isEnglish ? "Backup" : "备用 AI" }
        static var `systemDefault`: String { isEnglish ? "System Default" : "跟随系统" }
        static var `otherLanguages`: String { isEnglish ? "Other Languages" : "其他语言" }
        static func `backupActive`(backupName: String) -> String { isEnglish ? "\(backupName) is handling summaries" : "当前由 \(backupName) 代写" }
        static var `changeModel`: String { isEnglish ? "Change Model" : "更改模型" }
        static func `useBackup`(name: String) -> String { isEnglish ? "Use \(name) as your backup AI?" : "将 \(name) 设为备用 AI？" }
        static func `apiDisclosure`(wDestination: String, wModellabel: String, wName: String) -> String { isEnglish ? "\(wName) (\(wModellabel)) will send your activity to \(wDestination), which bills you by usage." : "\(wName)（\(wModellabel)）会把内容发给 \(wDestination)，按用量计费。" }
        static func `providerDisclosure`(wDestination: String, wModellabel: String, wName: String) -> String { isEnglish ? "\(wName) (\(wModellabel)) will use your account to send your activity to \(wDestination) and its model provider. This counts toward your usage limit and may cost extra." : "\(wName)（\(wModellabel)）会用你的账号把内容发给 \(wDestination) 和模型提供方，占用账号额度，可能另外收费。" }
        static func `accountDisclosure`(wDestination: String, wModellabel: String, wName: String) -> String { isEnglish ? "\(wName) (\(wModellabel)) will use your account to send your activity to \(wDestination). This counts toward your usage limit." : "\(wName)（\(wModellabel)）会用你的账号把内容发给 \(wDestination)，占用账号额度。" }
        static var `sharedData`: String { isEnglish ? "It receives your activity, including what you copy in excluded apps, and earlier summaries. Codex, Claude Code and Cursor may also read local files you used and send what they read to their model providers." : "它会收到原始记录和之前的摘要，包括在跳过的应用里复制的内容。Codex、Claude Code 和 Cursor 还可能打开你当时用的本机文件，并发送读到的内容。" }
        static func `modelFor`(writerName: String) -> String { isEnglish ? "Model for \(writerName)" : "\(writerName) 使用的模型" }
        static var `useDefault`: String { isEnglish ? "Use Default" : "使用默认模型" }
        static var `ok`: String { isEnglish ? "OK" : "好" }
        static var `automaticSummaries`: String { isEnglish ? "Automatic Summaries" : "自动写摘要" }
        static var `backupModel`: String { isEnglish ? "Backup Model" : "备用模型" }
        static func `switchAI`(name: String) -> String { isEnglish ? "Switch to \(name) for summaries?" : "换成 \(name) 写摘要？" }
        static func `startAI`(name: String) -> String { isEnglish ? "Let \(name) write summaries?" : "让 \(name) 自动写摘要？" }
        static var `whatIsSent`: String { isEnglish ? "What is sent" : "会发送什么" }
        static var `extraUse`: String { isEnglish ? "After a recap, writers other than Cursor may look for skills or automations to suggest. This may use additional quota." : "汇总后，除 Cursor 外的写摘要 AI 还可能查找适合做成技能或自动化的事，额外占用额度。" }
    }
    enum exclusions {
        static var `apps`: String { isEnglish ? "Apps" : "应用" }
    }
    enum permissions {
        static var `permissions`: String { isEnglish ? "Permissions" : "系统权限" }
    }
    enum catchup {
        static var `lastDay`: String { isEnglish ? "Last 24 hours" : "最近 1 天" }
        static var `lastWeek`: String { isEnglish ? "Last 7 days" : "最近 7 天" }
        static func `countShortSummaries`(count: Int) -> String { isEnglish ? (count == 1 ? "\(count.formatted(.number.locale(interfaceLocale))) short summary" : "\(count.formatted(.number.locale(interfaceLocale))) short summaries") : "\(count.formatted(.number.locale(interfaceLocale))) 段短摘要" }
        static var `separator`: String { isEnglish ? " and " : "、" }
        static func `limitReached`(a: String) -> String { isEnglish ? "You’ve reached your \(a) usage limit" : "\(a) 额度已用完" }
        static func `keyRejected`(a: String) -> String { isEnglish ? "\(a) rejected your API key" : "\(a) 拒绝了密钥" }
        static func `signIn`(a: String) -> String { isEnglish ? "Sign in to \(a)." : "请在 \(a) 中登录。" }
        static func `tryingBackup`(bName: String) -> String { isEnglish ? " Trying \(bName) as a backup." : "正尝试交给备用 \(bName)。" }
        static var `willResume`: String { isEnglish ? " Missed summaries will be added automatically once the service is available." : "恢复后自动补写。" }
        static func `pending`(waitingLabel: String) -> String { isEnglish ? " \(waitingLabel) pending." : "待写 \(waitingLabel)。" }
        static var `changed`: String { isEnglish ? "What is missing has changed. Check again before you start." : "要补写的内容变了，请再看一遍。" }
        static var `pastActivity`: String { isEnglish ? "Summarize Past Activity" : "补写以前的摘要" }
        static var `dateRange`: String { isEnglish ? "Date range" : "补写范围" }
        static var `dates`: String { isEnglish ? "Dates" : "时段" }
        static func `longCount`(planCountsLong: String) -> String { isEnglish ? "\(planCountsLong)" : "\(planCountsLong) 份" }
        static var `empty`: String { isEnglish ? "No missing summaries for these dates." : "这段时间没有缺少的摘要。" }
        static var `chooseFirst`: String { isEnglish ? "Choose who writes summaries in Settings first." : "请先在设置里选写摘要的 AI。" }
        static var `all`: String { isEnglish ? "All" : "全部" }
        static func `countRecaps`(count: Int) -> String { isEnglish ? (count == 1 ? "\(count.formatted(.number.locale(interfaceLocale))) recap" : "\(count.formatted(.number.locale(interfaceLocale))) recaps") : "\(count.formatted(.number.locale(interfaceLocale))) 份汇总" }
        static var `startSummarizing`: String { isEnglish ? "Start" : "开始" }
        static var `minuteSummaries`: String { isEnglish ? "15-minute summaries" : "15 分钟短摘要" }
        static var `hourRecaps`: String { isEnglish ? "6-hour recaps" : "6 小时汇总" }
    }
    enum history {
        static var `unknownApp`: String { isEnglish ? "Unknown app" : "未注明应用" }
        static func `keykindscountActions`(keyKindsCount: String) -> String { isEnglish ? "\(keyKindsCount) actions" : "\(keyKindsCount) 种操作" }
        static func `keyappscountApps`(keyAppsCount: String) -> String { isEnglish ? "\(keyAppsCount) apps" : "\(keyAppsCount) 个应用" }
        static var `clear`: String { isEnglish ? "Clear" : "清除" }
        static var `collapseAll`: String { isEnglish ? "Collapse all" : "全部收起" }
        static var `expandAll`: String { isEnglish ? "Expand all" : "全部展开" }
        static var `groupByApp`: String { isEnglish ? "Group by app" : "按应用分组" }
        static var `loadingClipboard`: String { isEnglish ? "Loading clipboard…" : "正在读取剪贴板…" }
        static var `loadingActivity`: String { isEnglish ? "Loading activity…" : "正在整理记录…" }
        static var `previous`: String { isEnglish ? "Previous" : "上一页" }
        static func `pageIndex`(index: String) -> String { isEnglish ? "Page \(index)" : "第 \(index) 页" }
        static var `next`: String { isEnglish ? "Next" : "下一页" }
        static func `countItems`(count: Int) -> String { isEnglish ? (count == 1 ? "\(count.formatted(.number.locale(interfaceLocale))) item" : "\(count.formatted(.number.locale(interfaceLocale))) items") : "\(count.formatted(.number.locale(interfaceLocale))) 项" }
        static var `hideThisMatch`: String { isEnglish ? "Hide this match" : "隐藏此项" }
        static var `viewOptions`: String { isEnglish ? "View options" : "显示选项" }
        static var `noItemsMatchTheViewOptions`: String { isEnglish ? "No items match the view options" : "没有符合显示条件的内容" }
        static var `noClipboardItemsInThisPeriod`: String { isEnglish ? "No clipboard items in this period" : "这段时间没有剪贴板记录" }
        static var `groupDuplicatesFromTheSameDay`: String { isEnglish ? "Group duplicates from the same day" : "合并同一天的重复内容" }
        static var `showTemporaryAndRestoredItems`: String { isEnglish ? "Show temporary and restored items" : "显示临时写入和恢复的内容" }
        static var `dictationAndTextExpandersCanBriefly`: String { isEnglish ? "Dictation and text expanders can briefly use the clipboard and then restore it." : "语音输入、文本扩展等工具可能先借用剪贴板，再恢复原内容。" }
        static var `showItemsWithoutSavedText`: String { isEnglish ? "Show items without saved text" : "显示没有正文的记录" }
        static var `includesClearedHiddenAndUnsavedItems`: String { isEnglish ? "Includes cleared, hidden and unsaved items." : "包括已清空、已隐藏和未保存正文的记录。" }
        static var `someRecordsCouldnTBeLoaded`: String { isEnglish ? "Some records couldn’t be loaded." : "部分记录未能读取，以下内容可能不完整。" }
        static var `noRecordsInThisPeriod`: String { isEnglish ? "No records in this period" : "这段时间没有记录" }
        static var `noMatchingRecords`: String { isEnglish ? "No matching records" : "没有符合条件的记录" }
        static func `nTotal`(n: String) -> String { isEnglish ? "\(n) total" : "共 \(n) 条" }
        static func `nLoaded`(n: String) -> String { isEnglish ? "\(n) loaded" : "已载入 \(n) 条" }
        static var `expanded`: String { isEnglish ? "Expanded" : "已展开" }
        static var `collapsed`: String { isEnglish ? "Collapsed" : "已收起" }
        static var `loading`: String { isEnglish ? "Loading…" : "正在读取…" }
        static var `showMore`: String { isEnglish ? "Show more" : "显示更多" }
        static var `showActivityAtThisTime`: String { isEnglish ? "Show activity at this time" : "查看当时的原始记录" }
        static var `collapseRecords`: String { isEnglish ? "Collapse records" : "收起记录" }
        static var `expandRecords`: String { isEnglish ? "Expand records" : "展开记录" }
        static var `copyReference`: String { isEnglish ? "Copy reference" : "复制记录引用" }
        static var `referenceCopied`: String { isEnglish ? "Reference copied" : "已复制记录引用" }
        static func `allGrouprowscountEntries`(groupRowsCount: String) -> String { isEnglish ? "All \(groupRowsCount) entries" : "全部 \(groupRowsCount) 次写入" }
        static var `showActivityForEachClipboardEntry`: String { isEnglish ? "Show activity for each clipboard entry" : "按写入时间查看当时的原始记录" }
        static var `unknownApp2`: String { isEnglish ? "Unknown app" : "前台应用未知" }
        static func `appWasActiveADifferentApp`(app: String) -> String { isEnglish ? "\(app) was active. A different app may have written this item." : "当时在用 \(app)，不一定是写入剪贴板的应用" }
        static var `hiddenContent`: String { isEnglish ? "Hidden content" : "已隐藏的内容" }
        static var `activeApp`: String { isEnglish ? "Active app · " : "当时在用 " }
        static var `partial`: String { isEnglish ? "Partial" : "部分内容" }
        static func `grouprowscount`(groupRowsCount: String) -> String { isEnglish ? "×\(groupRowsCount)" : "共 \(groupRowsCount) 次" }
        static func `grouprowscount2`(groupRowsCount: String) -> String { isEnglish ? "×\(groupRowsCount)" : "\(groupRowsCount) 次" }
        static var `scroll`: String { isEnglish ? "Scroll" : "滚动" }
        static var `snapshot`: String { isEnglish ? "Snapshot" : "界面快照" }
        static func `durationS`(duration: String) -> String { isEnglish ? "\(duration) s" : "持续 \(duration) 秒" }
        static var `withinOneSecond`: String { isEnglish ? "Within one second" : "同一秒内" }
        static var `collapse`: String { isEnglish ? "Collapse" : "收起" }
        static func `grouprowscountRecords`(groupRowsCount: String) -> String { isEnglish ? "\(groupRowsCount) records" : "\(groupRowsCount) 条" }
        static var `text`: String { isEnglish ? "text" : "原文" }
        static func `matchInField`(field: String) -> String { isEnglish ? "Match in \(field)" : "在\(field)中找到" }
        static var `actions`: String { isEnglish ? "Actions" : "操作" }
    }
    enum details {
        static var `onlyTheActionAndTimeWere`: String { isEnglish ? "Only the action and time were recorded." : "这条记录只保留了操作和时间。" }
        static func `countChars`(count: Int) -> String { isEnglish ? (count == 1 ? "\(count.formatted(.number.locale(interfaceLocale))) char" : "\(count.formatted(.number.locale(interfaceLocale))) chars") : "\(count.formatted(.number.locale(interfaceLocale))) 字" }
        static var `copyEntireFieldC`: String { isEnglish ? "Copy entire field  ⌘C" : "复制这一项的全部内容  ⌘C" }
        static var `copyAll`: String { isEnglish ? "Copy all" : "复制全部内容" }
        static var `field`: String { isEnglish ? "Field" : "字段" }
        static func `hitnameskeyShownfieldskey`(hitNamesKey: String, shownFieldsKey: String) -> String { isEnglish ? "\(hitNamesKey) · \(shownFieldsKey)" : "\(hitNamesKey)　\(shownFieldsKey) 字" }
        static var `showAllFields`: String { isEnglish ? "Show all fields" : "查看这条记录的所有字段" }
        static var `hideIndentation`: String { isEnglish ? "Hide indentation" : "收起行首缩进" }
        static var `copiesKeepTheOriginalIndentation`: String { isEnglish ? "Copies keep the original indentation." : "只改变显示方式。复制整项时保留原始缩进。" }
        static var `textFieldCleared`: String { isEnglish ? "Text field cleared" : "编辑框已清空" }
        static var `emptyField`: String { isEnglish ? "Empty field" : "此项为空" }
        static var `previous`: String { isEnglish ? "Previous" : "上一段" }
        static func `startEndTotal`(end: String, start: String, total: String) -> String { isEnglish ? "\(start)–\(end) / \(total)" : "\(start)–\(end) / \(total) 字" }
        static var `next`: String { isEnglish ? "Next" : "下一段" }
        static var `start`: String { isEnglish ? "Start" : "开头" }
        static var `textVisibleOnTheScreenAt`: String { isEnglish ? "Text visible on the screen at that time." : "仅列出当时确认在屏幕上显示的界面文字。" }
        static var `reconstructedFromSnapshotsAndMayInclude`: String { isEnglish ? "Reconstructed from snapshots and may include off-screen text." : "由历次快照还原，可能包含当时在屏幕外的内容。" }
        static var `onlyNewAndChangedLinesWere`: String { isEnglish ? "Only new and changed lines were saved." : "本次只记录了新增或替换的行。" }
        static var `theTextFieldDoesNotShow`: String { isEnglish ? "The text field does not show who wrote it or whether it was sent." : "仅记录编辑框内容，无法确认作者或是否已发送。" }
        static var `submittedTextMayDifferFromThe`: String { isEnglish ? "Submitted text may differ from the recorded input." : "按键和上屏文字可能与最终提交的内容不同。" }
        static var `theKeystrokeWasRecordedTheApp`: String { isEnglish ? "The keystroke was recorded. The app’s response is unknown." : "记录了按键，应用是否执行了操作未知。" }
        static var `onlyPartOfTheOriginalContent`: String { isEnglish ? "Only part of the original content was saved." : "记录只保留了部分内容。" }
        static var `source`: String { isEnglish ? "Source" : "记录来源" }
        static var `copyReference`: String { isEnglish ? "Copy reference" : "复制引用" }
        static var `clipboardSourceUnknownOnlyTheActive`: String { isEnglish ? "Clipboard source unknown. Only the active app is shown." : "未注明写入来源，前台应用仅供参考。" }
        static var `clipboardSource`: String { isEnglish ? "Clipboard source · " : "标记的写入来源为 " }
        static func `missedClipboardChangesHitmissed`(hitMissed: String) -> String { isEnglish ? "Missed clipboard changes · \(hitMissed)" : "期间另有 \(hitMissed) 次剪贴板变化未记录。" }
    }
    enum events {
        static var `temporary`: String { isEnglish ? "Temporary" : "临时写入" }
        static var `restored`: String { isEnglish ? "Restored" : "已恢复" }
        static var `likelyRestored`: String { isEnglish ? "Likely restored" : "可能恢复" }
        static var `afterTemporary`: String { isEnglish ? "After temporary" : "临时写入后" }
        static var `otherDevice`: String { isEnglish ? "Other device" : "其他设备" }
        static var `copySavedPart`: String { isEnglish ? "Copy saved part" : "复制已保存的部分" }
        static var `copyPath`: String { isEnglish ? "Copy path" : "复制路径" }
        static var `copy`: String { isEnglish ? "Copy" : "复制内容" }
        static var `textField`: String { isEnglish ? "Text field" : "编辑框" }
        static var `typing`: String { isEnglish ? "Typing" : "文字输入" }
        static var `selection`: String { isEnglish ? "Selection" : "选择" }
        static var `copyKey`: String { isEnglish ? "Copy key" : "复制键" }
        static var `pasteKey`: String { isEnglish ? "Paste key" : "粘贴键" }
        static var `cutKey`: String { isEnglish ? "Cut key" : "剪切键" }
        static var `shortcut`: String { isEnglish ? "Shortcut" : "快捷键" }
        static var `returnLabel`: String { isEnglish ? "Return" : "回车键" }
        static var `submit`: String { isEnglish ? "Submit" : "提交键" }
        static var `escape`: String { isEnglish ? "Escape" : "退出键" }
        static var `click`: String { isEnglish ? "Click" : "点击" }
        static var `contextMenu`: String { isEnglish ? "Context menu" : "快捷菜单" }
        static var `drag`: String { isEnglish ? "Drag" : "拖动" }
        static var `window`: String { isEnglish ? "Window" : "窗口变化" }
        static var `switchIn`: String { isEnglish ? "Switch in" : "切入应用" }
        static var `switchOut`: String { isEnglish ? "Switch out" : "切出应用" }
        static var `system`: String { isEnglish ? "System" : "系统状态" }
        static var `other`: String { isEnglish ? "Other" : "其他" }
        static var `valueChange`: String { isEnglish ? "Value change" : "内容变化" }
        static var `screenChange`: String { isEnglish ? "Screen change" : "界面变化" }
        static var `scrollUp`: String { isEnglish ? "Scroll up" : "向上滚动" }
        static var `scrollDown`: String { isEnglish ? "Scroll down" : "向下滚动" }
        static var `scrollLeft`: String { isEnglish ? "Scroll left" : "向左滚动" }
        static var `scrollRight`: String { isEnglish ? "Scroll right" : "向右滚动" }
        static var `rightClick`: String { isEnglish ? "Right-click" : "右键点击" }
        static var `filePath`: String { isEnglish ? "File path" : "文件路径" }
        static var `clipboardCleared`: String { isEnglish ? "Clipboard cleared" : "剪贴板已清空" }
        static var `unsupportedFormat`: String { isEnglish ? "Unsupported format" : "其他格式，未记录正文" }
        static var `noTextSaved`: String { isEnglish ? "No text saved" : "没有保存正文" }
        static var `clipboardText`: String { isEnglish ? "Clipboard text" : "剪贴板文字" }
        static func `events`(events: String) -> String { isEnglish ? "×\(events)" : "\(events) 次" }
        static var `cleared`: String { isEnglish ? "Cleared" : "已清空" }
        static var `chars`: String { isEnglish ? "0 chars" : "0 字" }
        static var `capturedText`: String { isEnglish ? "Captured text" : "本次记录" }
        static var `visibleText`: String { isEnglish ? "Visible text" : "当时可见" }
        static var `fullScreen`: String { isEnglish ? "Full screen" : "完整界面" }
        static var `thisEdit`: String { isEnglish ? "This edit" : "本次编辑" }
        static var `fullText`: String { isEnglish ? "Full text" : "编辑框全文" }
        static var `keystrokes`: String { isEnglish ? "Keystrokes" : "按键输入" }
        static var `committedText`: String { isEnglish ? "Committed text" : "输入法上屏" }
        static var `keys`: String { isEnglish ? "Keys" : "按键" }
        static var `selectedText`: String { isEnglish ? "Selected text" : "选中文字" }
        static var `selectedItems`: String { isEnglish ? "Selected items" : "选中项目" }
        static var `selectionTarget`: String { isEnglish ? "Selection target" : "选择区域" }
        static var `controlName`: String { isEnglish ? "Control name" : "控件名称" }
        static var `selectedOnClick`: String { isEnglish ? "Selected on click" : "点击时选中" }
        static var `controlValue`: String { isEnglish ? "Control value" : "控件内容" }
        static var `clipboard`: String { isEnglish ? "Clipboard" : "剪贴板内容" }
        static var `sourceWindow`: String { isEnglish ? "Source window" : "拖出窗口" }
        static var `dragSource`: String { isEnglish ? "Drag source" : "拖出控件" }
        static var `targetWindow`: String { isEnglish ? "Target window" : "拖入窗口" }
        static var `dropTarget`: String { isEnglish ? "Drop target" : "拖入控件" }
        static var `document`: String { isEnglish ? "Document" : "文档" }
        static var `windowTitle`: String { isEnglish ? "Window title" : "窗口标题" }
        static var `appName`: String { isEnglish ? "App name" : "应用名称" }
        static var `windowId`: String { isEnglish ? "Window ID" : "窗口标识" }
        static var `openToRetryPreview`: String { isEnglish ? "Open to retry preview" : "无法预览，展开重试" }
        static var `partiallyHidden`: String { isEnglish ? "Partially hidden" : "部分内容已隐藏" }
        static var `hiddenContentCanTBeCopied`: String { isEnglish ? "Hidden content can’t be copied" : "内容已隐藏，无法完整复制" }
        static var `savedPartCopied`: String { isEnglish ? "Saved part copied" : "已复制保存下来的部分" }
        static var `pathCopied`: String { isEnglish ? "Path copied" : "已复制路径" }
        static var `couldnTCopyReopenThisRecord`: String { isEnglish ? "Couldn’t copy. Reopen this record to retry." : "无法复制，请重新打开这条记录" }
        static var `space`: String { isEnglish ? "Space" : "空格" }
        static var `lineBreak`: String { isEnglish ? "Line break" : "换行" }
        static var `empty`: String { isEnglish ? "Empty" : "空内容" }
        static var `whitespace`: String { isEnglish ? "Whitespace" : "空白字符" }
        static var `loadingScreenText`: String { isEnglish ? "Loading screen text…" : "读取界面文字…" }
        static var `loading`: String { isEnglish ? "Loading…" : "读取内容…" }
        static var `leftClick`: String { isEnglish ? "Left click" : "鼠标左键" }
        static var `noNewText`: String { isEnglish ? "No new text" : "无新增文字" }
        static var `noScreenTextSaved`: String { isEnglish ? "No screen text saved" : "未记录界面文字" }
        static var `selectionChanged`: String { isEnglish ? "Selection changed" : "选区变化" }
    }
    enum find {
        static var `all`: String { isEnglish ? "All" : "全部来源" }
        static var `summaries`: String { isEnglish ? "Summaries" : "摘要" }
        static var `activity`: String { isEnglish ? "Activity" : "电脑操作" }
        static var `search`: String { isEnglish ? "Search " : "搜索" }
        static var `someRecordsCouldnTBeLoaded`: String { isEnglish ? "Some records couldn’t be loaded." : "部分记录未能读取。" }
        static func `countResults`(count: Int) -> String { isEnglish ? (count == 1 ? "\(count.formatted(.number.locale(interfaceLocale))) result" : "\(count.formatted(.number.locale(interfaceLocale))) results") : "\(count.formatted(.number.locale(interfaceLocale))) 条" }
        static func `loadedResultsCountGroups`(count: Int, loaded: String) -> String { isEnglish ? (count == 1 ? "\(loaded) results · \(count.formatted(.number.locale(interfaceLocale))) group" : "\(loaded) results · \(count.formatted(.number.locale(interfaceLocale))) groups") : "\(loaded) 条，合并为 \(count.formatted(.number.locale(interfaceLocale))) 组" }
        static var `showing`: String { isEnglish ? "Showing " : "已显示 " }
        static var `source`: String { isEnglish ? "Source" : "来源" }
        static var `time`: String { isEnglish ? "Time" : "时间" }
        static var `allTime`: String { isEnglish ? "All time" : "全部时间" }
        static func `resultnotescount`(resultNotesCount: String) -> String { isEnglish ? "\(resultNotesCount)" : "\(resultNotesCount) 份" }
        static var `moreSummaries`: String { isEnglish ? "More summaries" : "更多摘要" }
        static var `searching`: String { isEnglish ? "Searching…" : "正在搜索…" }
        static var `loadEarlierResults`: String { isEnglish ? "Load earlier results" : "加载更早的结果" }
        static func `countSimilarRecords`(count: Int) -> String { isEnglish ? (count == 1 ? "\(count.formatted(.number.locale(interfaceLocale))) similar record" : "\(count.formatted(.number.locale(interfaceLocale))) similar records") : "另有 \(count.formatted(.number.locale(interfaceLocale))) 条相似记录" }
        static var `activeApp`: String { isEnglish ? "Active app · " : "前台 " }
        static var `today`: String { isEnglish ? "Today" : "今天" }
        static var `noResults`: String { isEnglish ? "No results" : "没有匹配结果" }
    }
    enum toolbar {
        static var `toolbarTabs`: String { isEnglish ? "Toolbar tabs" : "工具栏页面" }
        static var `restoreDefaultLayout`: String { isEnglish ? "Restore Default Layout" : "恢复默认布局" }
        static var `hide`: String { isEnglish ? "Hide" : "隐藏" }
    }
    enum prefs {
        static var `general`: String { isEnglish ? "General" : "通用" }
        static var `recording`: String { isEnglish ? "Recording" : "记录" }
        static var `language`: String { isEnglish ? "Language" : "界面语言" }
        static var `computerActivity`: String { isEnglish ? "Computer activity" : "电脑操作" }
        static var `keepRecordsFor`: String { isEnglish ? "Keep records for" : "原始记录保留" }
    }
    enum common {
        static var `cancel`: String { isEnglish ? "Cancel" : "取消" }
        static var `done`: String { isEnglish ? "Done" : "完成" }
        static var `back`: String { isEnglish ? "Back" : "返回" }
        static var `continue`: String { isEnglish ? "Continue" : "继续" }
        static var `settings`: String { isEnglish ? "Settings" : "设置" }
        static var `chooseAI`: String { isEnglish ? "Choose AI" : "选择 AI" }
        static var `search`: String { isEnglish ? "Search" : "搜索" }
        static var `clipboard`: String { isEnglish ? "Clipboard" : "剪贴板" }
        static var `summary`: String { isEnglish ? "Summary" : "摘要" }
        static var `records`: String { isEnglish ? "Records" : "原始记录" }
        static var `stats`: String { isEnglish ? "Stats" : "统计" }
        static var `model`: String { isEnglish ? "Model" : "模型" }
        static var `language`: String { isEnglish ? "Summary Language" : "摘要语言" }
        static var `useKey`: String { isEnglish ? "Use My Own API Key…" : "用自己的密钥…" }
        static var `none`: String { isEnglish ? "None" : "无" }
        static var `skip`: String { isEnglish ? "Skip" : "跳过" }
    }
    enum flow {
        static var `distinct`: String { isEnglish ? "Use different names and services for the primary and backup providers." : "主写与备用需要不同的名称和服务。" }
        static var `invalidModel`: String { isEnglish ? "Model names can’t start with a hyphen or contain spaces." : "模型名不能以短横线开头，也不能包含空格。" }
    }
}
