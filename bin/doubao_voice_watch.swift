// doubao_voice_watch.swift
// 常驻监控：轮询 CGWindowList，只关注 owner == "豆包输入法" 且 layer >= 3 的浮窗
// （语音悬浮条实测约 118x32/status 层）。每次窗口集合有任何变化（出现/消失/换窗号/尺寸变化）
// 都打一行 SET <窗号 layer 尺寸 | ...>，由 Lua 侧解析窗号集合做状态判定。
// 注意豆包松手结束是"关录音窗→开新窗号的处理窗（正在优化，约 2s）→关窗"三段式，
// 只看空↔非空会漏掉换窗，必须上报完整集合。
import CoreGraphics
import Foundation

let targetOwner = "豆包输入法"

func voiceWindows() -> Set<String> {
    let infos = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    var s = Set<String>()
    for w in infos {
        guard let owner = w[kCGWindowOwnerName as String] as? String, owner == targetOwner else { continue }
        let layer = w[kCGWindowLayer as String] as? Int ?? 0
        guard layer >= 3 else { continue }
        let num = w[kCGWindowNumber as String] as? Int ?? 0
        let b = w[kCGWindowBounds as String] as? [String: Any]
        let wh = "\(b?["Width"] ?? "?")x\(b?["Height"] ?? "?")"
        s.insert("\(num) layer=\(layer) \(wh)")
    }
    return s
}

var prev = voiceWindows()
fputs("READY\n", stderr)
print("SET \(prev.sorted().joined(separator: " | "))")
fflush(stdout)
while true {
    Thread.sleep(forTimeInterval: 0.2)
    let cur = voiceWindows()
    if cur != prev {
        print("SET \(cur.sorted().joined(separator: " | "))")
        fflush(stdout)
        prev = cur
    }
}
