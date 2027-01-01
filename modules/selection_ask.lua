-- modules/selection_ask.lua
-- 选中内容 → 鼠标手势 ↑→（在 right_gestures.lua 中注册）→ 后台调用 OpenCode CLI → 悬浮小窗展示答案
-- 特性：
-- 1) 通过临时 Cmd+C 读取选中文本，读取后恢复原剪贴板文本，不污染剪贴板。
-- 2) 后台 hs.task 运行 opencode run --format json，不弹 OpenCode 主窗口、不切前台应用。
-- 3) 流式解析 text 事件并实时刷新小窗；记录 sessionID，支持在小窗底部输入框连续追问。
-- 4) 首次弹窗后把焦点还给原应用（Chrome），不打扰继续浏览；按 Esc 随时关闭小窗。
-- 5) 绑定 URL scheme：hammerspoon://selectionAsk?text=xxx 可直接带问题触发（不带 text 则抓当前选区）。

local M = {}

local config = require("modules.config").selectionAsk or {}

local CLI_PATH       = config.cliPath or "/Applications/OpenCode.app/Contents/Resources/opencode-cli"
local MODEL          = config.model or "auto" -- "auto"=跟随 OpenCode 最近选用的模型；字符串=固定模型；""=opencode.jsonc 默认
local TIMEOUT_SEC    = config.timeoutSec or 180
local PANEL_W        = config.width or 560
local PANEL_H        = config.height or 460
local MESSAGE_NAME   = "selectionAsk"
local DRAG_BAR_H     = 34
local WORK_DIR       = config.workDir or (os.getenv("HOME") .. "/work/selection-ask")
local FONT_SIZE      = tonumber(config.fontSize) or 16

local PROMPT_TEMPLATE = config.promptTemplate or (
    "我在浏览器里选中了一段内容，请帮我快速解答。\n"
    .. "规则：如果选中的内容本身是一个问题或一条指令，直接回答它或执行它；"
    .. "如果是名词、概念或一段话，用中文大白话解释清楚它是什么、什么意思。"
    .. "先直接给结论或答案，默认控制在 300 字以内，确实复杂再适度展开，不要使用表格。\n\n"
    .. "选中的内容：\n%s"
)

local PAGE_PROMPT_TEMPLATE = config.pagePromptTemplate or (
    "这是我在 Chrome 浏览器里正在看的网页，请帮我快速总结这个页面讲了什么。\n"
    .. "页面网址：%s\n\n"
    .. "规则：用 webfetch 工具获取网页内容（最多抓取 1~2 次，不要做多轮深度探索，不要再去逐个查它附带的其他链接）。"
    .. "抓取完成后直接给出最终总结，不要输出‘我先试着…’之类的过程解说。用中文大白话回答："
    .. "1) 这个页面主要是什么内容；2) 最核心的 2~4 个要点。总长度 300 字以内，不要使用表格。"
    .. "如果抓不到正文（例如需要登录），如实说一句抓不到正文，再根据网址客观说明是什么页面即可，不要编造。\n"
)

local ucc = nil
local wv = nil
local visible = false
local sessionID = nil
local currentTask = nil
local timeoutTimer = nil
local flushTimer = nil
local escHotkey = nil
local originApp = nil

local runSeq = 0
local stdoutBuf = ""
local stderrText = ""
local running = false
local statusKind = "idle" -- idle | thinking | done | error
local statusText = ""
local turns = {} -- { { q = "...", a = "...", err = false }, ... }
local uiDirty = false
local pageReady = false
local inputFocused = false
local activeModelLabel = ""

local function log(fmt, ...)
    print(string.format("[selection-ask] " .. fmt, ...))
end

local function stopTimer(t)
    if t then t:stop() end
    return nil
end

local function resolveModel()
    if MODEL ~= "auto" then
        return (MODEL ~= "" and MODEL) or nil
    end
    -- 从 OpenCode 本地库读最近一个非空 model 的会话（即你在界面里刚选用的模型）
    local db = os.getenv("HOME") .. "/.local/share/opencode/opencode.db"
    local f = io.open(db, "r")
    if not f then return nil end
    f:close()
    local cmd = "/usr/bin/sqlite3 -readonly -cmd '.timeout 150' \"" .. db
        .. "\" \"select model from session_v2 where model is not null and model != '' order by time_updated desc limit 1;\" 2>/dev/null"
    local p = io.popen(cmd)
    if not p then return nil end
    local out = p:read("*a")
    p:close()
    if not out or out:match("^%s*$") then return nil end
    local ok, m = pcall(hs.json.decode, (out:gsub("%s+$", "")))
    if ok and type(m) == "table" and m.providerID and m.id then
        local s = tostring(m.providerID) .. "/" .. tostring(m.id)
        if m.variant and m.variant ~= "" then s = s .. "#" .. tostring(m.variant) end
        return s
    end
    return nil
end

local function shortModelName(full)
    if not full or full == "" then return "默认模型" end
    local idPart = full:match("/([^/]+)$") or full
    local base, variant = idPart:match("^([^#]+)#(.+)$")
    if base then return base .. " · " .. variant end
    return idPart
end

local function syncUI()
    if not wv or not pageReady then uiDirty = true; return end
    uiDirty = false
    local payload = {
        statusKind = statusKind,
        statusText = statusText,
        turns = turns,
        running = running,
        modelLabel = activeModelLabel,
    }
    local js = "window.renderState && window.renderState(" .. hs.json.encode(payload) .. ");"
    wv:evaluateJavaScript(js)
end

local function scheduleSync()
    if uiDirty then return end
    uiDirty = true
    flushTimer = hs.timer.doAfter(0.08, function()
        flushTimer = nil
        syncUI()
    end)
end

local function buildHtml()
    local html = [==[<!doctype html><html><head><meta charset="utf-8"><style>
html,body{margin:0;height:100%;overflow:hidden;background:#1b1d22;color:#e8eaf0;
  font:13.5px/1.6 -apple-system,"PingFang SC","Helvetica Neue",sans-serif;}
body{box-sizing:border-box;display:flex;flex-direction:column;border-radius:10px;
  box-shadow:inset 0 0 0 1px rgba(255,255,255,.12);}
.bar{flex:0 0 __DRAG_H__px;display:flex;align-items:center;padding:0 14px;
  background:#252830;cursor:move;user-select:none;-webkit-user-select:none;gap:8px;}
.dot{width:8px;height:8px;border-radius:50%;background:#8a8f98;flex:none;}
.dot.thinking{background:#ffb020;animation:pulse 1s infinite;}
.dot.done{background:#30d158;}
.dot.error{background:#ff453a;}
@keyframes pulse{50%{opacity:.3;}}
.title{font-weight:600;font-size:13px;}
.status{color:#9aa0aa;font-size:12px;flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;}
.btn{border:0;border-radius:6px;background:#383c46;color:#d5d8e0;font-size:12px;
  padding:3px 9px;cursor:pointer;-webkit-user-select:none;}
.btn:hover{background:#4a5060;}
#chat{flex:1;overflow-y:auto;padding:12px 14px;user-select:text;-webkit-user-select:text;}
.turn{margin-bottom:16px;}
.q{background:#2a303d;border-left:3px solid #5e9bff;border-radius:6px;padding:8px 10px;
  color:#cfd8ec;white-space:pre-wrap;word-break:break-word;font-size:14px;margin-bottom:9px;max-height:170px;overflow-y:auto;}
.q .qlabel{color:#7ea6f5;font-size:12px;margin-bottom:3px;font-weight:600;}
.a{font-size:__FONT_SIZE__px;line-height:1.65;white-space:pre-wrap;word-break:break-word;color:#eef0f5;}
.a pre{background:#14161a;border-radius:6px;padding:10px 11px;overflow-x:auto;white-space:pre;}
.a code{font-family:Menlo,monospace;font-size:0.9em;background:rgba(255,255,255,.09);padding:1px 4px;border-radius:4px;}
.a pre code{background:none;padding:0;}
.a.err{color:#ff8a80;}
.cursor{display:inline-block;width:7px;height:14px;background:#5e9bff;vertical-align:-2px;animation:pulse .8s infinite;}
.empty{color:#7c828e;text-align:center;margin-top:80px;font-size:13px;}
#inputbar{flex:0 0 48px;display:flex;align-items:center;gap:8px;padding:0 12px;
  border-top:1px solid rgba(255,255,255,.08);background:#202329;}
#q{flex:1;height:34px;border-radius:7px;border:1px solid rgba(255,255,255,.15);
  background:#2b2f38;color:#fff;padding:0 11px;font-size:14px;outline:none;box-sizing:border-box;}
#q:focus{border-color:#5e9bff;}
#send{background:#0a84ff;color:#fff;font-weight:600;padding:0 14px;height:32px;border-radius:7px;border:0;cursor:pointer;}
#send:disabled{background:#3a3f4b;color:#888;cursor:default;}
</style></head><body>
<div class="bar" id="dragbar">
  <span class="dot" id="dot"></span>
  <span class="title">OpenCode 快问</span>
  <span id="modeltag" style="color:#7ea6f5;font-size:11px;background:rgba(94,155,255,.12);padding:1px 6px;border-radius:4px;white-space:nowrap;"></span>
  <span class="status" id="status">就绪</span>
  <button class="btn" id="newchat" title="清空并开启新话题">新话题</button>
  <button class="btn" id="closebtn" title="关闭 (Esc)">✕</button>
</div>
<div id="chat"><div class="empty">在 Chrome 选中内容后按住右键画「↑ →」提问</div></div>
<div id="inputbar">
  <input id="q" type="text" placeholder="追问当前话题…（Enter 发送，Esc 关闭小窗）" autocomplete="off">
  <button id="send">发送</button>
</div>
<script>
var lastState = null;
function send(o){ try{ window.webkit.messageHandlers.__MSG__.postMessage(o); }catch(e){} }
send({ action: 'ready' });
function esc(s){ return String(s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;'); }
function md(s){
  var blocks = String(s || '').split('```');
  for (var i = 0; i < blocks.length; i++) {
    if (i % 2 === 1) {
      var code = blocks[i].replace(/^[^\n]*\n/, '');
      blocks[i] = '<pre><code>' + esc(code) + '</code></pre>';
    } else {
      var t = esc(blocks[i]);
      t = t.replace(/`([^`\n]+)`/g, '<code>$1</code>');
      t = t.replace(/\*\*([^*\n]+)\*\*/g, '<strong>$1</strong>');
      t = t.replace(/^###\s+(.+)$/gm, '<b>$1</b>');
      t = t.replace(/^##\s+(.+)$/gm, '<b style="font-size:14.5px">$1</b>');
      blocks[i] = t;
    }
  }
  return blocks.join('');
}
window.renderState = function(s){
  lastState = s;
  var chat = document.getElementById('chat');
  var atBottom = (chat.scrollTop + chat.clientHeight >= chat.scrollHeight - 60);
  document.getElementById('dot').className = 'dot ' + s.statusKind;
  document.getElementById('status').textContent = s.statusText || '';
  document.getElementById('modeltag').textContent = s.modelLabel || '';
  document.getElementById('send').disabled = !!s.running;
  var turns = Array.isArray(s.turns) ? s.turns : [];
  if (turns.length === 0) {
    chat.innerHTML = '<div class="empty">在 Chrome 选中内容后按住右键画「↑ →」提问</div>';
    return;
  }
  var html = '';
  for (var i = 0; i < turns.length; i++) {
    var t = turns[i];
    var isLast = (i === turns.length - 1);
    html += '<div class="turn"><div class="q"><div class="qlabel">' + (t.followup ? '追问' : (t.page ? '当前页面' : '选中内容')) + '</div>'
         + esc(t.q) + '</div><div class="a' + (t.err ? ' err' : '') + '">'
         + (t.a ? md(t.a) : '') + (isLast && s.running ? '<span class="cursor"></span>' : '') + '</div></div>';
  }
  chat.innerHTML = html;
  if (atBottom || s.running) chat.scrollTop = chat.scrollHeight;
};
function submitFollowup(){
  var inp = document.getElementById('q');
  var v = inp.value.trim();
  if (!v || (lastState && lastState.running)) return;
  inp.value = '';
  send({ action: 'followup', text: v });
}
document.getElementById('send').addEventListener('click', submitFollowup);
document.getElementById('q').addEventListener('keydown', function(e){
  if (e.key === 'Enter') submitFollowup();
});
var qEl = document.getElementById('q');
qEl.addEventListener('focus', function(){ send({ action: 'inputFocus', focused: true }); });
qEl.addEventListener('blur', function(){ send({ action: 'inputFocus', focused: false }); });
document.getElementById('closebtn').addEventListener('click', function(e){
  e.stopPropagation(); send({ action: 'close' });
});
document.getElementById('newchat').addEventListener('click', function(e){
  e.stopPropagation(); send({ action: 'newchat' });
});
</script></body></html>
]==]
    html = html:gsub("__DRAG_H__", tostring(DRAG_BAR_H)):gsub("__MSG__", MESSAGE_NAME):gsub("__FONT_SIZE__", tostring(FONT_SIZE))
    return html
end

local function ensureWindow()
    if wv then return end

    ucc = hs.webview.usercontent.new(MESSAGE_NAME)
    ucc:setCallback(function(message)
        local body = message and message.body
        if type(body) ~= "table" then return end

        if body.action == "ready" then
            log("webview ready received")
            pageReady = true
            syncUI()
        elseif body.action == "followup" and type(body.text) == "string" and body.text ~= "" then
            M.askFollowup(body.text)
        elseif body.action == "inputFocus" then
            inputFocused = (body.focused == true)
        elseif body.action == "close" then
            M.hide()
        elseif body.action == "newchat" then
            M.newChat()
        end
    end)

    local frame = { x = 200, y = 200, w = PANEL_W, h = PANEL_H }
    wv = hs.webview.new(frame, {}, ucc)
    wv:windowStyle({ "borderless" })
    wv:level(hs.drawing.windowLevels.floating)
    wv:behaviorAsLabels({ "canJoinAllSpaces", "stationary" })
    wv:allowTextEntry(true) -- 允许底部输入框获得焦点打字
    wv:html(buildHtml())

    -- 鼠标事件精细接管（复用 keypad 思路并加强）：
    -- 1) 按住顶部空白拖动条移动窗口；
    -- 2) 右上角「新话题」「✕」按钮直接由 Lua 执行，不受窗口未激活时“首击只激活”影响；
    -- 3) 底部输入栏点击时先激活 Hammerspoon 再用 JS 强制 focus 输入框并吞掉原始点击，避免键盘输入串台到其他应用；
    -- 4) 右下角「发送」按钮直接读取输入框文本提交；中间聊天区照常放行（可选中复制答案）。
    M.drag = nil
    M.dragWatcher = hs.eventtap.new({
        hs.eventtap.event.types.leftMouseDown,
        hs.eventtap.event.types.leftMouseDragged,
        hs.eventtap.event.types.leftMouseUp,
    }, function(e)
        local t = e:getType()
        if t == hs.eventtap.event.types.leftMouseDown then
            if visible and wv then
                local p = e:location()
                local f = wv:frame()
                local inWin = p.x >= f.x and p.x <= f.x + f.w and p.y >= f.y and p.y <= f.y + f.h
                if inWin then
                    -- 右上角 ✕ 关闭按钮（右侧约 40px）
                    if p.y <= f.y + DRAG_BAR_H and p.x >= f.x + f.w - 48 then
                        M.hide()
                        return true
                    end
                    -- 右上角「新话题」按钮（关闭按钮左侧约 75px）
                    if p.y <= f.y + DRAG_BAR_H and p.x >= f.x + f.w - 125 and p.x < f.x + f.w - 48 then
                        M.newChat()
                        return true
                    end
                    -- 顶部拖动条区域（左侧标题/拖动区）
                    if p.y <= f.y + DRAG_BAR_H and p.x < f.x + f.w - 130 then
                        M.drag = { mouse = { x = p.x, y = p.y }, origin = { x = f.x, y = f.y } }
                        return true
                    end
                    -- 底部发送按钮（右下约 72px）
                    if p.y >= f.y + f.h - 50 and p.x >= f.x + f.w - 74 then
                        wv:evaluateJavaScript("document.getElementById('q').value", function(val)
                            if type(val) == "string" and val:match("%S") then
                                wv:evaluateJavaScript("document.getElementById('q').value = ''")
                                M.askFollowup(val)
                            end
                        end)
                        return true
                    end
                    -- 底部输入框区域：仅在尚未聚焦时接管点击以强制聚焦（防串台）；
                    -- 已聚焦后原样放行事件，保证拖拽选词及 mouse_voice 长按语音可正常收到 down/up。
                    if p.y >= f.y + f.h - 50 then
                        if inputFocused then
                            return false
                        end
                        local hsApp = hs.application.get(hs.processInfo.bundleID)
                        if hsApp then hsApp:activate() end
                        wv:bringToFront()
                        hs.timer.doAfter(0.15, function()
                            if visible and wv then
                                wv:evaluateJavaScript("var i=document.getElementById('q'); i.focus(); i.setSelectionRange(i.value.length, i.value.length);")
                            end
                        end)
                        return true
                    end
                end
            end
        elseif t == hs.eventtap.event.types.leftMouseDragged then
            if M.drag and wv then
                local p = e:location()
                wv:topLeft({
                    x = M.drag.origin.x + (p.x - M.drag.mouse.x),
                    y = M.drag.origin.y + (p.y - M.drag.mouse.y),
                })
                return true
            end
        else
            if M.drag then
                M.drag = nil
                return true
            end
        end
        return false
    end):start()
end

local function killCurrentTask()
    runSeq = runSeq + 1
    timeoutTimer = stopTimer(timeoutTimer)
    flushTimer = stopTimer(flushTimer)
    if currentTask then
        local ok, runningNow = pcall(function() return currentTask:isRunning() end)
        if ok and runningNow then
            pcall(function() currentTask:terminate() end)
        end
        currentTask = nil
    end
end

local function positionNearMouse()
    if not wv then return end
    local pt = hs.mouse.absolutePosition()
    local scr = hs.screen.mainScreen()
    -- 找鼠标所在的屏幕
    for _, s in ipairs(hs.screen.allScreens()) do
        local f = s:fullFrame()
        if pt.x >= f.x and pt.x <= f.x + f.w and pt.y >= f.y and pt.y <= f.y + f.h then
            scr = s
            break
        end
    end
    local vf = scr:frame()
    local x = pt.x + 24
    local y = pt.y - 20
    if x + PANEL_W > vf.x + vf.w - 10 then x = pt.x - PANEL_W - 24 end
    if y + PANEL_H > vf.y + vf.h - 10 then y = vf.y + vf.h - PANEL_H - 10 end
    if x < vf.x + 10 then x = vf.x + 10 end
    if y < vf.y + 10 then y = vf.y + 10 end
    wv:frame({ x = x, y = y, w = PANEL_W, h = PANEL_H })
end

local function restoreOriginFocus()
    if originApp and originApp:bundleID() ~= hs.processInfo.bundleID then
        pcall(function() originApp:activate() end)
    end
end

function M.show(opts)
    ensureWindow()
    if opts and opts.reposition then positionNearMouse() end
    wv:show()
    visible = true
    if escHotkey then escHotkey:enable() end
    syncUI()
end

function M.hide()
    inputFocused = false
    if currentTask then killCurrentTask() end
    running = false
    if statusKind == "thinking" then
        statusKind = "idle"
        statusText = "已取消"
    end
    if wv then wv:hide() end
    visible = false
    if escHotkey then escHotkey:disable() end
    M.drag = nil
    restoreOriginFocus()
end

function M.newChat()
    killCurrentTask()
    running = false
    sessionID = nil
    turns = {}
    statusKind = "idle"
    statusText = "新话题已就绪"
    syncUI()
end

local function parseJsonLine(line)
    if line == "" then return end
    local ok, obj = pcall(hs.json.decode, line)
    if not ok or type(obj) ~= "table" then return end
    if type(obj.sessionID) == "string" and obj.sessionID ~= "" then
        sessionID = obj.sessionID
    end
    if obj.type == "step_start" then
        -- 工具调用阶段可能有多步，清空上一阶段的过程解说，只保留最终回答文本
        local cur = turns[#turns]
        if cur and cur.a ~= "" and cur.stepCount and cur.stepCount > 0 then
            cur.a = ""
            scheduleSync()
        end
        if cur then cur.stepCount = (cur.stepCount or 0) + 1 end
    elseif obj.type == "text" and type(obj.part) == "table" and type(obj.part.text) == "string" then
        local cur = turns[#turns]
        if cur then cur.a = cur.a .. obj.part.text end
        scheduleSync()
    elseif obj.type == "error" then
        local msg = "OpenCode 返回错误"
        if type(obj.error) == "table" and type(obj.error.data) == "table" and obj.error.data.message then
            msg = tostring(obj.error.data.message)
        end
        stderrText = stderrText .. "\n" .. msg
    end
end

local function flushRemainingLines()
    if stdoutBuf ~= "" then
        local line = stdoutBuf:gsub("\r$", "")
        stdoutBuf = ""
        parseJsonLine(line)
    end
end

local function runOpenCode(prompt, isFollowup)
    ensureWindow()
    killCurrentTask()

    local probe = io.open(CLI_PATH, "r")
    if probe then probe:close() else
        statusKind = "error"
        statusText = "找不到 opencode-cli"
        turns[#turns + 1] = { q = prompt, a = "未找到 CLI：" .. CLI_PATH, err = true }
        syncUI()
        M.show({})
        return
    end

    running = true
    statusKind = "thinking"
    statusText = isFollowup and "正在追问…" or "正在思考…"
    stdoutBuf = ""
    stderrText = ""

    if not isFollowup then
        sessionID = nil
        turns = {}
    end

    local displayQ = prompt
    turns[#turns + 1] = { q = displayQ, a = "", followup = isFollowup }
    M.show({ reposition = not visible })

    local myRun = runSeq -- killCurrentTask 刚递增过，本次运行就用当前序号

    -- 不固定 --title，交给 OpenCode 按问题内容自动生成会话标题，方便在项目里查找
    local args = { "run", "--format", "json" }
    if sessionID and isFollowup then
        args[#args + 1] = "--session"
        args[#args + 1] = sessionID
    end
    local useModel = resolveModel()
    activeModelLabel = shortModelName(useModel)
    if useModel then
        args[#args + 1] = "-m"
        args[#args + 1] = useModel
    end
    args[#args + 1] = prompt

    local task
    local finishCode = nil
    local function finishTask(exitCode)
        if myRun ~= runSeq then return end
        timeoutTimer = stopTimer(timeoutTimer)
        flushTimer = stopTimer(flushTimer)
        flushRemainingLines()

        local cur = turns[#turns]
        running = false
        log("任务结束 exit=%s ansLen=%d stderr=%s", tostring(exitCode), #(cur and cur.a or ""), stderrText:sub(1, 200))
        if exitCode == 0 and cur and cur.a ~= "" then
            statusKind = "done"
            statusText = "完成 · Esc 关闭"
        else
            statusKind = "error"
            statusText = "出错 (exit " .. tostring(exitCode) .. ")"
            local detail = (stderrText ~= "" and stderrText or "无输出"):sub(1, 1500)
            if cur then
                if cur.a == "" then
                    cur.a = detail
                else
                    cur.a = cur.a .. "\n\n[异常结束] " .. detail
                end
                cur.err = true
            end
        end
        syncUI()
    end

    -- 新版 hs.task 签名：new(launchPath, exitCallback, streamCallback, argumentsTable)
    -- streamCallback 参数为 (taskObj, stdOut, stdErr)，必须返回 boolean；taskObj 为 nil 表示退出后的最后一批残余输出
    task = hs.task.new(CLI_PATH, function(exitCode, stdOut, stdErr)
        if myRun ~= runSeq then return end
        if stdErr and stdErr ~= "" then stderrText = stderrText .. stdErr end
        finishCode = exitCode
        currentTask = nil
        -- 官方说明最后一批 stream 回调可能晚于 exitCallback 到达，延迟 0.12s 再结算
        hs.timer.doAfter(0.12, function()
            if finishCode ~= nil then finishTask(finishCode) end
        end)
    end, function(taskObj, outChunk, errChunk)
        if myRun ~= runSeq then return true end
        if outChunk and outChunk ~= "" then
            stdoutBuf = stdoutBuf .. outChunk
            while true do
                local nl = stdoutBuf:find("\n", 1, true)
                if not nl then break end
                local line = stdoutBuf:sub(1, nl - 1):gsub("\r$", "")
                stdoutBuf = stdoutBuf:sub(nl + 1)
                parseJsonLine(line)
            end
        end
        if errChunk and errChunk ~= "" then
            stderrText = stderrText .. errChunk
        end
        if taskObj == nil and finishCode ~= nil then
            -- 最后一批输出已送达，立即结算
            finishTask(finishCode)
            finishCode = nil
        end
        return true
    end, args)

    currentTask = task
    -- 指定独立工作目录：所有快问会话统一归入 OpenCode 的 selection-ask 项目，不污染 .hammerspoon
    os.execute('mkdir -p "' .. WORK_DIR .. '"')
    pcall(function() task:setWorkingDirectory(WORK_DIR) end)
    log("启动任务 workDir=%s prompt=%s", WORK_DIR, prompt:sub(1, 40))
    local started, startErr = pcall(function() task:start() end)
    if started and task then pcall(function() task:closeInput() end) end
    if not started then log("task start pcall failed: %s", tostring(startErr)) end
    if not started then
        currentTask = nil
        running = false
        statusKind = "error"
        statusText = "启动 OpenCode 失败"
        local cur = turns[#turns]
        if cur then cur.a = "无法启动进程：" .. CLI_PATH; cur.err = true end
        syncUI()
        return
    end

    timeoutTimer = hs.timer.doAfter(TIMEOUT_SEC, function()
        if myRun ~= runSeq then return end
        killCurrentTask()
        running = false
        statusKind = "error"
        statusText = "超时已终止"
        local cur = turns[#turns]
        if cur then cur.err = true; if cur.a == "" then cur.a = "超过 " .. TIMEOUT_SEC .. " 秒未返回，已终止。" end end
        syncUI()
    end)

    syncUI()
    -- 弹窗展示但不抢 Chrome 焦点（用户想打字追问时再点小窗输入框）
    hs.timer.doAfter(0.08, restoreOriginFocus)
end

function M.askText(text)
    if type(text) ~= "string" then return end
    local trimmed = text:match("^%s*(.-)%s*$") or ""
    if trimmed == "" then
        hs.alert.show("没有选中内容", 0.8)
        return
    end
    -- 记录原前台应用（若当前就是 Hammerspoon 自己，则保留上次记录的）
    local front = hs.application.frontmostApplication()
    if front and front:bundleID() ~= hs.processInfo.bundleID then
        originApp = front
    end
    local prompt = string.format(PROMPT_TEMPLATE, trimmed)
    -- 对话气泡里只展示原文，不展示包装提示词
    local isFollowup = false
    runOpenCode(prompt, isFollowup)
    turns[#turns].q = trimmed
    syncUI()
end

function M.askFollowup(text)
    if type(text) ~= "string" or text:match("^%s*$") then return end
    local trimmed = text:match("^%s*(.-)%s*$") or ""
    if running then
        statusText = "正在回答中，请稍候…"
        syncUI()
        return
    end
    runOpenCode(trimmed, true)
end

-- 无选区时询问当前页面：通过 Cmd+L + Cmd+C 复制地址栏 URL，再 Esc 退回网页
function M.askCurrentPage(oldText, restoreClip)
    if escHotkey then escHotkey:disable() end
    hs.timer.doAfter(0.08, function()
        hs.eventtap.keyStroke({ "cmd" }, "l", 0)
        local before2 = hs.pasteboard.changeCount()
        hs.timer.doAfter(0.12, function()
            hs.eventtap.keyStroke({ "cmd" }, "c", 0)
            local n = 0
            local p2
            p2 = hs.timer.doEvery(0.03, function()
                n = n + 1
                local changed = hs.pasteboard.changeCount() ~= before2
                if changed or n >= 12 then
                    p2:stop()
                    local url = changed and hs.pasteboard.getContents() or nil
                    -- 退出地址栏聚焦回到网页（发 Esc 前确保全局 Esc 热键处于禁用态，避免误关小窗）
                    hs.eventtap.keyStroke({}, "escape", 0)
                    hs.timer.doAfter(0.05, function()
                        if visible and escHotkey then escHotkey:enable() end
                        restoreClip()
                        if type(url) == "string" and url:match("^https?://") then
                            M.askPage(url)
                        else
                            hs.alert.show("未能获取当前页面地址", 1.2)
                            log("未能获取当前页面 URL: %s", tostring(url))
                        end
                    end)
                end
            end)
        end)
    end)
end

function M.askPage(url)
    if type(url) ~= "string" or url == "" then return end
    local front = hs.application.frontmostApplication()
    if front and front:bundleID() ~= hs.processInfo.bundleID then
        originApp = front
    end
    runOpenCode(string.format(PAGE_PROMPT_TEMPLATE, url), false)
    turns[#turns].q = url
    turns[#turns].page = true
    syncUI()
end

-- 通过临时 Cmd+C 抓取选中文本（拿到后恢复旧剪贴板文本）；无选区则询问当前地址栏所在页面
function M.askFromSelection()
    local front = hs.application.frontmostApplication()
    if front and front:bundleID() ~= hs.processInfo.bundleID then
        originApp = front
    end
    local oldText = hs.pasteboard.getContents()
    local function restoreClip()
        if type(oldText) == "string" then
            hs.timer.doAfter(0.08, function()
                hs.pasteboard.setContents(oldText)
            end)
        end
    end

    hs.timer.doAfter(0.05, function()
        local before = hs.pasteboard.changeCount()
        hs.eventtap.keyStroke({ "cmd" }, "c", 0)
        local attempts = 0
        local poll
        poll = hs.timer.doEvery(0.03, function()
            attempts = attempts + 1
            local changed = hs.pasteboard.changeCount() ~= before
            if changed then
                poll:stop()
                local copied = hs.pasteboard.getContents()
                restoreClip()
                if type(copied) == "string" and copied:match("%S") then
                    M.askText(copied)
                else
                    M.askCurrentPage(oldText, restoreClip)
                end
            elseif attempts >= 12 then
                poll:stop()
                -- 无选区：转入读取当前页面 URL
                M.askCurrentPage(oldText, restoreClip)
            end
        end)
    end)
end

function M.init()
    require("hs.ipc") -- 开启 Hammerspoon 本地 IPC 端口，便于用 hs CLI 调试模块状态
    if not escHotkey then
        escHotkey = hs.hotkey.bind({}, "escape", function()
            M.hide()
        end)
        escHotkey:disable()
    end

    -- macOS NSURL 会把 URL host 统一转成小写，因此绑定全小写 "selectionask"
    local handler = function(_, params)
        local ok, err = xpcall(function()
            if params and type(params.text) == "string" and params.text ~= "" then
                M.askText(params.text)
            elseif params and type(params.followup) == "string" and params.followup ~= "" then
                M.askFollowup(params.followup)
            else
                M.askFromSelection()
            end
        end, debug.traceback)
        if not ok then log("handler exception: %s", tostring(err)) end
    end
    hs.urlevent.bind("selectionask", handler)
    hs.urlevent.bind("selectionAsk", handler)

    activeModelLabel = shortModelName(resolveModel())
    log("已启动，模型配置=%s (当前解析=%s)，CLI=%s", tostring(MODEL), tostring(resolveModel()), CLI_PATH)
end

function M.getFrame()
    return wv and wv:frame() or nil
end

-- 供 mouse_voice 判定：点是否落在小窗底部输入框内（不含右下角发送按钮）
-- hs.webview 的 WKWebView 不向系统暴露内部 <input> 的 AXTextField 角色，需用此几何判定补充
function M.isInputArea(point)
    if not visible or not wv or not point then return false end
    local f = wv:frame()
    return point.x >= f.x + 8 and point.x <= f.x + f.w - 74
        and point.y >= f.y + f.h - 50 and point.y <= f.y + f.h - 4
end

-- 供控制台调试：selask.status()
function M.status()
    return string.format("visible=%s running=%s session=%s task=%s turns=%d",
        tostring(visible), tostring(running), tostring(sessionID),
        tostring(currentTask ~= nil), #turns)
end

return M
