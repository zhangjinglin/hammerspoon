-- modules/right_gestures.lua
-- 全局右键鼠标手势（由原 chrome_gestures.lua 升级而来，同时接管原 mouse_voice.lua 的右键删选区）
--
-- 默认手势：
--   单击（位移 <= clickMaxMovePx） -> 回放原生右键菜单
--   ← 左滑（全局）                  -> 删除（Delete，有选区删选区，没选区删前一字）
--   ↑ 上滑（全局）                  -> 复制（Cmd+C）
--   ↓ 下滑（全局）                  -> 粘贴（Cmd+V）
--   → 右滑（全局）                  -> 回车（Return）
--   ↓→ 下再右（仅 Chrome）          -> 关闭当前标签页（Cmd+W）
--   ↑→ 上再右（仅 Chrome）          -> 选中内容问 OpenCode，结果弹小窗（modules/selection_ask.lua）
--   ↑← 上再左（仅 Chrome）          -> 选中内容/当前推文问 Gemini APP（modules/gemini_ask.lua）
--
-- 说明：
-- 1) macOS 的右键菜单在 rightMouseDown 时弹出，因此按下时先拦截；松开时若位移未超过
--    clickMaxMovePx，则异步回放带自定义标记的 rightMouseDown/Up，正常弹出右键菜单。
-- 2) 按住任意修饰键（Cmd/Alt/Ctrl/Shift）时的右键直接放行，不做手势拦截。
-- 3) 移动超过 clickMaxMovePx 后通过 hs.canvas 绘制实时轨迹线与状态胶囊（60fps 节流）；
--    松手前拖成未定义折线（如 ←→）即可取消本次手势，不触发动作也不弹菜单。

local M = {}

local config = require("modules.config").rightGestures or {}

local ENABLED           = config.enabled ~= false
local EXCLUDED_APPS     = config.excludedApps or {}
local CHROME_BUNDLE_IDS = config.chromeBundleIDs or { "com.google.Chrome" }
local STEP_PX           = config.stepPx or 12
local MIN_LINE_PX       = config.minLinePx or 30
local MIN_SEGMENT_PX    = config.minSegmentPx or 25
local CLICK_MAX_MOVE_PX = config.clickMaxMovePx or 15
local SHOW_TRAIL        = config.showTrail ~= false
local FEEDBACK          = config.feedback == true
local DEBUG             = config.debug == true

-- 用来识别本模块回放的合成右键事件，避免重入死循环
local SYNTHETIC_TAG       = 0x52475354 -- "RGST"
local TRAIL_MIN_POINT_GAP = 4          -- 轨迹点最小采样间距（像素）
local DRAW_INTERVAL_SEC   = 0.016      -- ~60fps 重绘节流

local DIR_ARROWS = { U = "↑", D = "↓", L = "←", R = "→" }

local COLOR_IDLE        = { red = 0.24, green = 0.60, blue = 1.00, alpha = 0.92 }
local COLOR_ACTION      = { red = 0.18, green = 0.76, blue = 0.52, alpha = 0.95 }
local COLOR_DESTRUCTIVE = { red = 0.96, green = 0.32, blue = 0.30, alpha = 0.95 }
local COLOR_BORDER      = { red = 0.00, green = 0.00, blue = 0.00, alpha = 0.28 }
local COLOR_BG          = { red = 0.10, green = 0.11, blue = 0.14, alpha = 0.84 }
local COLOR_BG_ACTION   = { red = 0.11, green = 0.50, blue = 0.35, alpha = 0.92 }
local COLOR_BG_DESTR    = { red = 0.78, green = 0.18, blue = 0.20, alpha = 0.92 }

local tap = nil
local overlay = nil
local overlayFrame = nil
local overlayVisible = false
local drawTimer = nil

local tracking = false
local startPos = nil
local lastAnchor = nil
local lastPos = nil
local maxDist = 0
local dirs = {}
local segDist = {}
local trailPoints = {}

local function log(fmt, ...)
    if DEBUG then
        print("[right-gestures] " .. string.format(fmt, ...))
    end
end

local function frontApp()
    return hs.application.frontmostApplication()
        or (hs.window.focusedWindow() and hs.window.focusedWindow():application())
end

local function isAppInList(list)
    if not list or #list == 0 then return false end
    local app = frontApp()
    if not app then return false end
    local bid, name = app:bundleID(), app:name()
    for _, target in ipairs(list) do
        if bid == target or name == target then
            return true
        end
    end
    return false
end

local function isChromeFrontmost()
    return isAppInList(CHROME_BUNDLE_IDS)
end

local function isExcludedApp()
    return isAppInList(EXCLUDED_APPS)
end

local function hasModifierFlags(event)
    local flags = event:getFlags()
    return flags.cmd or flags.alt or flags.ctrl or flags.shift
end

local function isSyntheticEvent(event)
    local prop = hs.eventtap.event.properties.eventSourceUserData
    return event:getProperty(prop) == SYNTHETIC_TAG
end

local function stopDrawTimer()
    if drawTimer then
        drawTimer:stop()
        drawTimer = nil
    end
end

local function hideOverlay()
    stopDrawTimer()
    if overlay and overlayVisible then
        pcall(function() overlay:hide() end)
        overlayVisible = false
    end
end

local function resetState()
    tracking = false
    startPos = nil
    lastAnchor = nil
    lastPos = nil
    maxDist = 0
    dirs = {}
    segDist = {}
    trailPoints = {}
    hideOverlay()
end

local function ensureOverlay()
    local scr = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
    local frame = scr:fullFrame()
    if not overlay then
        overlay = hs.canvas.new(frame)
        overlay:level(hs.canvas.windowLevels.overlay)
        overlay:behavior({ "canJoinAllSpaces", "stationary", "ignoresCycle" })
        overlay:clickActivating(false)
        overlayFrame = frame
    elseif not overlayFrame
        or overlayFrame.x ~= frame.x or overlayFrame.y ~= frame.y
        or overlayFrame.w ~= frame.w or overlayFrame.h ~= frame.h then
        overlay:frame(frame)
        overlayFrame = frame
    end
    return overlay, overlayFrame
end

local function effectiveSegments(p)
    local d1 = segDist[1] or 0
    local d2 = segDist[2] or 0
    if p and lastAnchor and #dirs > 0 then
        local dx = p.x - lastAnchor.x
        local dy = p.y - lastAnchor.y
        local lastDir = dirs[#dirs]
        local bonus = 0
        if lastDir == "D" and dy > 0 and dy >= math.abs(dx) then
            bonus = dy
        elseif lastDir == "U" and dy < 0 and math.abs(dy) >= math.abs(dx) then
            bonus = math.abs(dy)
        elseif lastDir == "R" and dx > 0 and dx >= math.abs(dy) then
            bonus = dx
        elseif lastDir == "L" and dx < 0 and math.abs(dx) >= math.abs(dy) then
            bonus = math.abs(dx)
        end
        if #dirs == 1 then
            d1 = d1 + bonus
        elseif #dirs == 2 then
            d2 = d2 + bonus
        end
    end
    return table.concat(dirs), d1, d2
end

local GESTURES = {
    L = {
        label = "← 删除",
        pillW = 84,
        destructive = true,
        mods = {},
        key = "delete",
        feedback = "⌫ 删除",
    },
    U = {
        label = "↑ 复制",
        pillW = 84,
        destructive = false,
        mods = { "cmd" },
        key = "c",
        feedback = "复制",
    },
    D = {
        label = "↓ 粘贴",
        pillW = 84,
        destructive = false,
        mods = { "cmd" },
        key = "v",
        feedback = "粘贴",
    },
    R = {
        label = "→ 回车",
        pillW = 84,
        destructive = false,
        mods = {},
        key = "return",
        feedback = "↵ 回车",
    },
    DR = {
        label = "↓→ 关闭标签页",
        pillW = 116,
        destructive = true,
        mods = { "cmd" },
        key = "w",
        feedback = "✕ 关闭标签页",
        chromeOnly = true,
        multiSegment = true,
    },
    UR = {
        label = "↑→ 问 OpenCode",
        pillW = 134,
        destructive = false,
        chromeOnly = true,
        multiSegment = true,
        action = "selectionAsk",
    },
    UL = {
        label = "↑← 问 Gemini",
        pillW = 122,
        destructive = false,
        chromeOnly = true,
        multiSegment = true,
        action = "geminiAsk",
    },
}

local function matchGesture(p)
    local seq, d1, d2 = effectiveSegments(p)
    local g = GESTURES[seq]
    if not g then
        return nil, seq, d1, d2
    end
    if g.chromeOnly and not isChromeFrontmost() then
        return nil, seq, d1, d2
    end
    if g.multiSegment then
        if d1 >= MIN_SEGMENT_PX and d2 >= MIN_SEGMENT_PX then
            return g, seq, d1, d2
        end
    else
        if d1 >= MIN_LINE_PX then
            return g, seq, d1, d2
        end
    end
    return nil, seq, d1, d2
end

local function formatArrowText(seq)
    local parts = {}
    for i = 1, #seq do
        local ch = seq:sub(i, i)
        parts[#parts + 1] = DIR_ARROWS[ch] or ch
    end
    return table.concat(parts)
end

local function renderOverlay()
    drawTimer = nil
    if not SHOW_TRAIL or not tracking or maxDist <= CLICK_MAX_MOVE_PX or #trailPoints < 2 then
        return
    end

    local cv, frame = ensureOverlay()
    local localPts = {}
    for i = 1, #trailPoints do
        local pt = trailPoints[i]
        localPts[i] = { x = pt.x - frame.x, y = pt.y - frame.y }
    end

    local gesture, seq = matchGesture(lastPos)
    local strokeColor = COLOR_IDLE
    local bgColor = COLOR_BG
    if gesture then
        if gesture.destructive then
            strokeColor = COLOR_DESTRUCTIVE
            bgColor = COLOR_BG_DESTR
        else
            strokeColor = COLOR_ACTION
            bgColor = COLOR_BG_ACTION
        end
    end

    local elements = {
        {
            type = "segments",
            action = "stroke",
            closed = false,
            strokeColor = COLOR_BORDER,
            strokeWidth = 7,
            strokeCapStyle = "round",
            strokeJoinStyle = "round",
            coordinates = localPts,
        },
        {
            type = "segments",
            action = "stroke",
            closed = false,
            strokeColor = strokeColor,
            strokeWidth = 4,
            strokeCapStyle = "round",
            strokeJoinStyle = "round",
            coordinates = localPts,
        },
    }

    local label = nil
    local pillW = 40
    if gesture then
        label = gesture.label
        pillW = gesture.pillW
    elseif #seq > 0 then
        label = formatArrowText(seq)
        pillW = math.max(40, #seq * 18 + 20)
    end

    if label and startPos then
        local pillH = 26
        local sx = startPos.x - frame.x
        local sy = startPos.y - frame.y
        local px = math.max(12, math.min(frame.w - pillW - 12, sx - pillW / 2))
        local py = sy - pillH - 18
        if py < 12 then
            py = sy + 18
        end

        elements[#elements + 1] = {
            type = "rectangle",
            action = "fill",
            fillColor = bgColor,
            roundedRectRadii = { xRadius = 8, yRadius = 8 },
            frame = { x = px, y = py, w = pillW, h = pillH },
        }
        elements[#elements + 1] = {
            type = "text",
            text = label,
            textColor = { white = 1, alpha = 0.96 },
            textSize = 13,
            textAlignment = "center",
            frame = { x = px, y = py + 4, w = pillW, h = pillH - 4 },
        }
    end

    local ok, err = pcall(function()
        cv:replaceElements(elements)
        if not overlayVisible then
            cv:show()
            overlayVisible = true
        end
    end)
    if not ok then
        log("绘制轨迹异常: %s", tostring(err))
    end
end

local function scheduleRender()
    if not SHOW_TRAIL or drawTimer then return end
    drawTimer = hs.timer.doAfter(DRAW_INTERVAL_SEC, renderOverlay)
end

local function appendDirection(dir, axialDelta)
    local n = #dirs
    if n == 0 or dirs[n] ~= dir then
        n = n + 1
        dirs[n] = dir
        segDist[n] = axialDelta
    else
        segDist[n] = segDist[n] + axialDelta
    end
end

local function recordPoint(p)
    if not startPos or not lastAnchor then return end
    lastPos = p

    local totalDist = math.sqrt((p.x - startPos.x) ^ 2 + (p.y - startPos.y) ^ 2)
    if totalDist > maxDist then
        maxDist = totalDist
    end

    local lastPt = trailPoints[#trailPoints]
    if not lastPt or math.sqrt((p.x - lastPt.x) ^ 2 + (p.y - lastPt.y) ^ 2) >= TRAIL_MIN_POINT_GAP then
        trailPoints[#trailPoints + 1] = { x = p.x, y = p.y }
    end

    local dx = p.x - lastAnchor.x
    local dy = p.y - lastAnchor.y
    local dist = math.sqrt(dx * dx + dy * dy)

    if dist >= STEP_PX then
        if math.abs(dy) >= math.abs(dx) then
            appendDirection(dy > 0 and "D" or "U", math.abs(dy))
        else
            appendDirection(dx > 0 and "R" or "L", math.abs(dx))
        end
        lastAnchor = p
    end

    if maxDist > CLICK_MAX_MOVE_PX then
        scheduleRender()
    end
end

local function replayRightClick(pos)
    hs.timer.doAfter(0, function()
        local types = hs.eventtap.event.types
        local prop = hs.eventtap.event.properties.eventSourceUserData

        local down = hs.eventtap.event.newMouseEvent(types.rightMouseDown, pos)
        down:setProperty(prop, SYNTHETIC_TAG)
        local up = hs.eventtap.event.newMouseEvent(types.rightMouseUp, pos)
        up:setProperty(prop, SYNTHETIC_TAG)

        down:post()
        up:post()
    end)
end

local function fireGesture(gesture, seq)
    hs.timer.doAfter(0, function()
        if gesture.chromeOnly and not isChromeFrontmost() then
            log("松开时 Chrome 已不在前台，跳过 %s", seq)
            return
        end
        if gesture.action == "selectionAsk" then
            require("modules.selection_ask").askFromSelection()
            log("触发手势 %s -> 选中内容问 OpenCode", seq)
            return
        end
        if gesture.action == "geminiAsk" then
            require("modules.gemini_ask").askFromSelection()
            log("触发手势 %s -> 选中内容/推文问 Gemini", seq)
            return
        end
        hs.eventtap.keyStroke(gesture.mods, gesture.key, 0)
        if FEEDBACK and gesture.feedback then
            hs.alert.show(gesture.feedback, 0.35)
        end
        log("触发手势 %s -> %s", seq, gesture.label)
    end)
end

function M.init()
    if not ENABLED then
        print("[right-gestures] 已在 config.rightGestures.enabled 中关闭")
        return
    end

    if tap then
        tap:stop()
        tap = nil
    end
    resetState()

    local types = hs.eventtap.event.types
    local eventTypes = {
        types.rightMouseDown,
        types.rightMouseDragged,
        types.rightMouseUp,
    }
    local tapDisabledByTimeout = types.tapDisabledByTimeout
    local tapDisabledByUserInput = types.tapDisabledByUserInput
    if tapDisabledByTimeout then table.insert(eventTypes, tapDisabledByTimeout) end
    if tapDisabledByUserInput then table.insert(eventTypes, tapDisabledByUserInput) end

    tap = hs.eventtap.new(eventTypes, function(event)
        local t = event:getType()

        if (tapDisabledByTimeout and t == tapDisabledByTimeout)
            or (tapDisabledByUserInput and t == tapDisabledByUserInput) then
            log("eventtap 被系统禁用（type=%s），重新启用", tostring(t))
            resetState()
            if tap then tap:enable() end
            return false
        end

        if isSyntheticEvent(event) then
            return false
        end

        if t == types.rightMouseDown then
            if isExcludedApp() or hasModifierFlags(event) then
                resetState()
                return false
            end

            local p = event:location()
            resetState()
            tracking = true
            startPos = p
            lastAnchor = p
            lastPos = p
            trailPoints = { { x = p.x, y = p.y } }
            return true

        elseif t == types.rightMouseDragged then
            if not tracking then return false end
            recordPoint(event:location())
            return true

        elseif t == types.rightMouseUp then
            if not tracking then return false end

            local endPos = event:location()
            recordPoint(endPos)

            local gesture, seq, d1, d2 = matchGesture(endPos)
            local distMax = maxDist
            resetState()

            log("结束: seq=%s maxDist=%.1f seg1=%.1f seg2=%.1f matched=%s",
                seq, distMax, d1, d2, tostring(gesture and gesture.label or false))

            if gesture then
                fireGesture(gesture, seq)
            elseif distMax <= CLICK_MAX_MOVE_PX then
                replayRightClick(endPos)
            end
            return true
        end

        return false
    end)

    tap:start()
end

function M.stop()
    resetState()
    if overlay then
        overlay:delete()
        overlay = nil
        overlayFrame = nil
    end
    if tap then
        tap:stop()
        tap = nil
    end
end

function M.status()
    local msg = string.format("enabled=%s running=%s tracking=%s trail=%s",
        tostring(ENABLED), tostring(tap and tap:isEnabled() or false),
        tostring(tracking), tostring(SHOW_TRAIL))
    print("[right-gestures] " .. msg)
    return msg
end

return M
