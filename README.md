# Computer Use (macOS)

给 AI Agent 的 macOS 桌面操控包：读无障碍（AX）元素树带稳定引用，后台优先地
点击/填值/打字/滚动/拖拽，附带不打扰主人的虚拟光标悬浮层。参考
[vercel-labs/agent-desktop](https://github.com/vercel-labs/agent-desktop) 的
「观察→操作→验证 + AX 语义动作 + 纯展示光标」形态，改造成 Miyu 软件包。

## 安装与使用

在 Miyu 里安装本包后，Agent 通过原生工具 `computer_use` 调用（不是
shell 脚本）。源码安装：

```bash
git clone https://github.com/yxxbc/miyu-macos-computer-use.git
cd miyu-macos-computer-use
./native/build.sh            # swiftc + codesign，生成已签名 MiyuComputerUse.app
miyu pkg install ./
```

首次使用需在系统设置里给 **Miyu Computer Use.app** 开两个权限
（见下文「权限」），之后长期有效。

## 架构

```
Miyu 原生工具 computer_use (scripts/computer_use.py, 薄壳转发)
  │ Unix socket (state dir, 0700)
  ▼
serve 守护进程 (LaunchServices 拉起, 自己持有 TCC 授权)
  ├─ AX 元素树观察 + @s<N>:e<M> ref (状态文件于 MIYU_STATE_DIR)
  ├─ 语义动作: AXPress / AXSetValue / AXOpen / ScrollToVisible
  ├─ 后台指针: CGEvent.postToPid (不移动真实光标)
  ├─ 前台兜底 (delivery=headed): 保存→移动→点击→还原真实光标
  ├─ ScreenCaptureKit 窗口截图
  └─ 写命令文件 overlay-cmd.json (不阻塞、不碰 AppKit)
       ▼
     overlay-daemon 子进程 (独立进程, 主 runloop + DisplayLink)
       └─ NSPanel 虚拟光标 + 高亮框 + 状态条 (暂停/结束按钮可点)
```

为什么守护要由 LaunchServices 拉起：子进程默认继承宿主（Miyu）的
responsible 身份，TCC 授权只记在宿主头上，助手自己开的开关永远查不到。
经 `open -n -g MiyuComputerUse.app --args serve` 启动后，守护进程
自成 responsible，授权记在 **Miyu Computer Use.app** 自己名下。

只支持 macOS（Apple Silicon, `targets = ["macos-aarch64"]`）。

## 权限（必读）

macOS 的 TCC 授权按 responsible 进程归属，shell/Python 子进程的授权不可靠，
所以助手是独立签名的守护进程。两个权限：

1. **辅助功能**（macOS 27 显示名为「设备控制与数据访问」）— 读 AX 树、发语义动作（没它什么都看不见）。
2. **屏幕录制** — 仅截图需要；没它截图是白板，AX 观察不受影响。

调 `computer_use {op:"permissions", action:"guide", kind:"accessibility"}`：助手
先弹指纹/密码确认（Touch ID），通过后弹出极简引导窗 —— 可拖拽的
**Miyu Computer Use.app** 图标、两行权限状态（变绿即完成）、每行一个「设置」
直达按钮。两个权限各有自己的列表（辅助功能 / 屏幕录制），图标各拖一次。没有
任何 App 能替你写 TCC 授权，这一步必须本人点；但正常只需勾一次，之后长期
有效。注意深链在部分系统只打开设置首页，手动点左侧「隐私与安全性」→ 对应项
即可。重签（换证书/改二进制）会使授权失效，需要重新勾选。

## 不打扰主人的保证

- 默认后台动作：语义层不移光标、不激活 App、不抢键盘；指针层定向投递到目标进程。
- 悬浮层面板：`nonactivatingPanel`，仅状态条按钮区域拦截点击，其余穿透；
  层级在状态栏之上，菜单上也可见；全 Space/全屏跟随。
- 光标层两态：操作时置顶浮现（状态条写明当前动作），停手 5 秒自动隐藏，
  会话结束立刻关面板停子进程，不常驻桌面。
- 状态条有真按钮：**暂停/继续、结束** 都可点（其余区域穿透）；Esc 同样接管。
- 用户活动中/按 Esc：守护进程标记接管，后续动作以 `USER_TAKEOVER` 拒收，
  agent 等待主人明说继续；`force` 只在主人明确同意时使用。
- 会弹框的动作（`…` 结尾按钮、右键、状态栏图标）在后台模式先拦下报告
  （`POLICY_DENIED`），不擅自前台化。

## 操作面（op 一览）

| 类 | op |
|---|---|
| 状态/权限 | `status`, `permissions` |
| 会话/悬浮层 | `session-start/end`, `cursor-overlay` |
| App/窗口 | `list-apps`, `list-windows`, `list-surfaces`, `launch-app`, `close-app` |
| 观察 | `snapshot`, `find`, `get`, `is`, `screenshot` |
| 动作 | `click`, `set-value`, `type`, `clear`, `press-key`, `hotkey`, `scroll`, `scroll-to`, `drag`, `move-cursor`, `mouse-click` |
| 编排 | `wait`, `batch`（支持 `parallel` 并发独立步骤） |

交付状态如实回报：`delivered_verified / delivered_unverified / not_delivered`
+ `effect: observed / indeterminate / not_observed`，失败带
`code / suggestion / disposition.retry`。`not_delivered` 才可安全重试。

## 并发

守护进程 socket 并发接单、串行分发（光标动画与 AX store 状态需串行，
与 agent-desktop 的 lease 模型一致）；`batch {parallel:true}` 可并发
执行互不依赖的读步骤（如多个 App 的快照/截图）。

## 调研笔记

`research/` 下是开发期的调研与验证记录（社区方案、光标原型、拆分方案），
不是运行时代码；正式实现以 `native/main.swift` 为准。

## 构建

```bash
./native/build.sh          # swiftc + codesign (CU_SIGN_ID=... 可指定证书)
miyu pkg info ./
miyu pkg install ./
```

助手状态（快照/ref 守护 socket）存于 Miyu 的 `MIYU_STATE_DIR`，勿入公开日志；
截图与快照含桌面内容，同样按敏感数据处理。

## 已知边界

- 网页/Electron 内容常忽略合成鼠标事件：语义动作无效且复读无变化时停下报告，
  不无限重试；需要时走该 App 自己的自动化面（CDP 等）。
- 画布/视频/游戏类自绘界面无 AX 节点时，退化为截图 + 坐标点击。
- 锁屏状态下观察与输入均失败，解锁后重新快照。
