# Hammerspoon 配置

个人 macOS 效率工具配置，基于 [Hammerspoon](https://www.hammerspoon.org/)。

## 环境要求

- macOS + [Hammerspoon](https://www.hammerspoon.org/download/)
- 系统设置 → 隐私与安全性 → 辅助功能：勾选 Hammerspoon（事件监听 / 模拟按键必需）

## 安装

```bash
git clone git@github.com:zhangjinglin/hammerspoon.git ~/.hammerspoon
```

启动 Hammerspoon 即可，修改任意 `.lua` 文件会自动重载配置（`modules/utils.lua` 中的 pathwatcher）。

## 目录结构

```
~/.hammerspoon
├── init.lua            # 入口，控制各模块的启用/禁用
├── modules/            # 功能模块
├── bin/                # Swift 辅助进程源码与二进制
└── template.md         # Obsidian 日志模板
```

## 模块说明

| 模块 | 状态 | 功能 |
| --- | --- | --- |
| `mouse_gestures.lua` | 注释 | 右键鼠标手势：按住右键**上滑** = 显示/隐藏键盘显示程序（Keyboard Viewer），**下滑** = Return；普通右键点击仍正常弹出菜单(已被 keypad 面板取代) |
| `chrome_gestures.lua` | 注释 | ~~Chrome 专属右键手势~~（已合并到 `right_gestures.lua`） |
| `right_gestures.lua` | 启用 | 全局右键手势：单击（≤15px）还给原生右键菜单；`←` 删除（`Delete`）、`↑` 复制（`Cmd+C`）、`↓` 粘贴（`Cmd+V`）、`→` 回车（`Return`）；Chrome 额外支持 `↓→` 关闭标签页（`Cmd+W`）、`↑→` 问 OpenCode（小窗）、`↑←` 问 Gemini APP（自动抓 X 推文正文）。拖动时实时显示轨迹线与动作胶囊，松手前折成未定义路径即可取消 |
| `selection_ask.lua` | 启用 | Chrome 快问：右键 `↑→` 抓取选中文字（无选区则抓当前页 URL）发给 OpenCode 后台运行（模型默认 `auto` 跟随 OpenCode 界面最近选用的模型含推理档位，可在 `config.selectionAsk.model` 写死；工作目录固定在 `~/work/selection-ask` 独立项目），悬浮小窗流式显示答案（标题栏蓝色标签实时显示当前所用模型，正文字号默认 16px、可用 `config.selectionAsk.fontSize` 调整）；支持小窗底部输入框在同一 session 继续追问，`Esc` 关闭，也支持 `hammerspoon://selectionask?text=...` 触发（host 会被系统转成小写） |
| `gemini_ask.lua` | 启用 | Chrome 问 Gemini APP：右键 `↑←` 抓取选中文字（无选区则抓当前页 URL），遇到 X（Twitter）推文链接时先本地调 `api.fxtwitter.com` 拉取推文正文（含 X Article 长文与引用推文）绕过登录墙，随后通过 `selectMenuItem` 调 `File → Open Mini Chat` 呼出迷你浮窗 + `File → New Chat` 开新对话并自动粘贴回车发送（带前台应用校验防串台）；剪贴板事后自动还原。支持 `hammerspoon://geminiask?text=...` 或 `?url=...` 触发 |
| `mouse_voice.lua` | 启用 | 左键长按语音：在可编辑文本处按住左键 0.3s → HID 按住 Fn 键开始语音，松开左键松开 Fn 结束、文字上屏；非文本区/拖拽/微信内不触发(与 keypad 屏幕按键并存)；Fn 按住语义无盲切换翻转问题，松手即结束（右键删选区已迁入 `right_gestures.lua`） |
| `keypad.lua` | 启用 | 菜单栏虚拟按键面板,**常驻屏幕**(点菜单栏图标展开/收起,点别处不消失;按住顶部拖动条可拖动)。含 豆包语音 / 退格 / 回车:退格/回车点击即向当前应用合成按键;豆包语音键**点一下开始、再点一下结束**(经 HID 层 `bin/hidtap` 合成,会话层豆包不认) |
| `announcer.lua` | 启用 | 整点/半点花样语音报时（8:00–21:00）：优先播放 `.99` 每日生成的 `edge-tts` 多音色 MP3 与台词/微动作（`/Volumes/zjl/work/announcer-daily/today.json`），未挂载时自动回退本地多时段文案池 + 多音色 `say`；全屏倒计时遮罩按早中晚换色，前 3 秒防误触 `Esc` |
| `shortcuts.lua` | 启用 | `F1` 区域截屏并复制到剪贴板 |
| `app_input.lua` | 注释 | 按应用自动切换输入法（当前停用，不自动管理输入法） |
| `doubao_voice.lua` | 注释 | ~~豆包语音结束自动切 ABC~~（已停用：豆包自身会在语音结束后切回原输入法，无需 `bin/doubao_voice_watch` 监控） |
| `audio_switcher.lua` | 启用 | 监听投影仪（JMGO）连接状态，自动切换音频输出到外置功放 / 显示器 |
| `clipboard_manager.lua` | 注释 | 双击 Command 将剪贴板内容（文本/图片）发送到 Telegram，支持长文本自动分块 |
| `window_logger.lua` | 注释 | 记录当前应用与窗口标题停留时长，写入 Obsidian 每日笔记 |
| `logger.lua` | 依赖 | 日志写入 Obsidian 每日笔记的底层工具（供 window_logger / test 使用） |
| `audio_router.lua` | 注释 | 按屏幕/电源状态路由音频输出（旧版，被 audio_switcher 取代） |
| `finder_plus.lua` | 未启用 | Finder 增强：回车打开文件，Shift+回车重命名 |
| `utils.lua` | 启用 | 配置自动重载 |
| `config.lua` | 配置 | 快捷键、Telegram bot token、Obsidian 路径等（含敏感信息时注意不要提交） |
| `test.lua` | 调试 | 开发调试用，勿启用 |

启用/禁用模块：编辑 `init.lua`，取消对应行的注释即可。

## 选中快问（selection_ask）

在 Chrome 里按住右键画 **上 → 右**（胶囊变绿显示「↑→ 问 OpenCode」）松开 → 鼠标附近弹出深色小窗，流式显示 OpenCode 的回答。

- **记录归档位置**：快问后台运行的工作目录固定为 `~/work/selection-ask`（可在 `config.selectionAsk.workDir` 改），因此所有快问会话在 OpenCode 左侧统一归到 `selection-ask` 独立项目下，不混进 `.hammerspoon`；会话标题由 OpenCode 按问题内容自动生成，不再统一叫「选中快问」。

- **有选区问选区**：选中文字时把选中的文字发去解答。
- **无选区问当前页面**：页面上没有选中文字时，自动通过 `Cmd+L` → `Cmd+C` → `Esc` 读取当前地址栏 URL 并退出地址栏焦点，把「阅读并总结当前网页」的请求发给 OpenCode（卡片标签显示「当前页面」）。

- **追问**：小窗底部输入框打字回车（未聚焦时点一下会强制聚焦，不抢跑输入到别的应用），带着上一次返回的 `sessionID` 继续同一轮对话；也支持在输入框里**长按左键用豆包语音输入**（松手结束，文字直接上屏到输入框，回车发送）；点「新话题」或 `hammerspoon://selectionask?followup=...` 也可调用。
- **关闭**：按 `Esc` 或右上角 `✕`；首次弹出后焦点会还给 Chrome，不打扰继续看网页，需要打字时再点小窗输入框。
- **剪贴板**：通过短暂 `Cmd+C` 读取选区，读到后 0.1s 恢复原有文本剪贴板；右键手势事件被拦截不发给 Chrome，不会取消网页选区。
- **为什么小窗里长按左键也能触发豆包语音（2026-12-31）**：有两个叠加障碍：①小窗为避免首次点击串台，接管并吞掉了输入框的 `leftMouseDown`，排在后面的 `mouse_voice` eventtap 收不到按下、无法开始 300ms 长按计时；②`hs.webview`（WKWebView）不向系统暴露内部 `<input>` 的 `AXTextField` 角色（实测 `AXManualAccessibility`/`AXEnhancedUserInterface` 开启后角色链仍为空），`mouse_voice` 的 `inEditableText` 检查过不了。解法：输入框**未聚焦时**才接管点击强制聚焦，**已聚焦后**原样放行 down/up/drag（顺带恢复框内拖拽选词）；`selection_ask` 提供 `isInputArea(point)` 按底部输入框几何区域精确判定（排除右侧发送按钮），`mouse_voice.inEditableText` 优先查它。实测长按弹出豆包声波条、松开正常结束上屏。
- **设计缘由**：选中内容发去问 OpenCode 时切窗口很打断心流；用 `hs.task` 直接跑 `/Applications/OpenCode.app/Contents/Resources/opencode-cli run --format json`（不带 `-m` 即沿用 `opencode.jsonc` 的默认模型），不走 GUI 抢焦点，约 3 秒出结果。小窗用无边框 `hs.webview` + `hs.urlevent`（绑定 `selectionAsk`）方便脚本测试与外部调用。手势挂在当前生效的 `right_gestures.lua`（旧 `chrome_gestures.lua` 已停用合并）。

## 问 Gemini APP（gemini_ask）

在 Chrome 里按住右键画 **上 → 左**（胶囊变绿显示「↑← 问 Gemini」）松开 → 自动激活 Gemini APP、开新对话、粘贴并直接回车发送。

- **重点解决 X（Twitter）读不到链接的问题**：Gemini 云端抓不到 X 的登录墙内容；当当前地址栏（或选中的文本）是 `x.com` / `twitter.com` 推文链接时，模块先在本地异步调用 `api.fxtwitter.com` 拉取推文作者、正文、X Article 长文及引用推文，拼成纯文本后再贴给 Gemini APP。
- **唤起方式**：默认 `mode = "minichat"`，直接调用原生菜单 `File → Open Mini Chat` + `File → New Chat`（`⌘⇧O`）打开迷你浮窗并开新对话（比模拟 `Option+Space` 稳，且粘贴前强制校验前台必须是 Gemini，防止串台到 Chrome）；如需改切主窗口可在 `config.geminiAsk.mode` 改为 `"main"`。

## 豆包语音监控编译

> 已停用：`init.lua` 中不再加载 `doubao_voice.lua`，无需 `doubao_voice_watch`。以下为历史说明。

`bin/` 下只提交 Swift 源码，二进制需本地编译一次：

```bash
swiftc -O -o bin/doubao_voice_watch bin/doubao_voice_watch.swift
```

## 鼠标长按语音（mouse_voice）

> 与 `keypad` 屏幕按键并存（keypad 点击切换、这里长按说话）。

在可编辑文本处按住左键 0.3 秒（不用动键盘）即可开始豆包语音输入，松开左键结束。非文本区长按不触发。

### 设计缘由

- **需求来源**：主要在 OpenCode 里说话输入、基本不用键盘；微信输入法“在输入框内按住鼠标左键说话、松开结束”的体验很好，故在豆包上复刻同一手势。
- **为什么只能黑盒调用豆包语音**：本地 ASR 模型（`asr_model.model`，约 442MB，FLUTE 容器）没有可调用的独立运行时——引擎编译在豆包主程序内且符号剥离、无导出符号、载荷混淆、无本机 API，只能通过其“免按模式”语音快捷键通道开关语音。
- **为什么走 HID 层点按**：实测会话层合成（Hammerspoon eventtap、Fn flagsChanged 合成等）豆包不识别，必须用 `bin/hidtap` 以 `CGEventPost(kCGHIDEventTap)` 发键；合成鼠标事件同样无法触发本模块，验证需真实物理操作。Fn 键早前只在会话层合成试过并失败，HID 层实际一直没测过（2026-12-23 当天补测成立，见下）。
- **为什么现在重新启用、且只在输入框触发**：2026-10-09 引入时因 Electron 版 OpenCode 等应用 AX 文本识别不可靠而关掉文本框门槛（任意处长按即触发），2026-10-25 整体改用 keypad 点击切换而停用；现 OpenCode 已是原生 Rust 版（单二进制、AppKit、无 Electron Framework），实测 AX 可靠，故恢复启用并重新打开门槛，非文本区长按不误触。
- **为什么自动开启 `AXManualAccessibility`（2026-12-29）**：Electron/Chromium 应用（如 Antigravity）在 macOS 上默认懒加载无障碍树，刚启动时 `AXManualAccessibility` 未注册或为 `false`，DOM 内的 `AXTextArea` 不会暴露给系统，导致长按被误判为“光标下不是可编辑文本”。模块在应用启动后延迟补检（1.5s / 4s）、激活时检查，并在 `leftMouseDown` 瞬间异步唤醒（抢在 300ms 长按判定前让 Chromium 建好 AX 树），确保刚打开后的第一次长按就能命中；原生应用返回 `nil` 自动跳过。
- **阈值 300ms 的取舍**：非文本区已被门槛拦截，`holdMs` 只需区分输入框内“放光标单击”与“长按说话”；500ms 迟滞明显，故降为 300ms，若慢点击误触发可在 config 里回调 400~500ms。
- **为什么关掉触发提示**：`hs.alert` 在点按发出的瞬间显示，比豆包语音浮窗早约 0.5s，会误导提前开口、丢掉首字；故不显示任何我方提示，以浮窗出现时刻为准。
- **为什么有右键删选区（已于 2026-12-30 迁出）**：早期因听写错字修改不便，在焦点可编辑元素有部分选区时用单击右键直接删除选区。后为方便右手单手操作，改为将单击右键完整还给系统菜单，删除/复制/粘贴/回车统一交给 `right_gestures.lua` 的四向轻滑手势实现，不再依赖 AX 选区判定。
- **为什么点按要串行排队、结束要做确认重试（2026-12-23）**：免按模式是盲切换（点按开、再点按关、无回执）。原实现每次点按都新起一个 `hidtap` 进程，进程要睡 0.12s 才发 up——短句松手时后来启动的进程可能与先前的 down/up 在 HID 层交错，把"开→关"变成"关→开"，之后每次开关全部反向；且结束点按若被豆包吞掉毫无感知，语音窗就一直挂着、文字不上屏（最长挂到 `maxHoldMs` 兜底，还可能连累前台浏览器）。故改为：①所有点按入队串行、同一时刻只有一个 `hidtap` 在跑；②复用已有的 `doubao_voice_watch` 监控做状态源（`modules/doubao_voice.lua`，已去掉旧的"结束切 ABC"、只读维护浮窗窗号集合；监控进程每次窗口集合变化都打一行 `SET` 上报，Lua 侧取窗号签名）。结束确认的关键判据是**窗号有没有变**而非"窗还在不在"：实测（2026-12-23 窗口级日志）豆包松手结束是三段式——关录音窗 → 开新窗号的"正在优化"处理窗（约 2s）→ 关窗，所以点按生效后窗号必变/变空；反之点按被吞时录音窗号原封不动。故松手后 4/7/10.5s 检查：窗号集合与松手时完全一致且非空才补发点按、最多 3 次，处理期（约 2s）内绝不补发（初版按 1.2s+空/非空判定会误点进处理窗、把语音重新打开，已改为此判据）。顺带：窗号签名还使判定对尺寸变化（118↔116px）免疫。③监听 `tapDisabledByTimeout/UserInput` 自动重启用 eventtap，且状态卡在 `active` 时下一次 mouseDown 先结束语音再重新开始，避免丢了 mouseUp 后整模块锁死。
- **为什么改用 Fn 按住（取代上条的切换型点按方案）**：2026-12-23 用户提出 Fn 本就是"按住说话"键，与"按住鼠标说、松手结束"同构。补测证实：`hidtap 63 tap`（120ms 点按）在按住模式下豆包不理会（窗不出现），但 Fn down 保持期间语音窗在、Fn up 后立即消失，且两个独立短命进程分别发 down/up 也成立（down 进程退出后状态由事件流保持）。按住语义下键状态即语音状态，不再有盲切换翻转、点按丢失、处理期误点重开等一串问题；Fn up 幂等，丢一次还有超时强制松开 + 卡死自恢复兜底。代价：模块从此只支持按住型键（`config.mouseVoice.key = "fn"`，勿换 rightalt 等切换型键）；豆包侧无需改设置，Fn 内置语音键与右 Option 免按模式并存。上一条的串行队列+窗号确认逻辑随之删除，保留在 git 历史（`fb2b443`）可回滚；`doubao_voice` 监控保留供 `mv.status()` 只读查询。

- 不吞鼠标事件：普通点击、双击选词、拖拽选字完全不受影响；
- 只在可编辑文本处触发（文本框 AX 门槛已重新打开；当年 Electron 版 OpenCode 的 AX 不可靠，现原生版实测可靠）；
- 触发后位移超过 25px 视为拖拽，自动取消/结束；
- 选中错字后单击右键：直接删除选区（不弹菜单），无选区或全选时（如浏览器地址栏全选 URL 想复制）放行系统菜单；
- 用豆包内置 Fn 按住说话（无需在豆包里另设快捷键或开免按模式），`config.mouseVoice.key = "fn"` 勿改；
- 合成走 HID 层（`bin/hidtap <code> down|up`，`CGEventPost kCGHIDEventTap`），会话层合成（eventtap / System Events）豆包不识别；Fn 的 120ms 点按豆包不理会，必须 down/up 分开发（按住期间窗在、up 后窗消）；
- 默认在微信里不触发（避免和微信自带的按住说话打架），可在 `config.mouseVoice.excludedApps` 调整。

`modules/config.lua` 里的可调项：

```lua
M.mouseVoice = {
    enabled = true,
    key = "fn",           -- 豆包内置 Fn 按住说话键（勿换切换型键）
    holdMs = 300,
    moveCancelPx = 25,
    requireEditableElement = true, -- true 则只在可编辑文本框里触发
    feedback = false,
    debug = false,
    excludedApps = { "com.tencent.xinWeChat" },
}
```

构建 HID 压键小工具（已提交二进制，改源码后重编）：

```bash
swiftc -O -o bin/hidtap bin/hidtap.swift
```

调试（Hammerspoon 控制台里执行）：

```lua
local mv = require("modules.mouse_voice")
mv.test(2)     -- 不碰鼠标，HID 按下 Fn（隔 2 秒）再松开，验证豆包会不会出语音悬浮条
mv.inspect()   -- 把鼠标放到输入框上执行，看 AX 文本框/选区识别状态（触发门槛判定依据）
mv.status()    -- 当前状态 / 监控进程 / 豆包语音是否开启
```

## 鼠标手势实现要点

macOS 的右键菜单在 **mouseDown 时弹出**，因此手势模块在按下时即拦截事件阻止菜单，抬手后判断纵向位移：

- 位移 > 50px：执行手势（上滑 = 切换 Keyboard Viewer，下滑 = 合成 Return 按键）
- 位移不足：合成一对右键事件，正常弹出上下文菜单

### 上滑为什么不是直接按键

macOS 26 已经移除了 `KeyboardViewer.app`，`open -b com.apple.KeyboardViewer` 会失败；键盘显示程序现在是 `TextInputMenuAgent` 提供的一个窗口，只能通过输入法菜单里那个状态项（菜单栏上的 ABC / 拼音）中的 `Show / Hide Keyboard Viewer` 切换。所以上滑用 `hs.axuielement` 找到该状态项并按下，再点菜单项：

- 打开菜单用的是 `AXPress`，AX 等菜单真正显示出来大约要 1.5s，手势到生效会有这点延迟；
- 改用合成鼠标点击可以快到 0.2s，但鼠标指针会被移到菜单栏（`setAbsolutePosition` 也拉不回来），所以没有采用。

前提条件：系统设置里打开 **输入法菜单显示在菜单栏**（否则没有 `TextInputMenuAgent` 状态项），并且 Hammerspoon 有辅助功能权限。找不到时手势会在屏幕上提示“没找到输入法菜单里的 Keyboard Viewer”。
