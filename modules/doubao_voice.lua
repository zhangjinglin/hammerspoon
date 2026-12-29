local M = {}

-- 豆包语音窗状态监控（只读，不做任何输入法切换——豆包已能自行切回原输入法，
-- 旧的"结束时切 ABC"逻辑于 2026-12 移除）：
-- 常驻 swift 进程（bin/doubao_voice_watch）盯 CGWindowList 里"豆包输入法"浮窗的出现/消失，
-- 维护当前语音窗真假状态并计数每次开关转换（changeCount），供 mouse_voice 做
-- "松开鼠标后语音窗是否真的关掉"的闭环确认与补发重试。

local WATCH_BIN = os.getenv("HOME") .. "/.hammerspoon/bin/doubao_voice_watch"

local task = nil
local restartTimer = nil
local stopped = false
local taskBuf = ""
local voiceOn = false
local lastVoiceOnAt = 0
local changes = 0
local windowSig = "" -- 当前豆包浮窗的窗号集合（如 "5119,5122"），空=无窗；尺寸变化不影响它

-- 清理旧版本可能残留的设置
hs.settings.set("doubaoFallbackState", nil)

local function notify()
    if type(M.onVoiceChange) == "function" then
        pcall(M.onVoiceChange, voiceOn)
    end
end

-- watcher 每行 "SET <窗号 layer 尺寸 | ...>"（空集时为 "SET "）。
-- 豆包结束语音是三段式：关录音窗 → 开新窗号的处理窗（"正在优化"约 2s）→ 关窗，
-- 只看空↔非空会漏换窗，故这里按窗号集合维护状态：集合非空即视为语音窗在场，
-- 集合的任何变化（含换窗号）都算一次 change，供 mouse_voice 用集合签名判"期间有没有动过"。
local function onSet(listStr)
    local nums = {}
    for num in tostring(listStr or ""):gmatch("(%d+) layer=") do
        nums[#nums + 1] = num
    end
    table.sort(nums)
    local sig = table.concat(nums, ",")
    if sig == windowSig then return end
    windowSig = sig
    changes = changes + 1
    local nowOn = (sig ~= "")
    if nowOn and not voiceOn then
        lastVoiceOnAt = hs.timer.secondsSinceEpoch()
    end
    if nowOn ~= voiceOn then
        voiceOn = nowOn
        notify()
    end
end

local function handleLine(line)
    local setList = line:match("^SET (.*)$")
    if setList ~= nil then
        onSet(setList)
    elseif line:match("^VOICE ON") then
        -- 兼容旧版 watcher（已重编译则不会走到这里）
        if not voiceOn then voiceOn = true; changes = changes + 1; notify() end
    elseif line:match("^VOICE OFF") then
        if voiceOn then voiceOn = false; changes = changes + 1; notify() end
    end
end

local function startTask()
    if stopped then return end
    taskBuf = ""
    local t = hs.task.new(WATCH_BIN, function(exitCode, stdOut, stdErr)
        task = nil
        if stopped then
            return true
        end
        print(string.format("[doubao-voice] watcher exited(%s), restart in 1s. stderr=%s",
            tostring(exitCode), tostring(stdErr)))
        if restartTimer then
            restartTimer:stop()
        end
        restartTimer = hs.timer.doAfter(1, function()
            restartTimer = nil
            if not stopped and task == nil then
                startTask()
            end
        end)
        return true
    end, function(t, stdOut, stdErr)
        if stdOut and #stdOut > 0 then
            taskBuf = taskBuf .. stdOut
            while true do
                local i = taskBuf:find("\n")
                if not i then
                    break
                end
                local line = taskBuf:sub(1, i - 1)
                taskBuf = taskBuf:sub(i + 1)
                handleLine(line)
            end
        end
        if stdErr and #stdErr > 0 then
            print("[doubao-voice] watcher stderr: " .. stdErr)
        end
        return true
    end)
    if t and t:start() then
        task = t
    else
        print("[doubao-voice] watcher 启动失败")
    end
end

function M.start()
    stopped = false
    if restartTimer then
        restartTimer:stop()
        restartTimer = nil
    end
    if not task then
        startTask()
    end
end

function M.stop()
    stopped = true
    if restartTimer then
        restartTimer:stop()
        restartTimer = nil
    end
    if task then
        local t = task
        task = nil
        t:terminate()
    end
end

function M.isVoiceOn()
    return voiceOn
end

function M.lastVoiceOnTimestamp()
    return lastVoiceOnAt
end

function M.isWatcherRunning()
    return task ~= nil
end

-- 窗口集合变化次数（每次 SET 且窗号集合改变 +1），供调用方判断"期间窗口有没有动过"
function M.changeCount()
    return changes
end

-- 当前豆包浮窗的窗号集合签名（如 "5119,5122"，无窗时为 ""）。
-- 尺寸变化不改变签名，换窗号/出现/消失都会改变。供 mouse_voice 结束确认用：
-- 松手时签名与之后一致 = 结束点按完全没起效（窗原封不动），签名变了 = 豆包已经响应。
function M.windowSignature()
    return windowSig
end

-- 可选回调：M.onVoiceChange = function(isOn) end，状态转换时调用
M.onVoiceChange = nil

return M
