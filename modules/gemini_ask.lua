-- modules/gemini_ask.lua
-- Chrome 选中内容 / 当前页面（含 X 推文自动抓正文）→ 鼠标手势 ↑←（在 right_gestures.lua 中注册）→ 唤起 Gemini APP 自动粘贴发送
--
-- 设计说明：
-- 1) Gemini.app（com.google.GeminiMacOS）为原生桌面端，无内置 CLI，因此通过激活窗口 + 粘贴发送实现。
-- 2) Gemini 云端抓取无法绕过 X（Twitter）登录墙与反爬限制；遇到 x.com / twitter.com 推文链接时，
--    本模块先在本地异步调用 api.fxtwitter.com 拉取推文正文（含 X Article 长文与引用推文），
--    再把纯文本连同提示词粘贴进 Gemini APP，绕过读不到 X 链接的问题。
-- 3) 剪贴板仅短暂借用，发送完成后自动恢复原有文本剪贴板。
-- 4) 绑定 URL scheme：hammerspoon://geminiask?text=xxx（或 ?url=xxx）便于调试与外部触发。

local M = {}

local config = require("modules.config").geminiAsk or {}

local BUNDLE_ID            = config.bundleID or "com.google.GeminiMacOS"
local MODE                 = config.mode or "minichat"     -- "minichat"（全局快捷键 Option+Space）或 "main"（激活主窗口 + Cmd+N）
local NEW_CHAT             = config.newChat ~= false       -- main 模式下是否先发 Cmd+N 开新对话
local AUTO_SEND            = config.autoSend ~= false      -- 粘贴后是否自动回车发送
local MINICHAT_MODS        = config.minichatMods or { "alt" }
local MINICHAT_KEY         = config.minichatKey or "space"
local AFTER_MINICHAT_DELAY = config.afterMinichatDelay or 0.35
local AFTER_ACTIVATE_DELAY = config.afterActivateDelay or 0.15
local AFTER_NEWCHAT_DELAY  = config.afterNewChatDelay or 0.28
local AFTER_PASTE_DELAY    = config.afterPasteDelay or 0.22
local RESTORE_CLIP_DELAY   = config.restoreClipDelay or 0.50
local FXTWITTER_API        = config.fxtwitterApi or "https://api.fxtwitter.com"
local DEBUG                = config.debug == true

local SELECTION_PROMPT = config.selectionPrompt or (
    "我在浏览器里选中了一段内容，请用中文大白话直接回答或解释清楚它是什么意思：\n\n%s"
)

local TWEET_PROMPT = config.tweetPrompt or (
    "这是我在 X 上看到的一条推文，请用中文大白话帮我快速看懂它讲了什么、核心观点或背景是什么：\n\n%s"
)

local PAGE_PROMPT = config.pagePrompt or (
    "请帮我快速总结这个网页的核心内容，用中文大白话列出重点：\n%s"
)

local function log(fmt, ...)
    if DEBUG then
        print(string.format("[gemini-ask] " .. fmt, ...))
    end
end

-- 解析 X / Twitter 推文 URL，返回 user, statusId（兼容 x.com / twitter.com / mobile / i/web）
local function parseTweetUrl(url)
    if type(url) ~= "string" then return nil end
    local trimmed = url:match("^%s*(.-)%s*$") or ""
    -- https://x.com/i/web/status/123456
    local webId = trimmed:match("^https?://[%w%.%-]*twitter%.com/i/web/status/(%d+)")
        or trimmed:match("^https?://[%w%.%-]*x%.com/i/web/status/(%d+)")
    if webId then
        return "i", webId
    end
    -- https://x.com/<user>/status/<id>
    local user, id = trimmed:match("^https?://[%w%.%-]*x%.com/([%w_]+)/status/(%d+)")
    if not user then
        user, id = trimmed:match("^https?://[%w%.%-]*twitter%.com/([%w_]+)/status/(%d+)")
    end
    if user and id then
        return user, id
    end
    return nil
end

local function isXDomain(url)
    if type(url) ~= "string" then return false end
    return url:match("^https?://[%w%.%-]*x%.com/") ~= nil
        or url:match("^https?://[%w%.%-]*twitter%.com/") ~= nil
end

-- 从 FxTwitter JSON 里抽取单条推文文本（含 X Article 长文）
local function formatTweetBody(tweet)
    if type(tweet) ~= "table" then return "" end
    local parts = {}

    local author = tweet.author
    if type(author) == "table" then
        local name = author.name or ""
        local handle = author.screen_name or ""
        if name ~= "" and handle ~= "" then
            parts[#parts + 1] = string.format("作者：%s (@%s)", name, handle)
        elseif handle ~= "" then
            parts[#parts + 1] = "作者：@" .. handle
        end
    end

    if type(tweet.created_at) == "string" and tweet.created_at ~= "" then
        parts[#parts + 1] = "时间：" .. tweet.created_at
    end

    local text = type(tweet.text) == "string" and tweet.text:match("^%s*(.-)%s*$") or ""
    if text ~= "" then
        parts[#parts + 1] = "\n正文：\n" .. text
    end

    -- X Article 长文章支持
    if type(tweet.article) == "table" then
        local art = tweet.article
        local artLines = {}
        if type(art.title) == "string" and art.title ~= "" then
            artLines[#artLines + 1] = "长文标题：" .. art.title
        end
        local blocks = type(art.content) == "table" and art.content.blocks or nil
        if type(blocks) == "table" and #blocks > 0 then
            local bodyLines = {}
            for _, b in ipairs(blocks) do
                if type(b) == "table" and type(b.text) == "string" and b.text:match("%S") then
                    bodyLines[#bodyLines + 1] = b.text
                end
            end
            if #bodyLines > 0 then
                artLines[#artLines + 1] = table.concat(bodyLines, "\n")
            end
        elseif type(art.preview_text) == "string" and art.preview_text ~= "" then
            artLines[#artLines + 1] = art.preview_text
        end
        if #artLines > 0 then
            parts[#parts + 1] = "\n" .. table.concat(artLines, "\n")
        end
    end

    -- 引用推文
    if type(tweet.quote) == "table" then
        local qBody = formatTweetBody(tweet.quote)
        if qBody ~= "" then
            parts[#parts + 1] = "\n--- 引用的推文 ---\n" .. qBody
        end
    end

    -- 媒体简要提示
    if type(tweet.media) == "table" and type(tweet.media.all) == "table" and #tweet.media.all > 0 then
        local mediaCount = #tweet.media.all
        local alts = {}
        for _, m in ipairs(tweet.media.all) do
            if type(m) == "table" and type(m.altText) == "string" and m.altText:match("%S") then
                alts[#alts + 1] = m.altText
            end
        end
        local line = string.format("\n[附带 %d 个媒体文件]", mediaCount)
        if #alts > 0 then
            line = line .. "\n图片说明：" .. table.concat(alts, "；")
        end
        parts[#parts + 1] = line
    end

    return table.concat(parts, "\n")
end

-- 将最终文本送入 Gemini APP（粘贴 + 可选回车发送），完成后恢复原剪贴板
local function sendPromptToGemini(prompt, oldClip)
    if type(prompt) ~= "string" or prompt == "" then return end

    local function restoreClip()
        if type(oldClip) == "string" then
            hs.timer.doAfter(RESTORE_CLIP_DELAY, function()
                hs.pasteboard.setContents(oldClip)
            end)
        end
    end

    local function isGeminiFrontmost()
        local front = hs.application.frontmostApplication()
        return front and front:bundleID() == BUNDLE_ID
    end

    local function pasteAndSend()
        if not isGeminiFrontmost() then
            log("粘贴前校验失败：前台不是 Gemini，放弃粘贴防止串台")
            hs.alert.show("未切到 Gemini 窗口，已取消粘贴", 1.8)
            restoreClip()
            return
        end
        hs.pasteboard.setContents(prompt)
        hs.timer.doAfter(0.06, function()
            if not isGeminiFrontmost() then
                restoreClip()
                return
            end
            hs.eventtap.keyStroke({ "cmd" }, "v", 0)
            if AUTO_SEND then
                hs.timer.doAfter(AFTER_PASTE_DELAY, function()
                    if isGeminiFrontmost() then
                        hs.eventtap.keyStroke({}, "return", 0)
                    end
                    restoreClip()
                end)
            else
                restoreClip()
            end
        end)
    end

    local function triggerWindowAndSend(app)
        local menuPath = (MODE == "minichat")
            and { "File", "Open Mini Chat" }
            or  { "File", "Open App" }

        local selected = app:selectMenuItem(menuPath)
        log("selectMenuItem(%s) -> %s", table.concat(menuPath, " > "), tostring(selected))
        app:activate()
        if not selected and MODE == "minichat" then
            -- 兜底：菜单项不可用时再试全局快捷键
            hs.eventtap.keyStroke(MINICHAT_MODS, MINICHAT_KEY, 0)
        end

        local waited = 0
        local maxWait = 50 -- 最多等 2.5 秒
        local timer
        timer = hs.timer.doEvery(0.05, function()
            waited = waited + 1
            if isGeminiFrontmost() or waited >= maxWait then
                timer:stop()
                if not isGeminiFrontmost() then
                    hs.alert.show("等待 Gemini 窗口超时，已取消粘贴", 1.8)
                    restoreClip()
                    return
                end
                local waitBeforeChat = (MODE == "minichat") and AFTER_MINICHAT_DELAY or AFTER_ACTIVATE_DELAY
                hs.timer.doAfter(waitBeforeChat, function()
                    if NEW_CHAT then
                        local okNew = app:selectMenuItem({ "File", "New Chat" })
                        log("selectMenuItem(File > New Chat) -> %s", tostring(okNew))
                        if not okNew then
                            hs.eventtap.keyStroke({ "cmd", "shift" }, "o", 0)
                        end
                        hs.timer.doAfter(AFTER_NEWCHAT_DELAY, pasteAndSend)
                    else
                        pasteAndSend()
                    end
                end)
            end
        end)
    end

    local app = hs.application.get(BUNDLE_ID)
    if app then
        triggerWindowAndSend(app)
        return
    end

    -- Gemini 尚未运行：先启动再唤起
    log("Gemini 未运行，正在启动 %s", BUNDLE_ID)
    local ok = hs.application.launchOrFocusByBundleID(BUNDLE_ID)
    if not ok then
        hs.alert.show("未能启动 Gemini APP", 1.5)
        restoreClip()
        return
    end

    local waitedLaunch = 0
    local launchTimer
    launchTimer = hs.timer.doEvery(0.1, function()
        waitedLaunch = waitedLaunch + 1
        local launched = hs.application.get(BUNDLE_ID)
        if launched or waitedLaunch >= 40 then
            launchTimer:stop()
            if not launched then
                hs.alert.show("等待 Gemini 启动超时", 1.5)
                restoreClip()
                return
            end
            hs.timer.doAfter(0.4, function()
                triggerWindowAndSend(launched)
            end)
        end
    end)
end

-- 通过 FxTwitter 拉取 X 推文正文后发给 Gemini
local function fetchTweetAndSend(url, user, id, oldClip)
    local apiUrl = string.format("%s/%s/status/%s", FXTWITTER_API, user, id)
    log("抓取推文: %s", apiUrl)
    local alertId = hs.alert.show("正在抓推文发给 Gemini…", 2.0)

    hs.http.asyncGet(apiUrl, { ["User-Agent"] = "Hammerspoon-GeminiAsk/1.0" }, function(status, body)
        if alertId then hs.alert.closeSpecific(alertId) end
        if status ~= 200 or type(body) ~= "string" or body == "" then
            log("FxTwitter 请求失败 status=%s", tostring(status))
            hs.alert.show("抓推文失败 (HTTP " .. tostring(status) .. ")，已改发原链接", 1.8)
            sendPromptToGemini(string.format(PAGE_PROMPT, url), oldClip)
            return
        end

        local ok, data = pcall(hs.json.decode, body)
        if not ok or type(data) ~= "table" or type(data.tweet) ~= "table" then
            log("FxTwitter 返回解析失败: %s", body:sub(1, 200))
            hs.alert.show("解析推文失败，已改发原链接", 1.8)
            sendPromptToGemini(string.format(PAGE_PROMPT, url), oldClip)
            return
        end

        local formatted = formatTweetBody(data.tweet)
        if formatted == "" then
            hs.alert.show("推文正文为空，已改发原链接", 1.5)
            sendPromptToGemini(string.format(PAGE_PROMPT, url), oldClip)
            return
        end

        formatted = formatted .. "\n\n原推文链接：" .. url
        sendPromptToGemini(string.format(TWEET_PROMPT, formatted), oldClip)
    end)
end

function M.askText(text, oldClip)
    if type(text) ~= "string" then return end
    local trimmed = text:match("^%s*(.-)%s*$") or ""
    if trimmed == "" then
        hs.alert.show("没有选中内容", 0.8)
        return
    end
    local user, id = parseTweetUrl(trimmed)
    if user and id then
        fetchTweetAndSend(trimmed, user, id, oldClip)
        return
    end
    sendPromptToGemini(string.format(SELECTION_PROMPT, trimmed), oldClip)
end

function M.askUrl(url, oldClip)
    if type(url) ~= "string" or not url:match("^https?://") then
        hs.alert.show("未能获取当前页面地址", 1.2)
        return
    end
    local user, id = parseTweetUrl(url)
    if user and id then
        fetchTweetAndSend(url, user, id, oldClip)
        return
    end
    if isXDomain(url) then
        hs.alert.show("当前是 X 列表/主页，请选中文字或点进单条推文再试", 2.0)
        if type(oldClip) == "string" then
            hs.timer.doAfter(0.08, function() hs.pasteboard.setContents(oldClip) end)
        end
        return
    end
    sendPromptToGemini(string.format(PAGE_PROMPT, url), oldClip)
end

-- 无选区时读取 Chrome 地址栏 URL
local function askCurrentPage(oldClip)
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
                    hs.eventtap.keyStroke({}, "escape", 0)
                    hs.timer.doAfter(0.05, function()
                        M.askUrl(url, oldClip)
                    end)
                end
            end)
        end)
    end)
end

-- 主入口：由 right_gestures.lua 的 ↑← 手势触发
function M.askFromSelection()
    local oldClip = hs.pasteboard.getContents()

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
                if type(copied) == "string" and copied:match("%S") then
                    M.askText(copied, oldClip)
                else
                    askCurrentPage(oldClip)
                end
            elseif attempts >= 12 then
                poll:stop()
                askCurrentPage(oldClip)
            end
        end)
    end)
end

function M.init()
    local handler = function(_, params)
        local oldClip = hs.pasteboard.getContents()
        if params and type(params.url) == "string" and params.url ~= "" then
            M.askUrl(params.url, oldClip)
        elseif params and type(params.text) == "string" and params.text ~= "" then
            M.askText(params.text, oldClip)
        else
            M.askFromSelection()
        end
    end
    hs.urlevent.bind("geminiask", handler)
    hs.urlevent.bind("geminiAsk", handler)
    print(string.format("[gemini-ask] 已启动 mode=%s newChat=%s autoSend=%s",
        tostring(MODE), tostring(NEW_CHAT), tostring(AUTO_SEND)))
end

function M.status()
    return string.format("bundle=%s mode=%s newChat=%s autoSend=%s",
        BUNDLE_ID, MODE, tostring(NEW_CHAT), tostring(AUTO_SEND))
end

return M
