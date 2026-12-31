# 排障

报告可能包含时间、应用标识、网站规则和键盘布局。`--check-keys` 还会列出部分按键的键码和字符编码，包括其他应用收到的按键。测试期间请只输入测试字符，分享前先检查报告。安装和更新时出的错，见[安装说明](install.md#出错时)。

## 记录是否在正常运行

先看菜单栏图标，或者问接上的 AI“电脑历史现在在记录吗”。缺权限、暂停、写不进磁盘都会写明。

下面的命令可查看最近三次会话的记录量和分段是否连续。

```sh
"$HOME/Applications/Mac History.app/Contents/MacOS/MacHistory" --query sessions --limit 3
```

`started` 是会话开始时间。`first` 和 `last` 是首末记录的观察时间。报告按动作和应用计数，`gaps` 只统计分段不连续的次数。要看缺录时段，请查[统计](usage.md#统计)。

## 某个应用没有界面内容

先把要查的应用切到前台，再运行下面的命令。这里以访达为例，查其他应用时把 `com.apple.finder` 换成它的 bundle id，比如 Safari 是 `com.apple.Safari`。

```sh
open -n -g -W --stdout /tmp/window-check.txt "$HOME/Applications/Mac History.app" --args --check-window com.apple.finder
```

结果在 `/tmp/window-check.txt` 里。

## 标点或点击记得不对

把上面命令中 `--args` 后的 `--check-window com.apple.finder` 整段换成表里的一组参数。它们都不会替你点击或按键。

| 参数 | 用途 |
|---|---|
| `--check-keys 应用标识` | 在 40 秒内只按测试标点。报告列出键盘布局，以及登录会话和指定应用收到的非字母数字按键的键码与 Unicode 码位 |
| `--check-hits 应用标识` | 抽查当前窗口最多 60 个控件，汇总中心点命中结果和耗时 |
| `--check-taps 秒数` | 统计这段时间里的点击是否都收到了、各归到哪个应用 |
