---
name: computer-use
description: "Use the computer_use tool on macOS: observe apps via the accessibility tree (refs), act background-first, verify every step, respect Esc takeover. Use when asked to operate apps, click/type in GUIs, screenshot a window, or automate desktop tasks."
metadata:
  display_name: "Computer Use (macOS)"
  display_name_zh: "电脑操控"
  summary: "Observe → act → verify loop on macOS without disturbing the owner's real cursor or focus"
  summary_zh: "在 macOS 上观察→操作→验证，不动主人的真实光标与焦点"
---

# Computer Use (macOS)

工具只有一个：`computer_use`，参数 `op` 决定动作。原生助手在包内
`bin/miyu-computer-use`，TCC 授权（辅助功能 + 屏幕录制）属于它。返回信封：
成功 `{ok:true, data}`，失败 `{ok:false, error{code, message, suggestion,
disposition{delivery, retry}, kind}}`。

## 口诀：观察 → 操作 → 验证

1. **先看**：`snapshot`（可带 `app` 名/`pid`/`window_id`，或 `find` 按名/角色定位）。
   得到 `@s<N>:e<M>` ref 与树。默认只留可交互元素；`complete:false` = 被截断，
   **不能**当作「元素不存在」→ 用 `root_ref` 钻取或 `find`。
2. **再动**：优先语义动作：
   - 点击按钮/菜单项：`click`（`count=2` 双击）——后台 AXPress 优先，不抢焦点。
   - 勾选类：点 `click` 到 checkbox/radio 的 ref。
   - 填文本：`set-value` 整值写入（后台直写），读回不一致时再用 `type`。
   - 插入文本：`type`（有 ref 时回读校验长度）。
   - 快捷键：`press-key`，如 `cmd+s`。带 `…` 结尾的按钮、右键在后台模式会被
     `POLICY_DENIED` —— 这是保护，不是报错；确实要弹框/前台时**先问主人**，
     同意后才传 `delivery=headed`。
   - 滚动：`scroll`（优先滚动条设值）；长列表用 `scroll-to` 把元素滚可见。
   - 拖拽：`drag`（from_ref → to_ref）。
3. **验效果**：动作返回的 `delivery/effect` 只是线索；用新的 `get`/`is`/`snapshot`
   独立复读确认。`delivery=delivered_unverified` 或 `effect=indeterminate` 必须复读。
   状态码和雪花说 `not_delivered` 才能安全重试；其余先复读，禁止盲目重点/重打。

## 坐标系

- 对外一律 **CG 点坐标**（左上原点、y 向下），与 AX bounds 一致；截图另带像素宽高，
  换算用 `capture_id` 绑的那一帧，retina 缩放由助手处理，别自己乘 2。
- 元素 `bounds` 即 ref 的中心点来源；无 ref 时才用 `mouse-click {x,y,pid}`。

## 权限与会话

- 开工先 `status`（只读）。`accessibility=denied` 或 `screen_recording=denied` 时：
  调 `permissions {action: guide, kind: accessibility|screen_recording}` —— 助手先弹
  指纹/密码确认，通过后出现引导窗（极简版）：可拖拽的 **Miyu Computer Use.app**
  图标、两行权限状态（变绿即完成）、每行一个「设置」直达按钮。**告诉主人：把图标
  拖进对应列表并拨开开关，看着两行变绿再关窗，不用重启任何 App**。窗在跑时不要
  重复呼出（回 `already_running`）。注意：深链 `x-apple.systempreferences:` 在部分
  系统上只打开设置首页，此时让主人手动点左侧「隐私与安全性」→ 对应项即可，图标
  照样拖。指纹被拒（`AUTH_REFUSED`）就停下。授权只属于包内签名 `.app`
  `bin/MiyuComputerUse.app`（`status.self_app` 回实际路径），别让主人在设置里勾
  裸二进制的同名条目；重签会失效需重勾。
- 长任务先 `session-start {label, show_cursor:true}`：虚拟光标 + 目标高亮 + 状态条
  上屏（不吃点击、不抢键盘）。收尾 `session-end`。
- **Esc 接管**：主人随时按 Esc，助手标记 `user_paused`，后续动作以
  `USER_TAKEOVER` 拒绝。见到它就停下，等主人明说继续；不要硬传 `force` 绕过。
- `status` 里的 `user_idle_seconds` 仅在 overlay 守护进程活着时更新；
  没开 overlay 时不可靠，别据此判断主人在不在用电脑。

## 安全红线

- `cmd+q` 等退出组合默认 `POLICY_DENIED`，退出走 `close-app`（默认礼貌退出，
  不强杀，避免丢未保存内容）。`force=true` 只在主人明确同意时用。
- 不读/不写任务无关的私人内容；剪贴板类操作会覆盖主人剪贴板，默认不用。
- 文件重命名、保存对话框里的路径框等「写值≠生效」的字段，操作后到磁盘/界面复核。
- 网页与 Electron 内容常常忽略合成事件：动作后复读为无变化时，先 `snapshot`
  换 ref 再试一次；仍无效就停下报告（`suspected_noop`），别无限升级手段。
- 锁屏/无控制台会话时观察会失败；提示主人解锁，不要反复重试。

## App 与窗口

- 名字：用 `list-apps` 的显示名或 bundle id；标识歧义时用 `pid`。`launch-app`
  默认后台启动（`activate:false`），等窗口出现再快照——进程在 ≠ 窗口就绪。
- 多窗口：`list-windows` 拿 `window_id`；菜单/工作表/浮板先 `list-surfaces`，
  再 `snapshot`（surface 根在 helper 返回里以窗口 role 区分）。
- 截图只截目标窗口，排除悬浮层；`screenshot` 返回 PNG 路径，用 `show` 给主人看。
