import SwiftUI

struct PromptGroup: Identifiable {
    let id: String
    let symbol: String
    let tint: Color
    let name: String
    let lead: String
    let questions: [String]

    static var all: [PromptGroup] {
        [
            PromptGroup(id: "find", symbol: "magnifyingglass", tint: .blue,
                        name: L("找回", "Find"), lead: L("找到看过的内容，或重现当时的操作。", "Find something you saw or retrace your steps."),
                        questions: [
                L("今天上午我看过的那份文档在哪儿？", "Can you find the document I had open this morning?"),
                L("我读过一句话，大意是看一个人的日历就知道他在乎什么。我是在哪儿看到的？", "I read something about how your calendar shows what you really care about. Where did I see that?"),
                L("上个月我是怎么导入这份 CSV 的？", "How did I import this CSV last month?"),
            ]),
            PromptGroup(id: "review", symbol: "doc.text", tint: .orange,
                        name: L("梳理", "Review"), lead: L("回顾做过的事、进展和遗漏。", "See what you did, how far you got and what you missed."),
                        questions: [
                L("今天我忙了哪些事？分别做到哪一步了？", "What did I get done today, and what’s still in progress?"),
                L("这周我的时间主要花在哪几件事上？", "What took up most of my time this week?"),
                L("这周我答应别人的事，哪些可能还没办？", "What did I promise people this week that I might still need to do?"),
                L("最近有哪些事，我做了一半就搁下了？", "What have I started lately and left unfinished?"),
            ]),
            PromptGroup(id: "discover", symbol: "safari", tint: .purple,
                        name: L("发现", "Discover"), lead: L("发现自己的习惯、偏好和行为规律。", "Spot your habits, preferences and patterns of behavior."),
                        questions: [
                L("如果要给这周的我颁个奖，会是什么奖？为什么？", "What award would you give me for this week, and why?"),
                L("我什么时候最能专心？通常又会被什么打断？", "When do I focus best, and what tends to break my concentration?"),
                L("吐槽一下我使用电脑时的习惯。", "Give my computer habits a gentle roast."),
                L("我写东西有什么特点？用我写过的几句话举例。", "What stands out about my writing? Show me a few examples in my own words."),
                L("我最常用哪几个快捷键？", "Which shortcuts do I use most often?"),
            ]),
            PromptGroup(id: "improve", symbol: "chart.line.uptrend.xyaxis", tint: .teal,
                        name: L("改进", "Improve"), lead: L("找到可以改进或交给 AI 的工作。", "Find tasks you could improve or hand off to AI."),
                        questions: [
                L("就我的日常工作方式给我一些反馈。", "Give me some feedback on how I work day to day."),
                L("我经常重复做的事里，哪些最值得先交给 AI？", "Which of my recurring tasks would be good ones to hand off to AI first?"),
                L("以前搁下的想法，有没有哪个现在值得再试试？", "Is there an idea I put aside that’s worth another look now?"),
            ]),
            PromptGroup(id: "create", symbol: "pencil", tint: .pink,
                        name: L("创作", "Create"), lead: L("用过去的记录写总结、清单或提示词。", "Turn past activity into summaries, checklists or prompts."),
                        questions: [
                L("帮我准备一份这周的工作摘要。", "Put together a summary of my work this week."),
                L("我常让 AI 改哪些地方？帮我整理成提示词。", "What changes do I keep asking AI to make? Turn them into prompts for me."),
                L("照着我刚才的操作，列一份下次能用的步骤清单。", "Turn what I just did into a checklist I can follow next time."),
            ]),
        ]
    }
}
