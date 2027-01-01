-- init.lua

-- 1. 加载工具模块
local utils = require("modules.utils")

-- local clipboard = require("modules.clipboard_manager") -- 停用：双击Command发TG
local announcer = require("modules.announcer")
-- local winLogger = require("modules.window_logger") -- 停用：窗口日志
local shortcuts = require("modules.shortcuts")
-- local audioRouter = require("modules.audio_router") -- 停用：旧版音频路由，已被 audio_switcher 取代
local audioSwitcher = require("modules.audio_switcher")
-- local input = require("modules.app_input") -- 停用：当前不自动管理输入法，详见 README
-- local doubaoVoice = require("modules.doubao_voice") -- 停用：豆包已支持语音结束后自动切回原输入法，无需再监控并切 ABC
-- local mouseGestures = require("modules.mouse_gestures") -- 停用:右键上滑/回车已被 keypad 面板取代
local mouseVoice = require("modules.mouse_voice") -- 鼠标长按语音(左键长按说话,松开结束)
-- local chromeGestures = require("modules.chrome_gestures") -- 停用：已合并到 right_gestures
local rightGestures = require("modules.right_gestures") -- 全局右键手势（←删 ↑复制 ↓粘贴 →回车，Chrome ↓→ 关标签页 / ↑→ 问 OpenCode / ↑← 问 Gemini）
local selectionAsk = require("modules.selection_ask") -- Chrome 选中内容问 OpenCode 的小窗
local geminiAsk = require("modules.gemini_ask") -- Chrome 选中内容/推文问 Gemini APP
local keypad = require("modules.keypad")


audioSwitcher:start()

-- 自动重载配置
utils.autoReload()

-- 初始化模块
-- clipboard.init()
announcer.init()
-- winLogger.init()
shortcuts.init()
-- audioRouter.init()
-- input.start() -- 停用：见上
-- doubaoVoice.start() -- 停用：见上

-- 鼠标手势
-- mouseGestures.init() -- 停用:见上

-- 鼠标长按语音（左键长按 → 豆包语音输入）
mouseVoice.init()

-- 全局右键手势（←删 ↑复制 ↓粘贴 →回车，Chrome ↓→ 关标签页 / ↑→ 问 OpenCode / ↑← 问 Gemini）
selectionAsk.init()
geminiAsk.init()
rightGestures.init()

-- 菜单栏虚拟按键面板(豆包语音 / 退格 / 回车 / 屏幕键盘,可拖动)
keypad.init()
