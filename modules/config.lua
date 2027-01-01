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
    debug = false,      -- true 则输出日志到控制台与 mouse-voice-debug.log（排查时再打开；含右键判定诊断）
    excludedApps = {      -- 应用黑名单（bundle id 或名称）
        "com.tencent.xinWeChat",
    },
}

-- 虚拟按键面板（modules/keypad.lua）
M.keypad = {
    -- 面板里的 🎤 按钮走"免按模式"点按切换（点一下开、再点一下关），
    -- 必须用切换型快捷键（如 rightalt），不要复用 mouseVoice.key（fn 为按住说话型，点按不生效）
    voiceKey = "rightalt",
}

-- 全局右键鼠标手势（modules/right_gestures.lua）：
-- ← 删除 / ↑ 复制 / ↓ 粘贴 / → 回车；Chrome 额外支持 ↓→ 关闭当前标签页
M.rightGestures = {
    enabled = true,
    excludedApps = {},                    -- 需要排除的应用 bundle id 或名称（默认全应用生效）
    chromeBundleIDs = { "com.google.Chrome" },
    stepPx = 12,                          -- 方向采样步长（像素）
    minLinePx = 30,                       -- 单向直线手势（←↑↓→）所需最小位移（像素）
    minSegmentPx = 25,                    -- 折线手势（↓→）每段所需最小累计位移（像素）
    clickMaxMovePx = 15,                  -- 最大位移不超过此值视为普通右键单击，回放菜单
    showTrail = true,                     -- 拖动手势时实时绘制轨迹线与状态胶囊
    feedback = false,                     -- true 则触发动作时弹出简短提示
    debug = false,                        -- true 则在控制台打印轨迹日志
}

-- 选中快问（modules/selection_ask.lua）：Chrome 里右键 ↑→ 发给 OpenCode，小窗流式显示答案
-- 有选区问选中的文字；无选区自动复制地址栏 URL，询问当前网页的内容
M.selectionAsk = {
    cliPath = "/Applications/OpenCode.app/Contents/Resources/opencode-cli",
    model = "auto",                       -- "auto"=跟随 OpenCode 界面最近选用的模型(含推理档位)；也可写死如 "workbuddy/kimi-k3.2-flash#medium"；""=用 opencode.jsonc 默认
    workDir = os.getenv("HOME") .. "/work/selection-ask", -- 快问专用 OpenCode 项目目录，会话统一归到这里
    timeoutSec = 180,                     -- 单次回答超时秒数
    width = 620,
    height = 500,
    fontSize = 16,                        -- 回复正文字号（点）
}

-- 半小时花样报时（modules/announcer.lua）
M.announcer = {
    dailyDir = "/Volumes/zjl/work/announcer-daily", -- .99 每日生成目录（Mac 侧 Samba 挂载路径）
    allowStaleDaily = true,                         -- 今天尚未生成时，是否复用最近一次的 today.json 音频
    overlaySeconds = 30,                            -- 全屏提醒倒计时秒数
    escGuardSeconds = 3,                            -- 前 N 秒禁用 Esc 防手滑秒关（设为 0 则随时可按 Esc）
    fallbackVoices = { "Tingting", "Meijia" },      -- 本地 say 兜底时轮换的系统中文音色
}

M.debug = true

return M
