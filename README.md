# Codex Usage

Codex Usage 是一款 macOS 菜单栏应用。菜单栏显示 Codex 各额度窗口中的最低剩余百分比。点击图标可查看各窗口的剩余量、按系统时区显示的重置时间和倒计时。账号额度每 1 分钟自动刷新一次，也可在面板中立即刷新。读取失败时，面板会显示错误和上次成功更新时间。

应用调用本机 Codex CLI 的 `account/rateLimits/read`，使用已登录的 ChatGPT 账号。Codex 返回哪些额度窗口，面板就显示哪些窗口。ChatGPT 桌面版自带的 Codex CLI 和常见位置的独立 CLI 均可使用。

## 用量统计

从菜单栏面板点击「查看用量统计」。可选今天、近 7 天、近 30 天、近 90 天或全部。用量分布按项目、模型或会话查看，默认按 Token 用量降序。每行占比都以所选时段的总量为基准，点击行可筛选。窗口也显示 Token 总量、会话数、按日或按月的趋势，以及输入、缓存和输出的构成。会话数按当前筛选条件去重。

统计在本机读取 Codex 的会话和归档用量记录。已绑定的 Codex 项目使用其项目名称，其他会话按 Git 仓库或工作目录归组。支持记录中的实际调用模型。旧日志根据其记录的会话模型归组。菜单栏百分比由账号配额接口提供。

## 构建和运行

需要 macOS 14 或更新版本，以及 Xcode Command Line Tools（Swift 6）。

```sh
./build.sh
open "build/Codex Usage.app"
```

命令会以当前 Mac 的架构构建并本地签名。将应用放在「应用程序」文件夹，然后在面板中打开「登录时启动」。macOS 的登录项状态也可以在「系统设置 → 通用 → 登录项」查看。

```sh
"build/Codex Usage.app/Contents/MacOS/CodexUsage" --check-usage
"build/Codex Usage.app/Contents/MacOS/CodexUsage" --check-local-usage
"build/Codex Usage.app/Contents/MacOS/CodexUsage" --login-status
```

## 相关项目

- [Codex App Server 文档](https://learn.chatgpt.com/docs/app-server#6-rate-limits-chatgpt)
- [Apple Service Management](https://developer.apple.com/documentation/servicemanagement/smappservice)
