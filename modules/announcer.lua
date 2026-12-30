-- modules/announcer.lua
-- 半小时花样报时：优先播放 .99 每日生成的 edge-tts 语音与台词/微动作，
-- 未挂载或缺失时自动回退到本地多时段文案池 + 系统多音色 say 兜底。

local announcer = {}

local okCfg, config = pcall(require, "modules.config")
local cfg = (okCfg and config and config.announcer) or {}

local DAILY_DIR = cfg.dailyDir or "/Volumes/zjl/work/announcer-daily"
local ALLOW_STALE_DAILY = cfg.allowStaleDaily ~= false
local OVERLAY_SECONDS = cfg.overlaySeconds or 10
local ESC_GUARD_SECONDS = cfg.escGuardSeconds ~= nil and cfg.escGuardSeconds or 3
local FALLBACK_VOICES = (type(cfg.fallbackVoices) == "table" and #cfg.fallbackVoices > 0)
    and cfg.fallbackVoices
    or { "Tingting", "Meijia" }

local overlayCanvases = {}
local countdownTimer = nil
local escEventTap = nil
local lastTriggeredKey = nil
local lastFallbackIdx = {}
local fallbackVoiceIdx = 0

-- 音色短名映射（仅用于遮罩顶部角标展示）
local VOICE_LABELS = {
    ["zh-CN-XiaoxiaoNeural"] = "晓晓",
    ["zh-CN-XiaoyiNeural"] = "晓伊",
    ["zh-CN-YunxiNeural"] = "云希",
    ["zh-CN-YunjianNeural"] = "云简",
    ["zh-CN-YunyangNeural"] = "云扬",
    ["zh-CN-YunxiaNeural"] = "云夏",
    ["Tingting"] = "婷婷",
    ["Meijia"] = "美佳",
    ["Sinji"] = "善怡",
}

-- 按时段柔和配色（取代固定死黑底）
local MOOD_THEMES = {
    morning = {
        label = "晨间唤醒",
        bg = { red = 0.06, green = 0.12, blue = 0.19, alpha = 0.85 },
        accent = { red = 1.00, green = 0.84, blue = 0.35, alpha = 1.0 },
        actionBg = { red = 1.00, green = 1.00, blue = 1.00, alpha = 0.10 },
    },
    noon = {
        label = "午间舒缓",
        bg = { red = 0.06, green = 0.16, blue = 0.14, alpha = 0.85 },
        accent = { red = 0.60, green = 0.93, blue = 0.72, alpha = 1.0 },
        actionBg = { red = 1.00, green = 1.00, blue = 1.00, alpha = 0.10 },
    },
    afternoon = {
        label = "下午提神",
        bg = { red = 0.15, green = 0.10, blue = 0.08, alpha = 0.86 },
        accent = { red = 1.00, green = 0.76, blue = 0.28, alpha = 1.0 },
        actionBg = { red = 1.00, green = 1.00, blue = 1.00, alpha = 0.10 },
    },
    evening = {
        label = "晚间放松",
        bg = { red = 0.11, green = 0.09, blue = 0.18, alpha = 0.86 },
        accent = { red = 0.96, green = 0.78, blue = 0.56, alpha = 1.0 },
        actionBg = { red = 1.00, green = 1.00, blue = 1.00, alpha = 0.10 },
    },
}

-- 本地兜底台词 + 微动作池（按时段划分，离线/未挂载时自动轮换）
local FALLBACK_POOL = {
    morning = {
        { text = "新的一段专注结束啦，先别急着往下赶，站起来喘口气。", action = "站起来伸个大懒腰，双臂举过头顶保持 5 秒" },
        { text = "早上的状态很宝贵，给眼睛放十秒钟假，等会效率更高。", action = "离开屏幕，看窗外最远的建筑或树梢 10 秒" },
        { text = "提醒一下，该补水了，顺便让肩膀松一松。", action = "起身去接半杯温水，顺手把双肩往后绕 5 圈" },
        { text = "坐姿可能已经悄悄塌下来了，起来把脊柱拉直一下。", action = "站直收腹，抬头看天花板 5 秒再慢慢回正" },
        { text = "刚跑完半小时，干得不错，奖励自己十秒钟放空。", action = "站起来原地踮脚 10 次，活动一下小腿" },
        { text = "眼睛一直盯着亮屏很累，眨眨眼、看看远处吧。", action = "用力闭眼 3 秒再睁开，重复 3 次放松眼周" },
    },
    noon = {
        { text = "快到中场休息的时间了，别让肚子和腰一起抗议。", action = "站起来双手叉腰，左右慢慢扭腰各 5 次" },
        { text = "上午辛苦了，起身走两步，把大脑从屏幕里拔出来。", action = "离开座位走十步，顺便抖抖手腕和手臂" },
        { text = "中午容易犯困，动一动比硬扛管用得多。", action = "站起来做 5 次慢速深蹲，或者原地高抬腿 10 下" },
        { text = "屏幕不会跑，先照顾一下陪你干活一上午的脖子。", action = "下巴往后收做双下巴，保持 5 秒，重复 3 次" },
        { text = "给眼睛降降温，也给思绪留一点空白。", action = "双手搓热轻敷在闭着的眼睛上，深呼吸 3 次" },
        { text = "半小时到站，站起来换个视角看看房间吧。", action = "双臂向两侧打开扩胸 5 次，把胸口打开" },
    },
    afternoon = {
        { text = "下午最容易一坐不起，你的颈椎刚发来一条提醒。", action = "头缓慢向左右肩倾倒各停 5 秒，拉伸颈侧" },
        { text = "盯屏幕太久容易越看越钝，起来晃一圈灵感来得更快。", action = "站起来踮脚 15 次，顺便深呼吸三大口" },
        { text = "喝口水、走两步，下午的下半场需要一点小重启。", action = "起身倒杯水，站着喝完再坐下" },
        { text = "手腕和肩膀都在加班，给它们放个迷你假吧。", action = "双手十指交叉翻掌向前推直，保持 8 秒" },
        { text = "别和椅子长在一起了，站起来证明你还能自由活动。", action = "站起来甩甩胳膊甩甩腿，彻底松开全身" },
        { text = "这半小时专注度拉满了，起来溜达十秒巩固一下。", action = "看窗外远方 10 秒，同时双肩向后画大圈 5 次" },
    },
    evening = {
        { text = "天色渐晚，今天已经做了不少事，别把自己绷太紧。", action = "站起来慢吞吞伸个懒腰，长呼一口气" },
        { text = "晚上看屏幕更伤眼，趁这十秒让眼睛彻底松下来。", action = "闭眼深呼吸 3 次，把眉头和下巴都放松" },
        { text = "辛苦了一天，起来活动一下，准备慢慢收尾吧。", action = "双手背在身后十指相扣，轻拉肩胛骨保持 8 秒" },
        { text = "别忘了喝一口温水，也别忘了给自己点个赞。", action = "站起来在屋里慢走一圈，顺便活动脚踝" },
        { text = "越到晚上越容易不知不觉前倾，快把脖子拉回来。", action = "收下巴挺直背，站立眺望远处 10 秒" },
        { text = "半小时提醒准时送达，今天也很棒，起来松松筋骨。", action = "双肩向上耸起吸气，突然放下呼气，重复 4 次" },
    },
}

-- 判断当前是否有活跃的显示设备（显示器或投影仪）
local function isScreenActive()
    local ok, audioSwitcher = pcall(require, "modules.audio_switcher")
    if ok and audioSwitcher and type(audioSwitcher.isDisplayActive) == "function" then
        return audioSwitcher.isDisplayActive()
    end

    for _, screen in ipairs(hs.screen.allScreens()) do
        local name = screen:name() or ""
        if name == "27M3U" or name == "JMGO" or string.find(name, "27M3U", 1, true) or string.find(name, "JMGO", 1, true) then
            return true
        end
    end
    return false
end

-- 判断当前音频是否处于静音状态
local function isAudioMuted()
    local dev = hs.audiodevice.defaultOutputDevice()
    if dev and dev:muted() == true then
        return true
    end
    return false
end

-- 根据小时推算时段
local function getMoodByHour(hour)
    if hour < 12 then
        return "morning"
    elseif hour < 14 then
        return "noon"
    elseif hour < 18 then
        return "afternoon"
    else
        return "evening"
    end
end

-- 中文时间格式（兜底播报用）
local function formatCnTime(hour, min)
    local period
    if hour < 12 then
        period = "上午"
    elseif hour < 18 then
        period = "下午"
    else
        period = "晚上"
    end

    local h12 = hour % 12
    if h12 == 0 then
        h12 = 12
    end

    if min == 0 then
        return string.format("%s%d点整。", period, h12)
    end
    return string.format("%s%d点%d分。", period, h12, min)
end

-- 读取前台应用名称（用于上下文小标签与兜底台词润色）
local function getFrontmostAppName()
    local app = hs.application.frontmostApplication()
    if not app then
        return nil
    end
    local name = app:name()
    if name == "Google Chrome" then
        return "Chrome"
    end
    return name
end

local function fileExists(path)
    if not path or path == "" then
        return false
    end
    return hs.fs.attributes(path) ~= nil
end

local function readFile(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local content = f:read("*a")
    f:close()
    return content
end

-- 尝试从 .99 共享目录读取当天（或最近一次）的 today.json 槽位
local function loadDailySlot(hour, min)
    local jsonPath = DAILY_DIR .. "/today.json"
    local raw = readFile(jsonPath)
    if not raw or raw == "" then
        return nil, "today.json 不存在或未挂载"
    end

    local ok, data = pcall(hs.json.decode, raw)
    if not ok or type(data) ~= "table" or type(data.slots) ~= "table" then
        return nil, "today.json 解析失败"
    end

    local todayStr = os.date("%Y-%m-%d")
    local isStale = (type(data.date) == "string" and data.date ~= "" and data.date ~= todayStr)
    if isStale and not ALLOW_STALE_DAILY then
        return nil, "today.json 非今日数据 (" .. tostring(data.date) .. ")"
    end

    local slotKey = string.format("%02d:%02d", hour, min)
    local slot = data.slots[slotKey]
    if type(slot) ~= "table" then
        return nil, "today.json 缺少时段 " .. slotKey
    end

    local audioPath = nil
    if type(slot.audio) == "string" and slot.audio ~= "" then
        if string.sub(slot.audio, 1, 1) == "/" then
            audioPath = slot.audio
        else
            audioPath = DAILY_DIR .. "/" .. slot.audio
        end
        if not fileExists(audioPath) then
            print("[announcer] 音频文件不存在，将回退 say: " .. tostring(audioPath))
            audioPath = nil
        end
    end

    local mood = MOOD_THEMES[slot.mood] and slot.mood or getMoodByHour(hour)
    local voiceLabel = VOICE_LABELS[slot.voice] or slot.voice

    return {
        source = isStale and "daily_stale" or "daily",
        date = data.date,
        theme = data.theme,
        text = (type(slot.text) == "string" and slot.text ~= "") and slot.text or nil,
        action = (type(slot.action) == "string" and slot.action ~= "") and slot.action or "起身活动一下，放松一下眼睛",
        audioPath = audioPath,
        voiceLabel = voiceLabel,
        mood = mood,
    }
end

-- 生成本地兜底条目（避免连续抽到同一句）
local function buildFallbackEntry(hour, min)
    local mood = getMoodByHour(hour)
    local pool = FALLBACK_POOL[mood] or FALLBACK_POOL.afternoon

    local idx = math.random(1, #pool)
    if #pool > 1 and idx == lastFallbackIdx[mood] then
        idx = (idx % #pool) + 1
    end
    lastFallbackIdx[mood] = idx
    local item = pool[idx]

    fallbackVoiceIdx = (fallbackVoiceIdx % #FALLBACK_VOICES) + 1
    local voice = FALLBACK_VOICES[fallbackVoiceIdx]

    local appName = getFrontmostAppName()
    local spokenText = formatCnTime(hour, min) .. item.text
    local displayText = item.text
    if appName and appName ~= "Finder" and appName ~= "Hammerspoon" then
        -- 偶尔结合当前应用名，增加打破习惯化的新鲜感
        if (hour + min) % 2 == 0 then
            displayText = string.format("已经盯了一阵 %s 了。%s", appName, item.text)
            spokenText = formatCnTime(hour, min) .. displayText
        end
    end

    return {
        source = "fallback",
        text = displayText,
        spokenText = spokenText,
        action = item.action,
        voice = voice,
        voiceLabel = VOICE_LABELS[voice] or voice,
        mood = mood,
    }
end

-- 异步音频任务管理（afplay 与 say 共用，带看门狗防卡死主线程）
-- 注意：Hammerspoon 1.1.x 的 hs.task.new 第 3 个参数必须是 table 或 function，
-- 显式传 nil 会报 "incorrect type 'nil' for argument 3"，这里传空回调。
local audioTask = nil
local audioWatchdog = nil

local function stopAudio()
    if audioWatchdog then
        audioWatchdog:stop()
        audioWatchdog = nil
    end

    if audioTask then
        local t = audioTask
        audioTask = nil
        pcall(function() t:terminate() end)
    end
end

local function speakFallback(text, voice)
    stopAudio()

    local v = voice or FALLBACK_VOICES[1] or "Tingting"
    local t
    t = hs.task.new("/usr/bin/say", function()
        if audioTask == t then
            audioTask = nil
            if audioWatchdog then
                audioWatchdog:stop()
                audioWatchdog = nil
            end
        end
    end, function()
        return true
    end, { "-v", v, text })

    if not t then
        print("[announcer] say 启动失败")
        return
    end

    audioTask = t
    t:start()

    -- 看门狗：一句话正常几秒结束，30 秒未退出说明 say 挂了，强制掐掉
    audioWatchdog = hs.timer.doAfter(30, function()
        if audioTask == t then
            print("[announcer] say 超过 30s 未退出，强制结束")
            stopAudio()
        end
    end)
end

local function playAudioFile(path, fallbackText, fallbackVoice)
    stopAudio()

    local t
    t = hs.task.new("/usr/bin/afplay", function(exitCode)
        if audioTask == t then
            audioTask = nil
            if audioWatchdog then
                audioWatchdog:stop()
                audioWatchdog = nil
            end
        end
        -- 若音频损坏或播放失败，自动降级到 say，避免无声
        if exitCode ~= 0 and fallbackText and fallbackText ~= "" then
            print("[announcer] afplay 退出码 " .. tostring(exitCode) .. "，降级使用 say")
            speakFallback(fallbackText, fallbackVoice)
        end
    end, function()
        return true
    end, { path })

    if not t then
        print("[announcer] afplay 启动失败，降级使用 say")
        if fallbackText and fallbackText ~= "" then
            speakFallback(fallbackText, fallbackVoice)
        end
        return
    end

    audioTask = t
    t:start()

    -- 语音条最长不超过 45 秒，超时兜底清理
    audioWatchdog = hs.timer.doAfter(45, function()
        if audioTask == t then
            print("[announcer] afplay 超过 45s 未退出，强制结束")
            stopAudio()
        end
    end)
end

local function clearOverlay()
    if countdownTimer then
        countdownTimer:stop()
        countdownTimer = nil
    end

    if escEventTap then
        escEventTap:stop()
        escEventTap = nil
    end

    for _, canvas in ipairs(overlayCanvases) do
        canvas:delete()
    end
    overlayCanvases = {}
end

local function buildOverlayForScreen(screen, entry, theme)
    local canvas = hs.canvas.new(screen:fullFrame())

    canvas
        :behavior({
            "canJoinAllSpaces",
            "stationary",
            "ignoresCycle",
        })
        :level(hs.canvas.windowLevels.overlay)

    -- [1] 背景遮罩
    canvas[1] = {
        type = "rectangle",
        action = "fill",
        fillColor = theme.bg,
    }

    -- [2] 顶部角标（时段 + 音色/今日主题）
    local metaParts = { theme.label }
    if entry.theme and entry.theme ~= "" then
        table.insert(metaParts, entry.theme)
    end
    if entry.voiceLabel and entry.voiceLabel ~= "" then
        table.insert(metaParts, "声音：" .. entry.voiceLabel)
    end
    canvas[2] = {
        id = "metaText",
        type = "text",
        text = table.concat(metaParts, "  ·  "),
        textSize = 22,
        textColor = { white = 1, alpha = 0.65 },
        textAlignment = "center",
        frame = { x = "10%", y = "11%", w = "80%", h = "6%" },
    }

    -- [3] 大号时间
    canvas[3] = {
        id = "timeText",
        type = "text",
        text = "",
        textSize = 76,
        textColor = { white = 1, alpha = 1 },
        textAlignment = "center",
        frame = { x = "10%", y = "18%", w = "80%", h = "14%" },
    }

    -- [4] 今日台词 / 好听的话
    canvas[4] = {
        id = "messageText",
        type = "text",
        text = entry.text or "起身活动一下，放松一下你的眼睛",
        textSize = 32,
        textColor = { white = 1, alpha = 0.94 },
        textAlignment = "center",
        frame = { x = "14%", y = "33%", w = "72%", h = "14%" },
    }

    -- [5] 大号倒计时
    canvas[5] = {
        id = "countdownText",
        type = "text",
        text = "",
        textSize = 152,
        textColor = theme.accent,
        textAlignment = "center",
        frame = { x = "10%", y = "47%", w = "80%", h = "23%" },
    }

    -- [6] 微动作卡片底框
    canvas[6] = {
        type = "rectangle",
        action = "fill",
        roundedRectRadii = { xRadius = 14, yRadius = 14 },
        fillColor = theme.actionBg,
        frame = { x = "18%", y = "72%", w = "64%", h = "10%" },
    }

    -- [7] 具体微动作提示
    canvas[7] = {
        id = "actionText",
        type = "text",
        text = "起身动作：" .. (entry.action or "起身走两步，看看远处"),
        textSize = 28,
        textColor = theme.accent,
        textAlignment = "center",
        frame = { x = "20%", y = "74.5%", w = "60%", h = "7%" },
    }

    -- [8] 底部 Esc 提示
    canvas[8] = {
        id = "hintText",
        type = "text",
        text = "",
        textSize = 20,
        textColor = { white = 1, alpha = 0.55 },
        textAlignment = "center",
        frame = { x = "20%", y = "86%", w = "60%", h = "6%" },
    }

    return canvas
end

local function updateOverlay(remaining, elapsed, hour, min)
    local timeText = string.format("%02d:%02d", hour, min)
    local countText = string.format("%02d", remaining)
    local hintText
    if ESC_GUARD_SECONDS > 0 and elapsed < ESC_GUARD_SECONDS then
        hintText = string.format("先起身活动一下（%d 秒后可按 Esc 关闭）", ESC_GUARD_SECONDS - elapsed)
    else
        hintText = "倒计时结束再坐下  ·  按 Esc 可提前关闭"
    end

    for _, canvas in ipairs(overlayCanvases) do
        canvas[3].text = timeText
        canvas[5].text = countText
        canvas[8].text = hintText
    end
end

local function showOverlay(hour, min, entry)
    clearOverlay()

    local theme = MOOD_THEMES[entry.mood] or MOOD_THEMES.afternoon

    for _, screen in ipairs(hs.screen.allScreens()) do
        local canvas = buildOverlayForScreen(screen, entry, theme)
        canvas:show()
        table.insert(overlayCanvases, canvas)
    end

    local remainingSeconds = OVERLAY_SECONDS
    local elapsedSeconds = 0

    updateOverlay(remainingSeconds, elapsedSeconds, hour, min)

    escEventTap = hs.eventtap.new(
        { hs.eventtap.event.types.keyDown },
        function(event)
            if event:getKeyCode() == hs.keycodes.map.escape then
                if elapsedSeconds < ESC_GUARD_SECONDS then
                    -- 前 N 秒吞掉 Esc，防止肌肉记忆秒关
                    return true
                end
                clearOverlay()
                return true
            end
            return false
        end
    )
    escEventTap:start()

    countdownTimer = hs.timer.doEvery(1, function()
        remainingSeconds = remainingSeconds - 1
        elapsedSeconds = elapsedSeconds + 1

        if remainingSeconds <= 0 then
            clearOverlay()
            return
        end

        updateOverlay(remainingSeconds, elapsedSeconds, hour, min)
    end)
end

-- 触发一次完整播报（音频 + 遮罩）
local function triggerAnnouncement(hour, min)
    local entry, reason = loadDailySlot(hour, min)
    if not entry then
        if reason then
            print("[announcer] 使用本地兜底（" .. reason .. "）")
        end
        entry = buildFallbackEntry(hour, min)
    else
        print(string.format(
            "[announcer] 命中每日语料 (%s, date=%s, audio=%s)",
            entry.source,
            tostring(entry.date),
            tostring(entry.audioPath ~= nil)
        ))
    end

    local fallbackSpoken = entry.spokenText or (formatCnTime(hour, min) .. (entry.text or ""))
    if entry.audioPath then
        playAudioFile(entry.audioPath, fallbackSpoken, entry.voice)
    else
        speakFallback(fallbackSpoken, entry.voice)
    end

    showOverlay(hour, min, entry)
end

-- 手动测试：announcer.preview() 或 announcer.preview("15:30")
function announcer.preview(slotStr)
    local hour, min
    if type(slotStr) == "string" then
        local h, m = string.match(slotStr, "^(%d%d?):(%d%d)$")
        hour, min = tonumber(h), tonumber(m)
    end
    if not hour or not min then
        local now = os.date("*t")
        hour, min = now.hour, now.min
    end
    triggerAnnouncement(hour, min)
end

-- 查看当前每日语料状态
function announcer.status()
    local jsonPath = DAILY_DIR .. "/today.json"
    local raw = readFile(jsonPath)
    if not raw then
        print("[announcer] status: 未找到 " .. jsonPath .. "（当前将走本地兜底池）")
        return false
    end
    local ok, data = pcall(hs.json.decode, raw)
    if not ok or type(data) ~= "table" then
        print("[announcer] status: JSON 解析失败 -> " .. jsonPath)
        return false
    end
    local count = 0
    if type(data.slots) == "table" then
        for _ in pairs(data.slots) do
            count = count + 1
        end
    end
    print(string.format(
        "[announcer] status: date=%s, theme=%s, slots=%d, dir=%s",
        tostring(data.date),
        tostring(data.theme),
        count,
        DAILY_DIR
    ))
    return true
end

function announcer.init()
    math.randomseed(os.time())
    clearOverlay()
    stopAudio() -- 重载时清掉上一次残留的音频进程

    if announcer.timer then
        announcer.timer:stop()
    end

    announcer.timer = hs.timer.doEvery(15, function()
        local now = os.date("*t")

        if (now.hour >= 8 and now.hour < 21) or (now.hour == 21 and now.min == 0) then
            local triggerKey = string.format(
                "%04d-%02d-%02d-%02d-%02d",
                now.year,
                now.month,
                now.day,
                now.hour,
                now.min
            )

            if now.min % 30 == 0 and lastTriggeredKey ~= triggerKey then
                lastTriggeredKey = triggerKey

                -- 当显示器和投影机都关闭，或当前已静音时，跳过播报与倒计时弹窗
                local screenActive = isScreenActive()
                local audioMuted = isAudioMuted()
                if not screenActive or audioMuted then
                    local dev = hs.audiodevice.defaultOutputDevice()
                    local devName = dev and dev:name() or "nil"
                    local screenNames = {}
                    for _, s in ipairs(hs.screen.allScreens()) do
                        screenNames[#screenNames + 1] = s:name() or "nil"
                    end
                    print(string.format(
                        "[announcer] %02d:%02d 跳过提醒: screenActive=%s (screens=[%s]), audioMuted=%s (defaultOut=%s)",
                        now.hour,
                        now.min,
                        tostring(screenActive),
                        table.concat(screenNames, ", "),
                        tostring(audioMuted),
                        tostring(devName)
                    ))
                    return
                end

                triggerAnnouncement(now.hour, now.min)
            end
        end
    end)

    announcer.timer:start()

    -- 支持通过 URL 触发试听：open -g "hammerspoon://announcer_preview?slot=16:30"
    hs.urlevent.bind("announcer_preview", function(_, params)
        local slot = params and params.slot or nil
        announcer.preview(slot)
    end)
end

return announcer
