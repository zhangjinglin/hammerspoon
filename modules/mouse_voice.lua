-- modules/mouse_voice.lua
-- 鼠标左键长按 → HID 点按一次右 Option 启动 → 松开左键再点按一次结束
--
-- 原理：豆包"免按模式"设为右 Option（按一次开始、按任意键结束）。
-- 实测会话层合成（hs.eventtap / System Events）豆包直接无视，必须走 HID 层，
-- 所以经 bin/hidtap（CGEventPost kCGHIDEventTap）发修饰键点按，已验证可开关语音窗。
--   按下左键 → 0.5s 内没移动且光标下是可编辑文本 → HID 点按一次启动语音
--   松开左键 → 再 HID 点按一次（免按模式下任意键都可结束）→ 豆包结束识别、文字上屏
-- 注意：左键事件不吞（回调返回 false），普通点击/双击/拖拽选字不受影响；
-- 唯一例外：输入框内已有选中文本时右键单击直接删除选区（不弹菜单，见 onRightMouseDown）。
-- 可靠性（2026-12-23 修"松开后语音窗不关、文字不上屏"）：
--  1) hidtap 点按全部入队串行执行（见 pumpTapQueue），杜绝两个进程 down/up 交错反转开关；
--  2) 结束点按后借 doubao_voice 监控的豆包浮窗窗号做确认：4/7/10.5s 三次检查，
--     窗号与松手时原封不动才补发点按（见 scheduleEndVerify；豆包处理窗是新窗号，
--     窗号变化即证明结束已生效，处理期（约 2s）内不补发以免把语音重开）；
--  3) 监听 tapDisabledByTimeout/UserInput 自动重启用 eventtap；若 mouseUp 仍丢失导致
--     状态卡在 active，下一次 mouseDown 会先结束语音再重新走长按流程（见 onMouseDown）。

local M = {}

local config = require("modules.config").mouseVoice or {}
local doubaoVoice = require("modules.doubao_voice")

local ENABLED          = config.enabled ~= false
local KEY_NAME         = config.key or "rightalt"
local EXTRA_FLAGS      = config.flags
local HOLD_MS          = config.holdMs or 1200
local MOVE_CANCEL_PX   = config.moveCancelPx or 25
local MAX_HOLD_MS      = config.maxHoldMs or 120000
local EXCLUDED_APPS    = config.excludedApps or { "com.tencent.xinWeChat" }
local REQUIRE_EDITABLE = config.requireEditableElement ~= false
local FEEDBACK         = config.feedback ~= false
local DEBUG            = config.debug ~= false

-- 判定"光标下是可编辑文本"的 role 白名单
local EDITABLE_ROLES = {
    AXTextField = true,
    AXTextArea = true,
    AXSearchField = true,
    AXComboBox = true,
    AXSecureTextField = true,
}

-- 可选的语音快捷键（默认右 Option；与豆包设置里的快捷键保持一致）
local KEY_TABLE
do
    local rf = hs.eventtap.event.rawFlagMasks

    -- nil 与 0 都安全地忽略，避免某个原始 flag 在这个版本里不存在时整份配置加载失败
    local function mask(...)
        local v = 0
        for _, f in ipairs({ ... }) do
            if type(f) == "number" then v = v | f end
        end
        return v
    end

    local function entry(keyname, flags)
        local code = hs.keycodes.map[keyname]
        if not code then return nil end
        return { code = code, flags = flags or 0 }
    end

    local fnFlags = mask(rf.secondaryFn)
    local altFlags = mask(rf.alternate)
    local rightAltFlags = mask(rf.alternate, rf.deviceRightAlternate)
    local cmdFlags = mask(rf.command)
    local rightCmdFlags = mask(rf.command, rf.deviceRightCommand)
    local ctrlFlags = mask(rf.control)
    local rightCtrlFlags = mask(rf.control, rf.deviceRightControl)
    local shiftFlags = mask(rf.shift)
    local rightShiftFlags = mask(rf.shift, rf.deviceRightShift)

    KEY_TABLE = {
        rightalt = entry("rightalt", rightAltFlags),
        rightoption = entry("rightalt", rightAltFlags),
        alt = entry("alt", altFlags),
        leftalt = entry("alt", altFlags),
        rightcmd = entry("rightcmd", rightCmdFlags),
        rightcommand = entry("rightcmd", rightCmdFlags),
        cmd = entry("cmd", cmdFlags),
        rightctrl = entry("rightctrl", rightCtrlFlags),
        rightcontrol = entry("rightctrl", rightCtrlFlags),
        ctrl = entry("ctrl", ctrlFlags),
        rightshift = entry("rightshift", rightShiftFlags),
        shift = entry("shift", shiftFlags),
        fn = entry("fn", fnFlags),
    }
end

local VOICE_KEY = KEY_TABLE[KEY_NAME]
if not VOICE_KEY and type(KEY_NAME) == "number" then
    VOICE_KEY = { code = KEY_NAME, flags = EXTRA_FLAGS or 0 }
end

-- 运行状态
local state = "idle" -- idle | armed | active
local pressPoint = nil
local armTimer = nil
local guardTimer = nil
local keyDown = false
local tap = nil

local function log(fmt, ...)
    if DEBUG then
        print("[mouse-voice] " .. string.format(fmt, ...))
    end
end

local function alert(msg, seconds)
    if FEEDBACK then
        hs.alert.show(msg, seconds or 1)
    end
end

local function stopTimer(t)
    if t then
        t:stop()
    end
    return nil
end

-- 合成 flagsChanged 事件
local function postFlags(flags)
    local e = hs.eventtap.event.newEvent()
    e:setType(hs.eventtap.event.types.flagsChanged)
    e:setKeyCode(VOICE_KEY.code)
    e:rawFlags(flags)
    e:post()
end

-- 会话层合成豆包不认，必须走 HID 层（bin/hidtap），已实测可开关语音窗
local HID_BIN = os.getenv("HOME") .. "/.hammerspoon/bin/hidtap"

-- 豆包"免按模式"是盲切换：点按一次启动，再点按一次结束，没有任何状态回执。
-- 因此点按必须严格串行：hidtap 进程自身要睡 0.12s，若下一次点按在上一次
-- 还没跑完时就并发启动，两个进程的 down/up 会在 HID 层交错，
-- "开→关"可能变成"关→开"，之后每次开关全部反向。故用队列保证一次只有一个 hidtap 在跑。
local tapInFlight = false
local tapQueue = {}

local function pumpTapQueue()
    if tapInFlight then return end
    local item = table.remove(tapQueue, 1)
    if not item then return end
    tapInFlight = true
    local t = hs.task.new(HID_BIN, function()
        tapInFlight = false
        pumpTapQueue()
    end, function() end, { tostring(VOICE_KEY.code) })
    if t and t:start() then
        log("HID 点按快捷键 %s (code=%s) 一次 (%s)", tostring(KEY_NAME), tostring(VOICE_KEY.code),
            tostring(item.reason or ""))
    else
        tapInFlight = false
        log("hidtap 启动失败 (%s)", tostring(item.reason or ""))
        pumpTapQueue()
    end
end

-- 豆包"免按模式"：点按一次启动（任意键结束），这里每次调都发一次 HID 点按（入队串行执行）
local function tapVoiceKey(reason)
    table.insert(tapQueue, { reason = reason })
    pumpTapQueue()
end

-- 结束确认：借 doubao_voice 监控的豆包浮窗窗号集合，确认松开后的结束点按是否真的生效。
-- 判据是"窗号原封不动"而非"窗还在"：豆包结束是三段式（关录音窗→开新窗号的"正在优化"
-- 处理窗→关窗），且处理窗要留约 2s，所以点按生效后窗号必然变化（或变空）；反之若点按被吞，
-- 录音窗号会原封不动（实测 2026-12-23 的日志）。故只在"检查时刻窗号集合与松手时完全一致
-- 且非空"时才补发，且故意等到 4s 起（处理窗早已结束或换号），避免在处理期补点把语音重开。
-- 补发后若生效窗号会变/变空，后续检查自动跳过；若仍没生效，最多补 3 次。
local END_VERIFY_DELAYS = { 4.0, 7.0, 10.5 } -- 秒，与豆包"处理中"窗的约 2s 寿命拉开距离
local verifyTimers = {}

local function stopEndVerify()
    for _, t in ipairs(verifyTimers) do
        t:stop()
    end
    verifyTimers = {}
end

local function scheduleEndVerify()
    stopEndVerify()
    if not doubaoVoice.isWatcherRunning() then return end
    local sigAtFinish = doubaoVoice.windowSignature()
    if sigAtFinish == "" then return end -- 松手瞬间已在关窗流程里（或本就没开窗），无需确认
    for i, delay in ipairs(END_VERIFY_DELAYS) do
        verifyTimers[#verifyTimers + 1] = hs.timer.doAfter(delay, function()
            if doubaoVoice.isVoiceOn()
                and doubaoVoice.windowSignature() == sigAtFinish then
                log("松开 %.1fs 后录音窗号 %s 原封不动，结束点按未生效，补点按（第 %d 次确认）",
                    delay, sigAtFinish, i)
                tapVoiceKey("end-verify-" .. i)
            end
        end)
    end
end

function M.press()
    if keyDown then return end
    postFlags(VOICE_KEY.flags)
    keyDown = true
    log("按住快捷键 %s (keycode=%s flags=%s)", tostring(KEY_NAME), tostring(VOICE_KEY.code),
        tostring(VOICE_KEY.flags))
end

function M.release(reason)
    if not keyDown then return end
    postFlags(0)
    keyDown = false
    log("释放快捷键 (%s)", tostring(reason or ""))
end

local function axAttr(el, name)
    if not el then return nil end
    local ok, v = pcall(function() return el:attributeValue(name) end)
    if ok then return v end
    return nil
end

-- 光标下（或向上 4 层）是否是可编辑文本元素
local function editableElementUnder(point)
    local el = hs.axuielement.systemElementAtPosition(point)
    for _ = 1, 4 do
        if not el then return nil end
        local role = axAttr(el, "AXRole")
        if role and EDITABLE_ROLES[role] then
            return el
        end
        local parent = axAttr(el, "AXParent")
        if not parent then return nil end
        el = parent
    end
    return nil
end

-- 当前焦点元素是否可编辑文本
local function focusedEditable()
    local sys = hs.axuielement.systemWideElement()
    local el = axAttr(sys, "AXFocusedUIElement")
    for _ = 1, 4 do
        if not el then return nil end
        local role = axAttr(el, "AXRole")
        if role and EDITABLE_ROLES[role] then
            return el
        end
        el = axAttr(el, "AXParent")
    end
    return nil
end

local function inEditableText(point)
    local ok, result = pcall(function()
        return (editableElementUnder(point) ~= nil) or (focusedEditable() ~= nil)
    end)
    if not ok then
        log("AX 查询异常: %s", tostring(result))
        return false
    end
    return result
end

local function frontApp()
    return hs.application.frontmostApplication()
        or (hs.window.focusedWindow() and hs.window.focusedWindow():application())
end

local function isExcludedApp()
    local app = frontApp()
    if not app then return false end
    local id, name = app:bundleID(), app:name()
    for _, ex in ipairs(EXCLUDED_APPS) do
        if ex == id or ex == name then
            log("应用在排除列表: %s", tostring(name))
            return true
        end
    end
    return false
end

local function movedTooFar(point)
    if not pressPoint then return false end
    return math.abs(point.x - pressPoint.x) > MOVE_CANCEL_PX
        or math.abs(point.y - pressPoint.y) > MOVE_CANCEL_PX
end

local function reset()
    armTimer = stopTimer(armTimer)
    guardTimer = stopTimer(guardTimer)
    state = "idle"
    pressPoint = nil
end

-- 长按达到阈值：真正开始语音
local function onHoldReached()
    armTimer = nil
    if state ~= "armed" then return end

    local point = hs.mouse.absolutePosition()
    if movedTooFar(point) then
        log("长按期间移动超过 %dpx，取消", MOVE_CANCEL_PX)
        reset()
        return
    end
    if isExcludedApp() then
        reset()
        return
    end
    if REQUIRE_EDITABLE and not inEditableText(point) then
        log("光标下不是可编辑文本，忽略")
        reset()
        return
    end

    state = "active"
    keyDown = true
    stopEndVerify() -- 上一次结束的确认重试就此作废，避免启动后又被"补结束"关掉
    tapVoiceKey("start")
    alert("🎤 说话中，松开结束", 0.8)

    -- 兜底：鼠标抬起事件丢失时不至于让豆包一直停在语音状态
    guardTimer = hs.timer.doAfter(MAX_HOLD_MS / 1000, function()
        log("超过最长时间，强制结束语音")
        M.finish("timeout")
    end)
end

function M.finish(reason)
    local wasActive = (state == "active")
    reset()
    if wasActive then
        keyDown = false
        tapVoiceKey(reason or "mouseup")
        scheduleEndVerify()
    end
end

local function onMouseDown(event)
    if state == "active" then
        -- 上次的 mouseUp 丢了（tap 被系统禁用/休眠唤醒等），状态卡在 active：
        -- 若继续无视这次按下，用户就没有任何办法把语音关掉。先按正常结束流程关掉语音窗，
        -- 再把这一次按下当作全新长按继续走（0.3s 后重新开始语音）。
        log("检测到状态卡在 active（上次抬手事件丢失），先结束语音再重新开始")
        M.finish("stuck-recovery")
    elseif state == "armed" then
        reset()
    end
    pressPoint = event:location()
    state = "armed"
    armTimer = hs.timer.doAfter(HOLD_MS / 1000, onHoldReached)
    return false
end

local function onMouseUp()
    if state == "armed" then
        reset()
    elseif state == "active" then
        M.finish("mouseup")
    end
    return false
end

local function onMouseDragged(event)
    if state == "idle" then return false end
    if movedTooFar(event:location()) then
        if state == "armed" then
            log("拖拽，取消长按计时")
            reset()
        else
            log("拖拽中，结束语音")
            M.finish("drag")
        end
    end
    return false
end


-- 焦点可编辑元素里是否有选区文本（右键删除的判定：无选区时右键恢复系统菜单）
local function focusedSelectedText(point)
    local sys = hs.axuielement.systemWideElement()
    local el = axAttr(sys, "AXFocusedUIElement")
    for _ = 1, 4 do
        if not el then return false end
        local role = axAttr(el, "AXRole")
        if role and EDITABLE_ROLES[role] and role ~= "AXSecureTextField" then
            local sel = axAttr(el, "AXSelectedText")
            if type(sel) ~= "string" or sel == "" then return false end
            -- 全选时放行系统菜单（浏览器地址栏点击通常全选 URL，右键意图多为复制）
            local val = axAttr(el, "AXValue")
            if type(val) == "string" and val ~= "" and sel == val then
                return false
            end
            -- 鼠标须在该元素范围内（取不到 frame 时退回只看焦点选区）
            local pos = axAttr(el, "AXPosition")
            local size = axAttr(el, "AXSize")
            if type(pos) == "table" and type(size) == "table"
                and pos.x and pos.y and size.w and size.h then
                if point.x < pos.x or point.y < pos.y
                    or point.x > pos.x + size.w or point.y > pos.y + size.h then
                    return false
                end
            end
            return true
        end
        el = axAttr(el, "AXParent")
    end
    return false
end

-- 选中文本时右键单击 = 直接删除选区（吞掉右键，不弹菜单）；否则放行系统菜单
local swallowRightUp = false
local function onRightMouseDown(event)
    if isExcludedApp() then return false end
    if focusedSelectedText(event:location()) then
        swallowRightUp = true
        hs.eventtap.keyStroke({}, "delete")
        log("右键删除选中文本")
        return true
    end
    return false
end

local function onRightMouseUp()
    if swallowRightUp then
        swallowRightUp = false
        return true
    end
    return false
end

function M.init()
    if not ENABLED then
        print("[mouse-voice] 已在 config.mouseVoice.enabled 中关闭")
        return
    end
    if not VOICE_KEY then
        print("[mouse-voice] 未知的 config.mouseVoice.key: " .. tostring(KEY_NAME))
        return
    end

    -- 上次异常退出可能留下按住状态
    postFlags(0)

    -- 启动豆包语音窗监控（只读状态源，供结束确认/补发使用）；失败时静默降级为原来的盲切换
    local okWatch, errWatch = pcall(function() doubaoVoice.start() end)
    if not okWatch then
        print("[mouse-voice] 语音窗监控启动失败，结束确认不可用: " .. tostring(errWatch))
    end

    local types = hs.eventtap.event.types
    local eventTypes = {
        types.leftMouseDown,
        types.leftMouseUp,
        types.leftMouseDragged,
        types.rightMouseDown,
        types.rightMouseUp,
    }
    -- tap 被系统禁用时（回调超时/用户输入导致）若不监听这两个类型就永远收不到后续事件，
    -- mouseUp 也会跟着丢；监听到就立即重新启用（Hammerspoon 无自动重启用）
    local tapDisabledByTimeout = types.tapDisabledByTimeout
    local tapDisabledByUserInput = types.tapDisabledByUserInput
    if tapDisabledByTimeout then table.insert(eventTypes, tapDisabledByTimeout) end
    if tapDisabledByUserInput then table.insert(eventTypes, tapDisabledByUserInput) end

    tap = hs.eventtap.new(eventTypes, function(event)
        local t = event:getType()
        if t == types.leftMouseDown then
            return onMouseDown(event)
        elseif t == types.leftMouseUp then
            return onMouseUp()
        elseif t == types.rightMouseDown then
            return onRightMouseDown(event)
        elseif t == types.rightMouseUp then
            return onRightMouseUp()
        elseif (tapDisabledByTimeout and t == tapDisabledByTimeout)
            or (tapDisabledByUserInput and t == tapDisabledByUserInput) then
            log("eventtap 被系统禁用（type=%s），重新启用", tostring(t))
            if tap then tap:enable() end
            return false
        else
            return onMouseDragged(event)
        end
    end)
    tap:start()

    -- Hammerspoon 退出/重载前如果语音还开着，补一次点按把它关掉
    local prevShutdown = hs.shutdownCallback
    hs.shutdownCallback = function()
        if type(prevShutdown) == "function" then
            pcall(prevShutdown)
        end
        if state == "active" then
            M.finish("shutdown")
        else
            postFlags(0)
        end
    end

    -- print(string.format("[mouse-voice] 已启动：左键长按 %dms → 点按 %s 启动/结束，位移>%dpx 取消",
    --     HOLD_MS, tostring(KEY_NAME), MOVE_CANCEL_PX))
end

function M.stop()
    M.finish("stop")
    if tap then
        tap:stop()
        tap = nil
    end
end

-- ---- 手动调试接口（可在 Hammerspoon 控制台里调用）----

-- 不碰鼠标，直接点按两次语音键（中间隔 N 秒），用来验证"合成按键能否唤起豆包"
function M.test(seconds)
    seconds = seconds or 2
    print(string.format("[mouse-voice] 手动测试：点按 %s 启动，%s 秒后点按结束",
        tostring(KEY_NAME), tostring(seconds)))
    tapVoiceKey("test-start")
    hs.timer.doAfter(seconds, function()
        tapVoiceKey("test-end")
        print("[mouse-voice] 手动测试结束")
    end)
end

-- 打印当前光标下的判定结果，用来确认文本框识别是否正常
function M.inspect()
    local point = hs.mouse.absolutePosition()
    local el = editableElementUnder(point)
    local app = frontApp()
    local focused = focusedEditable()
    local msg = string.format("位置=(%d,%d) 应用=%s 光标下角色=%s 焦点可编辑=%s 判定=%s",
        math.floor(point.x), math.floor(point.y),
        tostring(app and app:name()),
        tostring(axAttr(el, "AXRole")),
        tostring(focused ~= nil),
        (el or focused) and "会触发" or "不会触发")
    print("[mouse-voice] " .. msg)
    return msg
end

function M.status()
    local msg = string.format("state=%s keyDown=%s watcher=%s voiceOn=%s",
        state, tostring(keyDown), tostring(doubaoVoice.isWatcherRunning()),
        tostring(doubaoVoice.isVoiceOn()))
    print("[mouse-voice] " .. msg)
    return msg
end

return M
