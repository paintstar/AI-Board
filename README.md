# AI Board

macOS 菜单栏额度查看工具。双击 `dist/AI Board.app`，然后点击菜单栏里的仪表图标。

## GLM Coding Plan

应用从本机 `~/.config/opencode/service.json` 的 `env` 读取以 `ZAI_API_KEY` 开头的配置项。在设置里可以修改这个前缀，也可以选择其他配置文件和智谱国内站或 Z.ai 国际站。每个配置项显示为一个账号，点铅笔可改别名。同一套餐保留一个配置项即可。

应用在启动时刷新，之后默认每 10 分钟刷新一次，也可以关闭定时刷新。改动配置文件后点刷新即可读取新 Key。额度窗口、剩余比例与重置时间以厂商返回为准。刷新失败时会保留上次读数并显示更新时间。

配置文件只读。应用只在请求时读取 Key，并向所选的官方站点发送，只在本机保存显示设置和额度读数。

## Codex

在设置里开启「显示 OpenAI Codex 额度」。应用通过已安装并登录的 Codex CLI 查询额度。如果自动查找失败，可以指定 CLI 文件。

## 构建

需要 macOS 13 或更高版本，以及支持 Swift 6 的 Xcode 或 Command Line Tools。

```bash
bash scripts/build-app.sh
```

生成的应用适用于当前机器的架构。构建完可直接双击 `dist/AI Board.app`。
