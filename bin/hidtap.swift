import CoreGraphics
import Foundation

// Post modifier events at HID level (where hardware keys enter).
// Session-level posts (hs.eventtap / System Events) are ignored by Doubao IME,
// so mouse_voice.lua calls this helper instead of synthesizing in-process.
// Usage: hidtap <keycode> [tap|down|up]   (61 = right option, 59 = control, 63 = fn)
//   tap  (default): down, sleep 0.12s, up   —— 供豆包"免按模式"切换型快捷键
//   down / up     : 只发按下 / 只发抬手     —— 供豆包 Fn"按住说话"型快捷键：
//                   独立短命进程发 down 后退出，按住状态由事件流本身保持，
//                   之后另一个进程发 up 结束；实测语音窗随 down 出现、随 up 消失。
let args = Array(CommandLine.arguments.dropFirst())
let code: CGKeyCode = CGKeyCode(Int(args.first ?? "61") ?? 61)
let mode = args.dropFirst().first ?? "tap"

func post(_ isDown: Bool) {
    if let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: isDown) {
        e.post(tap: .cghidEventTap)
    }
}

switch mode {
case "down":
    post(true)
case "up":
    post(false)
default: // tap
    post(true)
    Thread.sleep(forTimeInterval: 0.12)
    post(false)
}
