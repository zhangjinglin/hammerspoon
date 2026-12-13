local M = {}

M.hotkeys = {
    clipboard = {"cmd", "shift", "v"}
}

-- 鼠标长按语音（modules/mouse_voice.lua）
M.mouseVoice = {
    enabled = true,
    -- 与豆包"免按模式"里设的快捷键保持一致（合成走 HID 层，见 modules/mouse_voice.lua）
    key = "rightalt",       -- rightalt(右Option) / ctrl / fn / 也可直接写 keycode 数字
    flags = nil,          -- 只有 key 用数字时可能需要手工指定原始 flags
    holdMs = 300,         -- 左键按住多久算长按（仅在可编辑文本内判定，用于区分放光标单击与长按语音；非文本区由 requireEditableElement 拦截）
    moveCancelPx = 25,    -- 位移超过多少像素取消（拖拽选字不受影响）
    maxHoldMs = 120000,   -- 兜底：最长按住时间
    requireEditableElement = true, -- 已重新打开：现 OpenCode 为原生版,AX 文本框识别应可靠;长按仅在可编辑文本处触发
    feedback = false,     -- 已关闭触发提示：它比豆包语音浮窗早约0.5s,会误导提前开口丢首字;以豆包浮窗出现为准
    debug = false,      -- true 则输出日志到控制台（排查时再打开）
    excludedApps = {      -- 应用黑名单（bundle id 或名称）
        "com.tencent.xinWeChat",
    },
}

M.debug = true

return M
