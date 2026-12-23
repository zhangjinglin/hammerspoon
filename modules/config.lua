local M = {}

M.hotkeys = {
    clipboard = {"cmd", "shift", "v"}
}

-- 鼠标长按语音（modules/mouse_voice.lua）
M.mouseVoice = {
    enabled = true,
    -- Fn 按住说话（豆包内置语音键）：模块在长按期间发 HID Fn down、松开时发 up。
    -- Fn 是豆包默认语音键，无需在豆包里另设快捷键/免按模式；合成走 HID 层（见 mouse_voice.lua）
    key = "fn",             -- 必须是"按住说话"型键(fn)；切换型键(rightalt 等单态点按)与本模块的 down/up 语义不兼容，勿换
    flags = nil,          -- 只有 key 用数字时可能需要手工指定原始 flags
    holdMs = 300,         -- 左键按住多久算长按（仅在可编辑文本内判定，用于区分放光标单击与长按语音；非文本区由 requireEditableElement 拦截）
    moveCancelPx = 25,    -- 位移超过多少像素取消（拖拽选字不受影响）
    maxHoldMs = 120000,   -- 兜底：最长按住时间
    requireEditableElement = true, -- 已重新打开：现 OpenCode 为原生版,AX 文本框识别应可靠;长按仅在可编辑文本处触发
    feedback = false,     -- 已关闭触发提示：它比豆包语音浮窗早约0.5s,会误导提前开口丢首字;以豆包浮窗出现为准
    debug = false,      -- true 则输出日志到控制台（排查时再打开；含右键判定诊断）
    excludedApps = {      -- 应用黑名单（bundle id 或名称）
        "com.tencent.xinWeChat",
    },
}

M.debug = true

return M
