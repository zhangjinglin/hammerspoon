-- modules/mouse_voice.lua
-- 鼠标左键长按 → HID 按住 Fn 键开始说话 → 松开左键松开 Fn 结束（按住说话语义）
--
-- 原理：豆包的 Fn 键是内置语音输入键（按住说话：按下开始、松开结束），与我们要的
-- "按住鼠标说话、松手结束"天然同构，且不存在旧方案"免按模式点按切换"的盲切换
-- 翻转问题（见下方 2026-12-23 修复记录）。实测会话层合成（hs.eventtap / System
-- Events / Fn flagsChanged 合成）豆包直接无视，必须走 HID 层，所以经
-- bin/hidtap（CGEventPost kCGHIDEventTap）发 Fn 的 down/up：
--   按下左键 → HOLD_MS 内没移动且光标下是可编辑文本 → HID 发 Fn down 启动语音
--   松开左键 → HID 发 Fn up → 豆包结束识别（随后还有约 2s 的"正在优化"处理窗，与键状态无关）
-- Fn 的 down/up 由两个独立短命 hidtap 进程发出（down 进程退出后按住状态由事件流
-- 本身保持），2026-12-23 实测窗口随 down 出现、随 up 消失。Fn 键事件早前只在会话层
-- 合成试过并失败，HID 层没测过——这次补测成立（见 README 设计缘由）。
-- 注意：左键事件不吞（回调返回 false），普通点击/双击/拖拽选字不受影响；
-- 唯一例外：输入框内已有选中文本时右键单击直接删除选区（不弹菜单，见 onRightMouseDown）。
-- 可靠性兜底：
--  1) Fn up 幂等：多发/重发无害。MAX_HOLD_MS 超时强制松开；若 mouseUp 丢失导致
--     状态卡在 active，下一次 mouseDown 会先补发 Fn up 再重新走长按流程；
--  2) 监听 tapDisabledByTimeout/UserInput 自动重启用 eventtap，尽量不丢 mouseUp。

local M = {}

local config = require("modules.config").mouseVoice or {}
local doubaoVoice = require("modules.doubao_voice")

local ENABLED          = config.enabled ~= false
local KEY_NAME         = config.key or "fn"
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
local appWatcher = nil
local manualAXPids = {}
local launchTimes = {}

local DEBUG_LOG_FILE = os.getenv("HOME") .. "/.hammerspoon/mouse-voice-debug.log"

local function log(fmt, ...)
    if DEBUG then
        local msg = "[mouse-voice] " .. string.format(fmt, ...)
        print(msg)
        local f = io.open(DEBUG_LOG_FILE, "a")
        if f then
            f:write(os.date("%H:%M:%S ") .. msg .. "\n")
            f:close()
        end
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

-- Fn"按住说话"：down 启动、up 结束（见文件头）。down/up 各由一个短命 hidtap 进程发出，
-- 进程退出后按住状态由 HID 事件流本身保持；up 幂等（重复发无害），不需要旧"免按模式"
-- 盲切换方案的串行队列与结束确认重试（后者见 git 历史 fb2b443 及 README 设计缘由）。
local function postVoiceKey(isDown, reason)
    local t = hs.task.new(HID_BIN, function() end, function() end,
        { tostring(VOICE_KEY.code), isDown and "down" or "up" })
    if t and t:start() then
        log("HID %s 快捷键 %s (code=%s) (%s)", isDown and "按下" or "松开",
            tostring(KEY_NAME), tostring(VOICE_KEY.code), tostring(reason or ""))
    else
        log("hidtap 启动失败 (%s %s)", isDown and "down" or "up", tostring(reason or ""))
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

-- Electron / Chromium 应用（如 Antigravity、VS Code、Cursor 等）在 macOS 上默认懒加载
-- 无障碍树，刚启动时不暴露 DOM 里的 AXTextArea，导致 inEditableText 误判为非文本框。
-- 设置 AXManualAccessibility = true 可让其主动开启并维护完整 AX 树；原生 App 不支持该属性，
-- pcall 下无副作用。
local function ensureManualAccessibility(app, force)
    if not app then return false end
    local pid = app:pid()
    if not pid then return false end
    if not force and manualAXPids[pid] then return false end

    local ok, changed = pcall(function()
        local axApp = hs.axuielement.applicationElement(app)
        if not axApp then return false end
        local before = axAttr(axApp, "AXManualAccessibility")
        if before == true then
            manualAXPids[pid] = true
            return false
        end
        if before == nil then
            -- Electron 刚启动的头几秒内可能尚未注册该属性，10 秒内不写死缓存以便后续重试；
            -- 超过 10 秒仍为 nil 则视为原生应用，写入缓存避免重复查询。
            local launchedAt = launchTimes[pid]
            if not launchedAt or (hs.timer.secondsSinceEpoch() - launchedAt) > 10 then
                manualAXPids[pid] = true
            end
            return false
        end
        axApp:setAttributeValue("AXManualAccessibility", true)
        manualAXPids[pid] = true
        log("已开启 AXManualAccessibility: app=%s (%s) pid=%d",
            tostring(app:name()), tostring(app:bundleID()), pid)
        return true
    end)
    if not ok then
        log("开启 AXManualAccessibility 异常: %s", tostring(changed))
        return false
    end
    return changed
end

local function roleChain(el, maxDepth)
    local parts = {}
    for _ = 1, (maxDepth or 6) do
        if not el then break end
        parts[#parts + 1] = tostring(axAttr(el, "AXRole"))
        el = axAttr(el, "AXParent")
    end
    return #parts > 0 and table.concat(parts, "<") or "nil"
end

local function logEditableMiss(point)
    local ok, err = pcall(function()
        local app = frontApp()
        local axApp = app and hs.axuielement.applicationElement(app)
        local manual = axApp and axAttr(axApp, "AXManualAccessibility")
        local under = hs.axuielement.systemElementAtPosition(point)
        local sys = hs.axuielement.systemWideElement()
        local focused = axAttr(sys, "AXFocusedUIElement")
        log("光标下不是可编辑文本，忽略 (app=%s bundle=%s manualAX=%s under=%s focused=%s)",
            tostring(app and app:name()), tostring(app and app:bundleID()),
            tostring(manual), roleChain(under, 6), roleChain(focused, 6))
    end)
    if not ok then
        log("光标下不是可编辑文本，忽略 (诊断异常: %s)", tostring(err))
    end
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
        -- 兜底：若 Electron 应用刚启动时 activated 阶段尚未就绪，此处补开一次 AXManualAccessibility
        if ensureManualAccessibility(frontApp(), true) and inEditableText(point) then
            log("补开 AXManualAccessibility 后命中可编辑文本")
        else
            logEditableMiss(point)
            reset()
            return
        end
    end

    state = "active"
    keyDown = true
    postVoiceKey(true, "start")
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
        postVoiceKey(false, reason or "mouseup")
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
    -- 抢在 HOLD_MS (300ms) 前异步唤醒尚未开启 AX 树的 Electron 应用，避免首次长按落空
    local app = frontApp()
    local pid = app and app:pid()
    if pid and not manualAXPids[pid] then
        hs.timer.doAfter(0, function() ensureManualAccessibility(app) end)
    end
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
-- [诊断]转储元素及其子/孙元素的角色与选区属性（debug 开时用，定位 Web 界面的真实编辑元素）
local function describeEl(el, depth)
    if not el or depth > 2 then return "" end
    local role = tostring(axAttr(el, "AXRole"))
    local val = axAttr(el, "AXValue")
    local valLen = (type(val) == "string") and (#val) or 0
    local range = axAttr(el, "AXSelectedTextRange")
    local rlen = (type(range) == "table") and range.length or "-"
    local rloc = (type(range) == "table") and range.location or "-"
    local nchar = axAttr(el, "AXNumberOfCharacters")
    local kids = axAttr(el, "AXChildren")
    local kidStrs = {}
    if type(kids) == "table" then
        for i = 1, math.min(#kids, 10) do
            kidStrs[#kidStrs + 1] = describeEl(kids[i], depth + 1)
        end
    end
    return string.format("%s(vlen=%d,r=%s/%s,n=%s)[%s]",
        role, valLen, tostring(rloc), tostring(rlen), tostring(nchar), table.concat(kidStrs, ","))
end

-- 选区状态双通道：原生文本元素有 AXSelectedText 字符串；WebKit 页面（Rune 输入框，
-- 2026-12-23 实测）不提供它，只能退到 AXSelectedTextRange 的长度。返回 hasSel, isFull, desc。
local function selectionState(el)
    local sel = axAttr(el, "AXSelectedText")
    if type(sel) == "string" and sel ~= "" then
        local val = axAttr(el, "AXValue")
        -- 全选时放行系统菜单（浏览器地址栏点击通常全选 URL，右键意图多为复制）
        local isFull = (type(val) == "string" and val ~= "" and sel == val)
        return true, isFull, string.format("sel=%q", sel)
    end
    local range = axAttr(el, "AXSelectedTextRange")
    local rlen = (type(range) == "table") and tonumber(range.length) or nil
    local nchar = axAttr(el, "AXNumberOfCharacters")
    local hasSel = (rlen ~= nil and rlen > 0)
    local isFull = (hasSel and type(nchar) == "number" and nchar > 0 and rlen >= nchar)
    return hasSel, isFull, string.format("rangeLen=%s nchar=%s rangeLoc=%s",
        tostring(rlen), tostring(nchar),
        tostring(type(range) == "table" and range.location or nil))
end

local function pointInElementFrame(el, point)
    local pos = axAttr(el, "AXPosition")
    local size = axAttr(el, "AXSize")
    if type(pos) == "table" and type(size) == "table"
        and pos.x and pos.y and size.w and size.h then
        return point.x >= pos.x and point.y >= pos.y
            and point.x <= pos.x + size.w and point.y <= pos.y + size.h
    end
    return true -- 取不到 frame 时退回只看选区
end

-- 元素本身是否"可编辑且有部分选区"：true=命中可删；"full"=全选（应放行菜单）；false=不是
local function editableSelectionHit(el, point)
    local role = axAttr(el, "AXRole")
    if not (role and EDITABLE_ROLES[role] and role ~= "AXSecureTextField") then
        return false
    end
    local hasSel, isFull, desc = selectionState(el)
    if not hasSel then return false end
    if isFull then
        log("[诊断]右键判定: 全选放行菜单 role=%s (%s)", tostring(role), desc)
        return "full"
    end
    if not pointInElementFrame(el, point) then return false end
    log("[诊断]右键判定: 命中删除 role=%s (%s)", tostring(role), desc)
    return true
end

-- 在 root 子树里广搜带选区的可编辑元素（深度≤2、节点≤60）。Web 界面里真实编辑元素
-- （AXTextArea）藏在光标节点祖先的子元素里，焦点元素甚至是个空壳 AXComboBox
-- （2026-12-23 实测日志：光标链 AXGroup 的子元素含 AXTextArea(r=40/2,n=43)）。
local function findSelectedInSubtree(root, point)
    local queue = { { el = root, d = 0 } }
    local seen = 0
    while #queue > 0 and seen < 60 do
        local item = table.remove(queue, 1)
        seen = seen + 1
        local hit = editableSelectionHit(item.el, point)
        if hit then return hit end
        if item.d < 2 then
            local kids = axAttr(item.el, "AXChildren")
            if type(kids) == "table" then
                for _, kid in ipairs(kids) do
                    queue[#queue + 1] = { el = kid, d = item.d + 1 }
                end
            end
        end
    end
    return false
end

local function focusedSelectedText(point)
    -- 路径1：焦点元素及其父链
    local sys = hs.axuielement.systemWideElement()
    local el = axAttr(sys, "AXFocusedUIElement")
    local chain = {}
    for _ = 1, 4 do
        if not el then break end
        chain[#chain + 1] = tostring(axAttr(el, "AXRole"))
        local hit = editableSelectionHit(el, point)
        if hit == true then return true end
        if hit == "full" then return false end
        el = axAttr(el, "AXParent")
    end
    -- 路径2：光标元素及其祖先子树（Web 界面专用：焦点上报不可靠时兜底）
    local cur = hs.axuielement.systemElementAtPosition(point)
    for _ = 1, 3 do -- 实测真实 AXTextArea 在光标节点上 2 层祖先的子元素里，3 层足够且限制耗时
        if not cur then break end
        local hit = editableSelectionHit(cur, point)
        if hit == true then return true end
        if hit == "full" then return false end
        local sub = findSelectedInSubtree(cur, point)
        if sub == true then return true end
        if sub == "full" then return false end
        cur = axAttr(cur, "AXParent")
    end
    log("[诊断]右键判定: 未命中 焦点链=%s", table.concat(chain, "<"))
    return false
end

-- [诊断]光标下元素转储：沿父链逐层打角色与选区属性（Web 界面真实编辑元素定位用）
local function dumpCursorChain(point)
    local el = hs.axuielement.systemElementAtPosition(point)
    local parts = {}
    for i = 1, 6 do
        if not el then break end
        parts[#parts + 1] = describeEl(el, i == 1 and 0 or 1)
        el = axAttr(el, "AXParent")
    end
    log("[诊断]光标元素链: %s", table.concat(parts, " ^ "))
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
    if DEBUG then
        local ok, err = pcall(dumpCursorChain, event:location())
        if not ok then log("[诊断]光标转储异常: %s", tostring(err)) end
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

    -- 启动豆包语音窗监控（只读，供 mv.status() 查询语音窗真假/窗号；Fn 按住方案本身不依赖它）
    local okWatch, errWatch = pcall(function() doubaoVoice.start() end)
    if not okWatch then
        print("[mouse-voice] 语音窗监控启动失败（仅影响 status 查询）: " .. tostring(errWatch))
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

    -- 监听应用激活/启动，及时为 Electron/Chromium 类应用开启 AXManualAccessibility
    ensureManualAccessibility(frontApp())
    appWatcher = hs.application.watcher.new(function(_, eventType, app)
        if eventType == hs.application.watcher.launched and app then
            local pid = app:pid()
            if pid then launchTimes[pid] = hs.timer.secondsSinceEpoch() end
            ensureManualAccessibility(app)
            -- Electron 渲染窗口与 AX 属性通常晚于 launched 事件 1~4 秒就绪，延迟补检
            hs.timer.doAfter(1.5, function()
                if app:isRunning() then ensureManualAccessibility(app) end
            end)
            hs.timer.doAfter(4.0, function()
                if app:isRunning() then ensureManualAccessibility(app) end
            end)
        elseif eventType == hs.application.watcher.activated then
            ensureManualAccessibility(app)
        elseif eventType == hs.application.watcher.terminated and app then
            local pid = app:pid()
            if pid then
                manualAXPids[pid] = nil
                launchTimes[pid] = nil
            end
        end
    end)
    appWatcher:start()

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
    if appWatcher then
        appWatcher:stop()
        appWatcher = nil
    end
    if tap then
        tap:stop()
        tap = nil
    end
end

-- ---- 手动调试接口（可在 Hammerspoon 控制台里调用）----

-- 不碰鼠标：按下语音键（中间隔 N 秒），再松开，用来验证"合成按键能否唤起豆包"
function M.test(seconds)
    seconds = seconds or 2
    print(string.format("[mouse-voice] 手动测试：按下 %s，%s 秒后松开",
        tostring(KEY_NAME), tostring(seconds)))
    postVoiceKey(true, "test-start")
    hs.timer.doAfter(seconds, function()
        postVoiceKey(false, "test-end")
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
