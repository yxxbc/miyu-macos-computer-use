# core-split 第一步低风险拆分 — 执行与验证结果

> 范围约束：本目录 `macos-computer-use/research/core-split/` 之外无任何改动；
> `native/main.swift` 未修改（仅读取复制）；未安装/未覆盖任何现有交付物
> （`bin/`、`native/MiyuComputerUse.app`）。背景：`native/main.swift` 2568 行单文件；
> 既有拆分设计为 Foundation/Core/Overlay/Guide/Commands/Daemon/Main 同模块多文件、
> 单二进制交付，`CursorAnnouncer` 协议解 Commands↔OverlayDaemon 循环，线程模型不变。
> 本步只做「按 MARK 机械切分 + 多文件编译验证」，不改逻辑、不引入协议。

## 结论（TL;DR）

- ✅ 编译通过：`swiftc -O` 多文件 14 文件一次编过，退出码 0，产物
  `build/MiyuComputerUse`（Mach-O arm64，495024 bytes）。
- ✅ 与基线等价：同参数编原单文件作基线，诊断警告集合一致（3 类原有警告，
  见下）；`status` op 冒烟响应规范化后 JSON 与基线完全一致（去掉
  `self_path/self_app/self_name/daemon.socket` 等路径类字段后 deep-equal）。
- ✅ 切分可核验：14 个 MARK 段正文拼接 == 原文件第 32–2568 行（脚本断言通过）；
  每文件仅在顶部加同样的 import 块（`main.swift` 额外保留原文件头注释），
  正文逐字未改。

## 文件清单

```
research/core-split/
├── RESULT.md                 # 本文件
├── build.sh                  # 验证构建脚本（find 多文件 swiftc -> build/）
├── build.log                 # 正式编译日志（./build.sh --clean 2>&1 | tee）
├── src/                      # 拆分副本（逻辑原文照搬）
│   ├── FoundationPaths.swift   # 原 32–48    Environment / paths          (26 行*)
│   ├── FoundationJSON.swift    # 原 49–104   JSON helpers                 (65 行*)
│   ├── Store.swift             # 原 105–218  Persistent store             (123 行*)
│   ├── AXPrimitives.swift      # 原 219–308  AX primitives                (99 行*)
│   ├── AppDiscovery.swift      # 原 309–399  App / window discovery       (100 行*)
│   ├── TreeBuilding.swift      # 原 400–497  Tree building                (107 行*)
│   ├── Screenshot.swift        # 原 498–540  Screenshot (SCK)             (52 行*)
│   ├── SyntheticInput.swift    # 原 541–620  Synthetic input              (89 行*)
│   ├── Permissions.swift       # 原 621–714  Permissions                  (103 行*)
│   ├── OverlayDaemon.swift     # 原 715–1194 Overlay daemon               (489 行*)
│   ├── CommandHandlers.swift   # 原 1195–1224 Command handlers (仅 cmdStatus) (39 行*)
│   ├── Daemon.swift            # 原 1225–2388 Daemon + 全部 cmd* + dispatch (1173 行*)
│   ├── GuideWindow.swift       # 原 2389–2516 Permission guide window    (137 行*)
│   └── main.swift              # 原 2517–2568 main + main() 入口          (83 行*)
└── build/
    ├── MiyuComputerUse         # 编译产物（未签名、未组装 .app）
    └── baseline.log            # 基线单文件编译日志（仅对比用）
```

\* 行数为新文件行数（含顶部重复 import 块；`main.swift` 还含原文件头注释 22 行）。
每文件顶部重复：

```swift
import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif
```

### 命名与设计映射说明

- 任务最低要求（Foundation 的 Paths/JSON 两文件 + Main 入口）已满足；
  本步顺带按其余 MARK 全部切齐，故实际 14 文件，仍是纯机械切分、低风险。
- `main.swift` 必须保留此文件名：同模块多文件下，顶层可执行语句 `main()`
  只能位于名为 `main.swift` 的文件。入口逻辑（`overlay-daemon` /
  `guide-window` / `serve` 分派、一次性客户端走 daemon 或回退 `dispatch`）
  原样保留在该文件。
- 尚**未**按 Foundation/Core/Overlay/Guide/Commands/Daemon/Main 目标分组
  重命名/合并：如 `Store/AXPrimitives/AppDiscovery/TreeBuilding/Screenshot/
  SyntheticInput/Permissions` 未来应归入 Core，`Daemon.swift` 内含的全部
  `cmd*` 处理函数（`cmdPermissions`…`cmdBatch`、`dispatch`）未来应拆到
  Commands。见「剩余步骤」。

## 每步命令

在工作区根目录执行（路径均为相对工作区根）。

```bash
# 1) 确认规模与 MARK 边界（只读）
wc -l macos-computer-use/native/main.swift          # 2568
grep -n "MARK" macos-computer-use/native/main.swift # 14 个 MARK

# 2) 按 MARK 切分（一次性 Python，断言每 MARK 行起始 + 拼接==原文 32..2568）
mkdir -p macos-computer-use/research/core-split/src \
         macos-computer-use/research/core-split/build
# （脚本逻辑：以 MARK 行号 [32,49,105,219,309,400,498,541,621,715,1195,1225,2389,2517]
#   为界切片；非入口文件 = 同一 import 块 + 段正文；main.swift = 原头注释
#   (1–22) + import 块 (23–30) + 末段；assert 拼接正文 == 原文第 32 行起全文）

# 3) 写 build.sh 并正式编译（产物只进本目录 build/）
cd macos-computer-use/research/core-split
./build.sh --clean 2>&1 | tee build.log   # 退出码 0

# 4) 基线对比（同 -O/同框架，编原单文件到本目录，编完已删二进制、留日志）
swiftc -O -o build/baseline-singlefile ../../native/main.swift \
  -framework AppKit -framework ApplicationServices \
  -framework ScreenCaptureKit -framework LocalAuthentication 2> build/baseline.log

# 5) 冒烟：两二进制各喂 {"op":"status"}，状态目录隔离在本目录内，规范化比对
echo '{"op":"status"}' | MIYU_COMPUTER_USE_STATE="$PWD/build/smoke-state" \
  ./build/MiyuComputerUse        # exit 0, ok:true
# （基线同法 -> smoke-state2；Python 去掉 self_path/self_app/self_name/
#   daemon.socket 后 deep-equal == True）
```

## build.sh 用法

```bash
./build.sh                # find src/*.swift （排序）-> swiftc -O -> build/MiyuComputerUse
./build.sh --clean        # 构建前 rm -rf build/
OUT=/some/path ./build.sh # 自定义输出（框架集合与原 native/build.sh 一致：
                          # AppKit / ApplicationServices / ScreenCaptureKit / LocalAuthentication）
```

正式落地时同式（脚本注释中已写）：把 `src/` 换成 `native/src/`、输出换成
`$APP/Contents/MacOS/MiyuComputerUse` 即可与现有 `native/build.sh` 的
组装+`codesign` 流程衔接；本目录脚本刻意不做签名/.app 组装。

## 编译日志结论

- 环境：macOS 27.2.1 (26B131)、arm64、Apple Swift 6.4.2
  （`swift-driver 1.168.6 / clang-2100.4.1.1`），目标 `arm64-apple-macosx27.2.0`。
- 正式编译（见 `build.log`）：14 文件全部参与，`swiftc -O` 退出码 **0**，
  产物 `build/MiyuComputerUse`：`Mach-O 64-bit executable arm64`，495024 bytes。
- 警告：仅原有 3 类（拆分与基线集合完全一致，行号随文件变化）：
  1. `treating a forced downcast to 'CFBoolean' as optional will never produce 'nil'` ×2
     （`TreeBuilding.swift` 原 465 行、`Daemon.swift` 原 788 行附近 `v as! CFBoolean`）
  2. `immutable value 'rec' was never used` ×1
     （`Daemon.swift` `cmdScrollTo` 中 `guard let (el, rec)`）
  - 无新增警告、无 error。
- 体积差异属正常：拆分产物 495024 B vs 基线单文件 517472 B（调试信息含源文件路径，
  多文件路径集不同所致）；不含签名（未 codesign），无需也未与已签名交付物比对。
- 冒烟结论：`status` 两二进制 exit 0、`ok:true`，规范化 JSON deep-equal
  （分野仅路径类字段）；本次未给测试二进制 TCC 授权，响应中
  `accessibility/screen_recording` 为 `denied`，属预期（裸二进制身份所致，
  与拆分无关）。冒烟状态目录建在 `build/smoke-state*`，验证后已清理。
- 原文件未动：`native/main.swift` 仍 2568 行、124520 bytes
  （md5 `aa1424914231e2fee9b80dda08c08fb4`，执行期间 mtime 未变）。

## 剩余步骤清单（后续步骤，本步未做）

1. **按目标分组归并/重命名**（仍同模块多文件）：Core 收
   `Store/AXPrimitives/AppDiscovery/TreeBuilding/Screenshot/SyntheticInput/
   Permissions`；从 `Daemon.swift`（1173 行）中切出全部 `cmd*`+`dispatch`
   到 Commands（现 `CommandHandlers.swift` 仅含 `cmdStatus` 一段，
   因原文其后即 Daemon MARK）；保留 DaemonServer/socket/LaunchServices
   启动逻辑于 Daemon；Overlay/Guide/Main 分组同理。每切一刀重跑本目录
   `build.sh` + 基线警告集合比对。
2. **CursorAnnouncer 解循环**：Commands 目前直接引用 OverlayDaemon
   （如会话/光标命令经全局 `overlay` 单例，见 `Store.swift` 末尾
   `let overlay = OverlayDaemon()`），按既有设计抽协议隔离，改后需回归
   `session-start/end`、`cursor-overlay`、`batch` 内嵌 `dispatch` 路径。
3. **收紧 import 与可见性**：各文件顶部现重复全套 import；分组稳定后可
   按需收窄、并把跨文件全局（`env/fm/store/overlay`）与内部 helper 改为
   明确的 `internal`/`private` 边界，避免同模块全局命名污染。
4. **切换正式构建**：把 `native/main.swift` 平移为 `native/src/` 布局，
   `native/build.sh` 的单文件 `swiftc ... native/main.swift` 改为
   `$(find native/src -name '*.swift' | sort)`，其余组装/icon/codesign/
   `bin/` 暂存流程不变；切换前在副本目录用真实签名验证一次 `.app` 构建。
5. **真实 TCC/功能回归**（需已授权的签名 `.app`）：`snapshot/find/get/is`、
   后台点击/`set-value`/滚动、截图、`overlay-daemon` 悬浮层与 Esc 接管、
   `serve` 守护进程经 LaunchServices 拉起、权限引导窗——裸测试二进制
   只能验 `status` 与编译面，功能回归须在签名产物上做。
6. **清理**：确认正式切换后删除本研究目录（或转存为拆分依据存档），
   并更新 `README` 构建章节中的文件路径说明。

## 已验证的等价性证据索引

| 证据 | 位置 |
| --- | --- |
| 切分拼接断言通过（脚本 assert） | 执行记录「partition OK」 |
| 正式多文件编译日志 + 产物 | `build.log`、`build/MiyuComputerUse` |
| 基线编译日志（警告集合比对） | `build/baseline.log` |
| 冒烟规范化 JSON deep-equal | 执行记录（state 目录已清理） |
