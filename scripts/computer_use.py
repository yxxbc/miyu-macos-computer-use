#!/usr/bin/env python3
# Display name: Computer Use (macOS)
# 显示名称：电脑操控 (macOS)
# Description: macOS-only computer use for agents: observe apps through the accessibility tree with stable refs, screenshot windows, and act background-first (AX press / set-value, CGEvent to the target pid) without moving the real cursor or stealing focus; a long-lived daemon (LaunchServices-launched, own TCC identity) serves concurrent socket requests; an optional virtual-cursor overlay shows the agent's target/status and can wave/say greetings, Esc pauses on takeover.
# 描述：仅 macOS 的电脑操控：读无障碍元素树（带稳定 ref）、窗口截图、后台优先操作（AX 点击/设值、定向合成事件），不移动真实光标、不抢焦点；可选虚拟光标悬浮层显示 agent 目标与状态，Esc 接管即暂停。
# Timeout: 120
# Clicall: no
# Venues: local, private
# Parameters:
# {"type": "object", "properties": {
#   "op": {"type": "string", "enum": ["status", "permissions", "session-start", "session-end", "cursor-overlay", "list-apps", "list-windows", "list-surfaces", "launch-app", "close-app", "snapshot", "find", "get", "is", "screenshot", "click", "set-value", "type", "clear", "press-key", "hotkey", "scroll", "scroll-to", "drag", "move-cursor", "mouse-click", "wait", "batch"], "description": "status/permissions: read-only checks (guide/request may open System Settings or prompt). session-start/end: agent session + optional virtual-cursor overlay. cursor-overlay: enable/disable/move/highlight/status. launch-app/close-app/list-*: app and window management. snapshot: AX tree with @s<N>:e<M> refs (drill with root_ref, complete:false means truncated - do not treat as absent). find: name/role search in one snapshot pass. get/is: re-read one ref (verify after actions). screenshot: ScreenCaptureKit PNG path. click/set-value/type/clear/press-key/hotkey/scroll/scroll-to/drag/move-cursor/mouse-click: actions, background-first by default; delivery=headed only when the owner asked for visible operation. wait: condition wait (window/text/surface). batch: ordered steps with per-step results."},
#   "app": {"type": "string", "description": "App display name (as list-apps prints), bundle id, or path. Used by launch-app, snapshot, find, screenshot, list-windows.", "maxLength": 200},
#   "pid": {"type": "integer", "description": "Target process id (from list-apps). Alternative to app name."},
#   "window_id": {"type": "integer", "description": "CGWindowID from list-windows / snapshot. 0 = first/main window."},
#   "window_index": {"type": "integer", "description": "Index into the app's AX window list (snapshot only)."},
#   "ref": {"type": "string", "description": "Element ref from the latest snapshot, e.g. @s3:e12 (bare e12 also works within the newest snapshot). Actions refuse stale refs instead of guessing.", "maxLength": 64},
#   "root_ref": {"type": "string", "description": "snapshot drill-down: build the tree from this element instead of the window root.", "maxLength": 64},
#   "role": {"type": "string", "description": "find filter: AX role, e.g. AXButton, AXTextField.", "maxLength": 64},
#   "name": {"type": "string", "description": "find filter: case-insensitive substring of the element title/description. Also launch-app/close-app target name.", "maxLength": 200},
#   "limit": {"type": "integer", "description": "find: max hits returned (1-500, default 50)."},
#   "interactive_only": {"type": "boolean", "description": "snapshot: keep only actionable elements (default true). Set false for the full tree."},
#   "include_bounds": {"type": "boolean", "description": "snapshot: include point bounds per node (default true)."},
#   "include_screenshot": {"type": "boolean", "description": "snapshot: also capture a window PNG in the same call (needs Screen Recording)."},
#   "max_depth": {"type": "integer", "description": "snapshot: tree depth cap (1-40, default 24)."},
#   "text": {"type": "string", "description": "type: text to insert at the cursor (echo-verified when a ref is given). cursor-overlay status: pill text. wait: text_contains needle is in text_contains.", "maxLength": 4000},
#   "value": {"type": "string", "description": "set-value: full replacement value written via AX (backend, no typing).", "maxLength": 4000},
#   "mode": {"type": "string", "enum": ["append", "replace"], "description": "type mode: append at cursor (default) or replace the field value."},
#   "key": {"type": "string", "description": "press-key: combo like cmd+s, cmd+shift+f5, return, escape, tab, space, f5. Banned quit combos need force=true.", "maxLength": 64},
#   "keys": {"type": "array", "items": {"type": "string"}, "description": "hotkey: key parts, e.g. [cmd, shift, f5]."},
#   "modifiers": {"type": "array", "items": {"type": "string"}, "description": "press-key modifier parts when key is a bare key name (cmd/ctrl/alt/shift)."},
#   "button": {"type": "string", "enum": ["left", "right", "middle"], "description": "click button. right-click in background mode is refused (POLICY_DENIED); use delivery=headed explicitly."},
#   "count": {"type": "integer", "description": "click count: 1 single (default), 2 double, 3 triple."},
#   "delivery": {"type": "string", "enum": ["auto", "background", "headed"], "description": "auto/background: AX semantics first, then post-to-pid pointer (real cursor untouched). headed: brief foreground move + click + cursor restore; only when the owner asked for visible operation."},
#   "dx": {"type": "integer", "description": "scroll: horizontal lines (default 0)."},
#   "dy": {"type": "integer", "description": "scroll: vertical lines, negative up (default -3)."},
#   "from_ref": {"type": "string", "description": "drag source ref.", "maxLength": 64},
#   "to_ref": {"type": "string", "description": "drag destination ref (or use to_x/to_y).", "maxLength": 64},
#   "to_x": {"type": "number", "description": "drag destination x in CG points (top-left origin)."},
#   "to_y": {"type": "number", "description": "drag destination y in CG points."},
#   "x": {"type": "number", "description": "mouse-click / cursor-overlay move: x in CG points."},
#   "y": {"type": "number", "description": "y in CG points."},
#   "bounds": {"type": "array", "items": {"type": "number"}, "description": "cursor-overlay highlight: [x,y,w,h] in CG points."},
#   "action": {"type": "string", "description": "permissions: check|guide|request. cursor-overlay: enable|disable|move|highlight|status|wave|circle|say (wave/circle greet, say shows a typewriter bubble at the virtual cursor). session-start reads label/show_cursor instead."},
#   "kind": {"type": "string", "description": "permissions guide/request: accessibility or screen_recording."},
#   "label": {"type": "string", "description": "session-start: agent label shown on the virtual-cursor badge (default agent).", "maxLength": 64},
#   "show_cursor": {"type": "boolean", "description": "session-start: spawn the virtual-cursor overlay daemon (default true)."},
#   "activate": {"type": "boolean", "description": "launch-app: bring the app forward (default false, background launch)."},
#   "timeout_ms": {"type": "integer", "description": "wait: max milliseconds (0-60000, default 5000)."},
#   "condition": {"type": "string", "enum": ["window", "text", "surface", "sleep"], "description": "wait condition mode."},
#   "title_contains": {"type": "string", "description": "wait window mode: window title substring.", "maxLength": 200},
#   "text_contains": {"type": "string", "description": "wait text mode: substring expected in the ref element title/value.", "maxLength": 400},
#   "predicate": {"type": "string", "enum": ["enabled", "focused", "selected", "checked", "visible"], "description": "is: predicate to evaluate on the ref element."},
#   "steps": {"type": "array", "items": {"type": "object"}, "description": "batch: ordered step objects, each with op plus its parameters (same schema as top level). Non-transactional: earlier steps are not rolled back on failure."},
#   "stop_on_error": {"type": "boolean", "description": "batch: stop at the first failing step (default true)."},
#   "parallel": {"type": "boolean", "description": "batch: run independent steps concurrently (default false). Ordered steps on the same element must stay sequential."},
#   "force": {"type": "boolean", "description": "Override safety refusals (user takeover pause, banned quit combos, headless dialog policy). Only set when the owner explicitly asked."}
# }, "required": ["op"]}
"""macOS Computer Use tool: thin shell over the native miyu-computer-use helper.

The helper binary (bin/miyu-computer-use) does the AX work and holds the
TCC grants; this script resolves it inside the package, forwards the JSON
request, and passes the envelope back. Screenshot PNGs are returned by path
(state dir) so the caller can show them with the show tool.

Errors keep the helper's structured envelope: {ok, error{code, message,
suggestion, disposition{delivery, retry}, kind}}.
"""

import json
import os
import subprocess
import sys

HELPER_NAME = "miyu-computer-use"


def fail(message, code="HELPER_UNAVAILABLE"):
    print(json.dumps({"ok": False, "error": {"code": code, "message": message,
                                              "disposition": {"delivery": "not_delivered", "retry": "safe"}}}))
    sys.exit(1)


def find_helper():
    here = os.path.dirname(os.path.abspath(__file__))
    pkg_root = os.path.dirname(here)
    # Only the signed .app copy may run: TCC grants bind to the bundle
    # identity (bare binaries show up in Settings as anonymous duplicates).
    # (native/ holds sources only.)
    app_bin = os.path.join("MiyuComputerUse.app", "Contents", "MacOS", "MiyuComputerUse")
    candidates = [
        os.environ.get("MIYU_COMPUTER_USE_BIN", ""),
        os.path.join(pkg_root, "bin", app_bin),
        os.path.join(pkg_root, "bin", HELPER_NAME),
        os.path.expanduser("~/.miyu/opt/macos-computer-use/bin/" + app_bin),
        os.path.expanduser("~/.miyu/opt/macos-computer-use/bin/" + HELPER_NAME),
        "/Users/mac/.miyu/opt/macos-computer-use/bin/" + app_bin,
    ]
    for path in candidates:
        if path and os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


def main():
    if sys.platform != "darwin":
        fail("这个包只支持 macOS（当前平台：%s）。" % sys.platform, "UNSUPPORTED_PLATFORM")
    helper = find_helper()
    if not helper:
        fail("找不到原生助手 MiyuComputerUse.app（包内 bin/ 缺失）。先在包目录运行 ./native/build.sh 构建签名 .app，再重装包。")
    try:
        raw_args = os.environ.get("MIYU_ARGS_JSON") or sys.stdin.read()
    except Exception:
        raw_args = "{}"
    try:
        req = json.loads(raw_args) if raw_args.strip() else {}
    except Exception as exc:
        fail("参数不是合法 JSON：%s" % exc, "INVALID_ARGS")
    if not isinstance(req, dict):
        fail("参数必须是 JSON 对象。", "INVALID_ARGS")
    env = dict(os.environ)
    state_dir = env.get("MIYU_STATE_DIR") or env.get("MIYU_SCRIPT_STATE_DIR") or ""
    if state_dir and "MIYU_COMPUTER_USE_STATE" not in env:
        env["MIYU_COMPUTER_USE_STATE"] = state_dir
    # A bare key (not a combo) plus modifiers: fold into a combo for the helper.
    if req.get("op") in ("press-key", "press_key", "press") and req.get("key") and req.get("modifiers"):
        parts = [str(m) for m in req["modifiers"] if m] + [str(req["key"])]
        req["key"] = "+".join(parts)
    payload = json.dumps(req).encode("utf-8")
    try:
        proc = subprocess.run([helper], input=payload, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=env, timeout=115)
    except subprocess.TimeoutExpired:
        fail("原生助手超时（115 秒）。", "TIMEOUT")
    except OSError as exc:
        fail("启动原生助手失败：%s" % exc)
    out = proc.stdout.decode("utf-8", "replace").strip()
    if not out:
        err = proc.stderr.decode("utf-8", "replace").strip()
        fail("原生助手没有输出%s" % (("：" + err[-500:]) if err else ""), "HELPER_NO_OUTPUT")
    # Helper prints exactly one JSON envelope; be forgiving about stray logs.
    for line in reversed(out.splitlines()):
        line = line.strip()
        if line.startswith("{"):
            print(line)
            return
    fail("原生助手输出不是 JSON：%s" % out[:500], "HELPER_BAD_OUTPUT")


if __name__ == "__main__":
    main()
