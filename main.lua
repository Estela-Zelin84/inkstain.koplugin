--[[--
KOReader 墨痕壁纸。

本插件根据 KOReader 内置阅读统计数据库生成“墨痕账单”风格休眠壁纸。
输出格式为 PNG，使用 KOReader 自己的文字渲染组件绘制，避免 SVG 文本不显示。
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local FontList = require("fontlist")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")
local T = ffiutil.template

-- 懒加载模块：仅在首次使用时 require，减少启动开销
local Updater -- 延迟到首次 OTA 操作时加载
local i18n    -- 延迟到首次生成壁纸时加载
local ConfirmBox
local InfoMessage
local Font
local TextWidget
local PathChooser
local Event
local NetworkMgr
local util
local StatsScreen

local PLUGIN_VERSION = "4.0.0"

local Screen = Device.screen
local PLUGIN_FONT_NAME = "huiwen_ming.otf"
-- 当前渲染使用的字体（在 buildPng 时从 settings 同步）

local DEFAULT_SETTINGS = {
    days = 7,
    top_n = 5,
    min_minutes = 1,
    title = "墨痕账单",
    auto_set_screensaver = true,
    auto_refresh_on_suspend = true,
    refresh_interval = 10 * 60,
    menu_scope = "home",
    data_source = "koreader",
    font_name = "",  -- 空字符串表示使用内置字体
    progress_mode = "total",  -- "total" 总进度 / "period" 本期进度
    wallpaper_lang = "zh",  -- "zh" 中文 / "en" 英文
    show_stains = false,  -- 墨水污渍效果（默认关闭，防止低性能设备卡顿）
    bg_mode = "white",  -- "white" 白底 / "image" 自定义图片
    bg_image_path = "",  -- 自定义背景图片路径
    chart_mode = "line",  -- "line" 折线图 / "heatmap" 热力图（最近半年）
    brand_text = "墨痕",  -- 锁屏壁纸与统计界面的品牌字样（可自定义，如书斋名）
    wallpaper_save_path = "",            -- 自定义壁纸保存目录（空=不额外保存；安卓上可设为共享目录如 Pictures，便于手动设为系统壁纸）
    wallpaper_save_only_custom = false,  -- true 时 KOReader 原生屏保也改用自定义路径文件（否则额外存一份，原生屏保保留）
}

--- 热力图显示的周数（最近 N 周，26 周 = 半年，格子大小与铺满宽度的最佳平衡）
local HEATMAP_WEEKS = 26

local SCREENSAVER_SETTING_KEYS = {
    "screensaver_type",
    "screensaver_dir",
    "screensaver_document_cover",
    "screensaver_img_background",
    "screensaver_msg_background",
    "screensaver_stretch_images",
    "screensaver_stretch_limit_percentage",
    "screensaver_rotate_auto_for_best_fit",
    "screensaver_show_message",
    "screensaver_message",
    "screensaver_message_container",
    "screensaver_message_vertical_position",
    "screensaver_message_alpha",
    "screensaver_delay",
    "screensaver_show_exit_message",
    "screensaver_hide_cover_in_filemanager",
    "screensaver_exclude_finished_books",
    "screensaver_exclude_on_hold_books",
    "screensaver_cycle_images_alphabetically",
}

local InkStain = WidgetContainer:extend{
    name = "inkstain",
    is_doc_only = false,
    settings_key = "inkstain_wallpaper",
    last_refresh_ts = 0,
    api_version = 2,
}


local function copyDefaults(settings)
    settings = settings or {}
    for key, value in pairs(DEFAULT_SETTINGS) do
        if settings[key] == nil then
            settings[key] = value
        end
    end
    return settings
end

local function truncate(value, limit)
    value = tostring(value or "")
    limit = limit or 18
    if not util then util = require("util") end
    local ok, chars = pcall(util.splitToChars, value)
    if not ok or type(chars) ~= "table" then
        if #value > limit * 3 then
            return value:sub(1, limit * 3) .. "…"
        end
        return value
    end
    if #chars <= limit then
        return value
    end
    local out = {}
    for i = 1, limit do
        out[i] = chars[i]
    end
    out[#out + 1] = "…"
    return table.concat(out)
end

local function formatDuration(seconds, T)
    seconds = tonumber(seconds) or 0
    local minutes = math.floor(seconds / 60 + 0.5)
    local hours = math.floor(minutes / 60)
    local mins = minutes - hours * 60
    if mins >= 60 then
        hours = hours + 1
        mins = mins - 60
    end
    if not T then
        -- 回退：无翻译函数时使用简写格式
        if hours > 0 then
            return string.format("%dh%dm", hours, mins)
        end
        return string.format("%dm", mins)
    end
    if hours > 0 then
        return string.format("%d%s%d%s", hours, T("hr"), mins, T("min"))
    end
    return string.format("%d%s", mins, T("min"))
end

local function dayStart(ts)
    local t = os.date("*t", ts or os.time())
    t.hour, t.min, t.sec = 0, 0, 0
    return os.time(t)
end

local function dateKey(ts)
    return os.date("%Y-%m-%d", ts)
end

local function shortDate(ts)
    return os.date("%m-%d", ts)
end

local function ensureDir(path)
    if lfs.attributes(path, "mode") == "directory" then return true end
    if not util then util = require("util") end
    if util.makePath then
        return util.makePath(path)
    end

    local current = ""
    for part in string.gmatch(path, "[^/]+") do
        current = current .. "/" .. part
        if lfs.attributes(current, "mode") ~= "directory" then
            local ok = lfs.mkdir(current)
            if not ok then return false end
        end
    end
    return true
end

local function cleanupImageFilesInDir(path, keep_path)
    if lfs.attributes(path, "mode") ~= "directory" then
        return
    end
    for entry in lfs.dir(path) do
        if entry ~= "." and entry ~= ".." then
            local fullpath = path .. "/" .. entry
            local mode = lfs.attributes(fullpath, "mode")
            local lower = entry:lower()
            if mode == "file" and (
                lower:match("%.png$")
                or lower:match("%.jpg$")
                or lower:match("%.jpeg$")
                or lower:match("%.svg$")
                or lower:match("%.webp$")
            ) and fullpath ~= keep_path then
                os.remove(fullpath)
            end
        end
    end
end

function InkStain:init()
    self.settings = copyDefaults(G_reader_settings:readSetting(self.settings_key, {}))
    -- 3.9.7：彻底移除已废弃的“低内存模式”。旧版本可能在设置里残留
    -- low_memory_mode = true，导致渲染逻辑仍被触发。这里一次性清理该残留键。
    if self.settings.low_memory_mode ~= nil then
        self.settings.low_memory_mode = nil
        G_reader_settings:saveSetting(self.settings_key, self.settings)
        if G_reader_settings.flush then G_reader_settings:flush() end
    end
    self.output_dir = DataStorage:getDataDir() .. "/screensaver/inkstain_png"
    self.output_file = self.output_dir .. "/inkstain_wallpaper.png"
    self.legacy_output_dir = DataStorage:getDataDir() .. "/screensaver/inkstain"
    self.db_location = DataStorage:getSettingsDir() .. "/statistics.sqlite3"
    -- 字体复制：仅在目标文件不存在时执行（首次安装）
    -- 分块复制（每块 64KB），避免一次性读取 24MB 字体文件导致低内存设备 OOM
    -- 3.8.2 优化：存在性检查保持同步（仅两次 stat，极轻），实际复制延迟到首帧执行，
    -- 避免首次安装时 24MB 字体复制阻塞 KOReader 启动。字体就位前若需渲染，
    -- buildPng 会回退到内置字体，不影响功能。
    local font_src = (self.path or "") .. "/assets/" .. PLUGIN_FONT_NAME
    local font_dest = FontList.fontdir .. "/" .. PLUGIN_FONT_NAME
    if lfs.attributes(font_src, "mode") == "file" and not lfs.attributes(font_dest, "mode") then
        UIManager:nextTick(function()
        local CHUNK_SIZE = 64 * 1024  -- 64KB
        local src_f = io.open(font_src, "rb")
        if src_f then
            local dest_f = io.open(font_dest, "wb")
            if dest_f then
                while true do
                    local chunk = src_f:read(CHUNK_SIZE)
                    if not chunk then break end
                    dest_f:write(chunk)
                end
                dest_f:close()
                logger.info("墨痕壁纸：已复制字体到", font_dest)
            else
                logger.warn("墨痕壁纸：字体目标文件无法写入", font_dest)
            end
            src_f:close()
        end
        end)
    end
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    _G.InkStainWallpaper = self

    -- 注册导航栏入口（simpleui QA / zenos Dispatcher）
    -- 3.8.2 优化：延迟到首帧执行，缩短 init 同步耗时，加速 KOReader 启动。
    -- 首帧前用户无法交互，延后注册不影响可用性。
    UIManager:nextTick(function()
        self:_registerNavigationEntries()
    end)

    -- OTA：延迟到首次菜单访问时初始化，避免启动时加载 updater.lua（含 SHA-256 等重模块）
    self._updater_initialized = false
    self._auto_update_check_running = false
    self._auto_update_check_task = nil
    -- 从设置中恢复上次刷新时间戳，避免重启后首次休眠强制生成
    self.last_refresh_ts = tonumber(self.settings.last_refresh_ts) or 0
    -- 省电相关状态（见 _schedulePeriodicRefresh / generate）
    self._wallpaper_dirty = true          -- 首次启动强制至少生成一次，确保壁纸存在
    self._wallpaper_generated_once = false
    self._last_db_mtime = nil             -- 尚未记录数据库修改时间指纹
    -- 周期刷新定时器：唤醒时按 refresh_interval 静默刷新壁纸
    -- 替代原休眠前生成模式，彻底解决休眠/唤醒卡顿
    self._periodic_timer_running = false
    self._periodic_refresh_generation = 0
    self:_schedulePeriodicRefresh()
    -- 3.5.8：移除 init 中的 _scheduleAutoUpdateCheck 调用。
    -- 启动后立即调度 OTA 检查会导致 ssl.https/json/sha256 等重模块在
    -- UI 尚未稳定时加载，造成启动卡顿。OTA 检查改为仅在用户主动操作时触发。

    -- 3.9.3：Hook Screensaver.setup，确保屏保准备前设置正确。
    -- Kindle 的休眠流程是先 setup+show 再广播 Suspend 事件，
    -- 因此 onSuspend 中修复设置已经来不及。必须在 setup 之前就确保
    -- screensaver_type 指向 InkStain 的 document_cover，否则用户安装的
    -- 其他屏保补丁（如 book-receipt、dual-state）会临时覆盖设置，
    -- 导致 InkStain 壁纸闪一下就被替换。
    self:_hookScreensaverSetup()
end

--- Hook Screensaver.setup 以在屏保准备前强制确保 InkStain 设置
--  Kindle 休眠顺序：intoScreenSaver → Screensaver:setup()+show() → beforeSuspend → Suspend 事件
--  onSuspend 在屏保已经画完后才执行，修复设置来不及。
--  此 hook 在 setup 最前面拦截，确保 auto_set_screensaver 启用时
--  screensaver_type 始终为 document_cover 且指向 InkStain 输出文件。
function InkStain:_hookScreensaverSetup()
    if self._screensaver_hooked then return end
    local ok, Screensaver = pcall(require, "ui/screensaver")
    if not ok or not Screensaver or type(Screensaver.setup) ~= "function" then
        logger.warn("[InkStain] Screensaver.setup hook 失败：无法加载 ui/screensaver")
        return
    end
    self._screensaver_hooked = true
    local orig_setup = Screensaver.setup
    Screensaver.setup = function(ss_self, event, event_message)
        -- 仅在 InkStain 自动接管屏保时才强制设置
        local inst = _G.InkStainWallpaper
        if inst and inst.settings and inst.settings.auto_set_screensaver then
            if inst:shouldApplyInCurrentContext() then
                local target = inst.output_file
                local custom = inst:customOutputFile()
                if inst.settings.wallpaper_save_only_custom and custom then
                    target = custom
                end
                -- 强制确保 screensaver_type 和 document_cover 指向 InkStain
                local current_type = G_reader_settings:readSetting("screensaver_type")
                local current_cover = G_reader_settings:readSetting("screensaver_document_cover") or ""
                if current_type ~= "document_cover" or current_cover ~= target then
                    logger.info("[InkStain] 屏保设置被外部修改（type=", tostring(current_type),
                        "），hook 中强制恢复为 document_cover")
                    G_reader_settings:saveSetting("screensaver_type", "document_cover")
                    G_reader_settings:saveSetting("screensaver_document_cover", target)
                    G_reader_settings:makeTrue("screensaver_stretch_images")
                    G_reader_settings:makeFalse("screensaver_show_message")
                    G_reader_settings:saveSetting("screensaver_img_background", "white")
                end
            end
        end
        -- 注：此处刻意不 flush。锁屏关键路径做同步落盘会拖慢锁屏；
        -- KOReader 在 beforeSuspend 已统一 flush，且 Screensaver:setup
        -- 紧接着读取的是内存中的设置，本 suspend 用新设置不受影响。
        return orig_setup(ss_self, event, event_message)
    end
    logger.info("[InkStain] 已 hook Screensaver.setup，确保屏保前设置正确")
end

function InkStain:saveSettings()
    -- 任意设置变更都可能影响到壁纸内容，标记下次周期刷新需要重新生成
    -- （周期刷新会据此跳过“数据未变”的无谓重绘，见 _schedulePeriodicRefresh）
    self._wallpaper_dirty = true
    G_reader_settings:saveSetting(self.settings_key, self.settings)
    if G_reader_settings.flush then
        G_reader_settings:flush()
    end
end

--- 检测觅阅（Miuread）是否在后台活跃（伪锁屏/下载继续/阅读器终结器等）
--  当 Miuread 后台任务运行时，应避免触发壁纸生成，防止资源竞争导致
--  休眠/唤醒卡顿、下载变慢等问题。
function InkStain:_isMiureadBackgroundActive()
    -- 优先检查 Miuread 的伪锁屏/后台电源管理状态
    local ok_pl, pl = pcall(require, "miuread.pseudo_lockscreen")
    if ok_pl and pl and type(pl.active) == "function" then
        local ok_active, active = pcall(pl.active, pl)
        if ok_active and active == true then return true end
    end
    -- 兼容旧版：检查 background_power controller
    local ok_bp, bp = pcall(require, "miuread.background_power.controller")
    if ok_bp and bp and type(bp.active) == "function" then
        local ok_active, active = pcall(bp.active, bp)
        if ok_active and active == true then return true end
    end
    -- 检查 suspend_work_lease 是否有租约持有
    local ok_sl, sl = pcall(require, "miuread.suspend_work_lease")
    if ok_sl and sl and type(sl.active) == "function" then
        local ok_active, active = pcall(sl.active, sl)
        if ok_active and active == true then return true end
    end
    return false
end

--- 周期性静默刷新壁纸（设备唤醒时按 refresh_interval 执行）
--  替代原休眠前生成模式，避免休眠/唤醒时的卡顿感
function InkStain:_stopPeriodicRefresh()
    self._periodic_refresh_generation = (tonumber(self._periodic_refresh_generation) or 0) + 1
    self._periodic_timer_running = false
end

function InkStain:_schedulePeriodicRefresh()
    if self._periodic_timer_running then return end
    if not self.settings.auto_refresh_on_suspend then return end
    if not self.settings.auto_set_screensaver then return end
    local interval = self.settings.refresh_interval or 600
    local generation = tonumber(self._periodic_refresh_generation) or 0
    self._periodic_timer_running = true
    UIManager:scheduleIn(interval, function()
        if generation ~= (tonumber(self._periodic_refresh_generation) or 0) then return end
        self._periodic_timer_running = false
        if not self.settings.auto_refresh_on_suspend then return end
        if not self.settings.auto_set_screensaver then return end
        if not self:shouldApplyInCurrentContext() then
            self:_schedulePeriodicRefresh()
            return
        end
        -- 觅阅后台活跃时跳过：避免与下载/同步等后台任务竞争 CPU/IO，
        -- 防止休眠响应慢、唤醒卡顿等问题。等觅阅后台任务结束后再生成。
        if self:_isMiureadBackgroundActive() then
            self:_schedulePeriodicRefresh()
            return
        end
        -- 省电：数据未变则跳过本次重绘。判断依据：
        --   1) 无设置变更（_wallpaper_dirty）；2) 已生成过至少一次；3) 阅读数据库修改时间未变。
        -- 空闲（无新阅读）时整次“读库+全屏渲染+写PNG”都省掉，近乎零耗电。
        -- 注：微信读书/觅阅云端数据源不经过本地数据库，此处按“无变更”处理，
        -- 由设置变更（dirty）或关闭文档时触发刷新，避免周期性访问云端耗电。
        if not self._wallpaper_dirty and self._wallpaper_generated_once then
            local cur_mtime = (lfs.attributes(self.db_location, "modification")) or -1
            if cur_mtime == (self._last_db_mtime or -1) then
                self:_schedulePeriodicRefresh()
                return
            end
        end
        local now = os.time()
        if now - (self.last_refresh_ts or 0) < interval then
            self:_schedulePeriodicRefresh()
            return
        end
        -- 3.5.8：用 nextTick 延迟生成，避免阻塞 UI 线程
        UIManager:nextTick(function()
            if generation ~= (tonumber(self._periodic_refresh_generation) or 0) then return end
            -- 再次检查觅阅后台状态，防止 nextTick 排队期间状态变化
            if self:_isMiureadBackgroundActive() then return end
            self:generate(true)
        end)
        self:_schedulePeriodicRefresh()
    end)
end

--- 设备唤醒时重新调度周期刷新。
function InkStain:onResume()
    -- 3.9.7：唤醒重绘由 "full" 改为 "ui" 波形（替代 3.9.6 的 GU 全屏闪白）。
    -- 背景：墨水屏从深度休眠唤醒后，屏保（壁纸）像素可能未正确刷新、停留在
    -- 壁纸界面，需要一次重绘把不透明的阅读 UI 画回来。但 "full" 是全屏闪白
    -- （GU），是唤醒可见耗时的主要来源（约 0.5–1s 闪白）。"ui" 波形同样能把
    -- 阅读 UI 覆盖回屏幕、清除壁纸残影，但无全屏闪白、刷新更快，唤醒更跟手。
    -- 如个别固件上出现残影，改回 "full" 即可。
    -- 觅阅伪锁屏活跃时由觅阅负责唤醒显示，跳过本次刷新避免竞争。
    if self.settings.auto_set_screensaver and self:shouldApplyInCurrentContext()
       and not self:_isMiureadBackgroundActive() then
        UIManager:setDirty(nil, "ui")
    end
    -- 唤醒后延迟 5 秒再启动周期刷新，避免与系统/其他插件的唤醒恢复逻辑
    -- （如 WiFi 重连、觅阅下载恢复等）竞争资源，造成唤醒后卡顿。
    UIManager:scheduleIn(5, function()
        self:_schedulePeriodicRefresh()
    end)
    -- 3.5.8：移除 onResume 中的 _scheduleAutoUpdateCheck 调用。
    -- 唤醒后立即调度 OTA 检查会加载重模块，造成唤醒后卡顿。
end

--- 懒加载 OTA 模块：首次调用时 require pluginota.updater 并执行 startup() 确认
--  全程 pcall 保护，任何加载失败都不会导致闪退，只会禁用 OTA 功能
--  使用 socket+ssl 内置库做 HTTPS，避免 os.execute("curl") fork 子进程导致低内存设备 OOM 闪退
--- 懒加载 OTA 模块：首次调用时 require pluginota.updater 并执行 startup() 确认
--  全程 pcall 保护，任何加载失败都不会导致闪退，只会禁用 OTA 功能
--  使用框架内置 curl 下载，不加载 ssl.https 原生库（避免原生库加载导致进程崩溃）
function InkStain:_ensureUpdater()
    if self._updater_initialized then return self.ota end
    self._updater_initialized = true -- 标记为已尝试，避免反复重试

    -- 第一步：加载 OTA 配置
    local ok_config, OtaConfig = pcall(require, "ota_config")
    if not ok_config or type(OtaConfig) ~= "table" then
        logger.warn("[InkStain] OTA config load failed:", OtaConfig)
        self._ota_error = _("更新配置加载失败。")
        return nil
    end

    -- 第二步：加载 pluginota.updater（框架内置 json/sha256，使用 curl 下载）
    local ok_updater, Updater = pcall(require, "pluginota.updater")
    if not ok_updater or type(Updater) ~= "table" then
        logger.warn("[InkStain] OTA updater load failed:", Updater)
        self._ota_error = _("更新模块加载失败：") .. tostring(Updater or "未知错误")
        return nil
    end

    -- 第三步：构造 Updater 实例
    local ota, err = Updater:new{
        plugin_root = self.path,
        plugin_dir = OtaConfig.plugin_dir,
        plugin_id = OtaConfig.plugin_id,
        repo = OtaConfig.repo,
        channel = OtaConfig.channel,
        channel_tag = OtaConfig.channel_tag,
        github_mirrors = OtaConfig.github_mirrors,
        connect_timeout = 5,
        total_timeout = 15,
        download_timeout = 180,
    }
    if not ota then
        logger.warn("[InkStain] OTA initialization failed:", err)
        self._ota_error = _("更新初始化失败：") .. tostring(err or "未知错误")
        return nil
    end
    self.ota = ota
    self._ota_config = OtaConfig

    -- 第四步：跨重启 pending 状态确认（也做 pcall 保护）
    local ok_startup, update_state = pcall(function() return self.ota:startup() end)
    if not ok_startup then
        logger.warn("[InkStain] OTA startup check failed:", update_state)
        return self.ota -- startup 失败不影响 OTA 主体功能
    end
    if update_state == "updated" then
        if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
        UIManager:scheduleIn(1, function()
            UIManager:show(InfoMessage:new{
                text = _("更新完成，当前运行版本 ") .. PLUGIN_VERSION,
                timeout = 4,
            })
        end)
    elseif update_state == "mismatch" then
        if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
        UIManager:scheduleIn(1, function()
            UIManager:show(InfoMessage:new{
                text = _("更新文件已替换，但当前运行版本与目标版本不一致。\n\n请完整退出并重新启动 KOReader。"),
                timeout = 0,
            })
        end)
    end
    return self.ota
end

--- 获取或创建 Async worker 实例（子进程隔离，防止 OTA 崩溃影响主线程）
function InkStain:_getOtaAsync()
    if self._ota_async then return self._ota_async end
    local ok_async, Async = pcall(require, "async")
    if not ok_async or type(Async) ~= "table" then
        logger.warn("[InkStain] async module unavailable:", Async)
        return nil
    end
    local DataStorage = require("datastorage")
    local temp_dir = DataStorage:getDataDir() .. "/inkstain_ota"
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs and type(lfs.mkdir) == "function" then
        pcall(lfs.mkdir, temp_dir)
    end
    self._ota_async = Async:new(temp_dir, { poll_interval = 0.3 })
    return self._ota_async
end

--[[ ─────────── 模块化：统计读取 / 渲染绘制 延迟加载 ───────────
以下方法原为约 1800 行内联代码（readStats/buildPng 及全部绘制 helper）。
已拆分到 stats_reader.lua 与 renderer.lua，仅在首次真正需要时才 require，
从而让 KOReader 启动期跳过这部分解析，显著加快启动、降低启动内存。
薄包装保持 self:xxx() 调用形式与返回结构不变，对外 API 与行为完全一致。
]]--
local _stats_mod, _renderer_mod

--- 统计读取模块（懒加载单例）
function InkStain:_stats()
    if not _stats_mod then
        local ok, mod = pcall(function()
            return require("stats_reader").new{
                DEFAULT_SETTINGS = DEFAULT_SETTINGS,
                HEATMAP_WEEKS   = HEATMAP_WEEKS,
                dayStart        = dayStart,
                dateKey         = dateKey,
                shortDate       = shortDate,
            }
        end)
        if not ok then
            logger.warn("[InkStain] 统计模块加载失败，回退空实现:", mod)
            mod = {}
        end
        _stats_mod = mod
    end
    return _stats_mod
end

--- 渲染模块（懒加载单例）
function InkStain:_renderer()
    if not _renderer_mod then
        local ok, mod = pcall(function()
            return require("renderer").new{
                DEFAULT_SETTINGS        = DEFAULT_SETTINGS,
                HEATMAP_WEEKS           = HEATMAP_WEEKS,
                PLUGIN_FONT_NAME        = PLUGIN_FONT_NAME,
                truncate                = truncate,
                formatDuration          = formatDuration,
                ensureDir               = ensureDir,
                cleanupImageFilesInDir  = cleanupImageFilesInDir,
                stats_reader            = self:_stats(),
            }
        end)
        if not ok then
            logger.warn("[InkStain] 渲染模块加载失败:", mod)
            mod = {}
        end
        _renderer_mod = mod
    end
    return _renderer_mod
end

-- ── 统计读取薄包装 ──
function InkStain:getRange()            return self:_stats().getRange(self) end
function InkStain:readMiureadReadStats()      return self:_stats().readMiureadReadStats(self) end
function InkStain:readMiureadReadStatsYearly(a, b) return self:_stats().readMiureadReadStatsYearly(self, a, b) end
function InkStain:readMiureadProgress()       return self:_stats().readMiureadProgress(self) end
function InkStain:readStats(a, b, c)          return self:_stats().readStats(self, a, b, c) end

-- ── 渲染绘制薄包装 ──
function InkStain:buildPng(stats)            return self:_renderer().buildPng(self, stats) end
function InkStain:renderStatsScreen(bb)      return self:_renderer().renderStatsScreen(self, bb) end
function InkStain:customOutputFile()
    local p = self.settings.wallpaper_save_path
    if not p or p == "" then return nil end
    return p:gsub("/$", "") .. "/inkstain_wallpaper.png"
end

function InkStain:writeWallpaper(stats)
    if not ensureDir(self.output_dir) then
        return nil, _("无法创建壁纸输出目录。")
    end
    cleanupImageFilesInDir(self.output_dir, self.output_file)
    cleanupImageFilesInDir(self.legacy_output_dir)
    local bb = self:buildPng(stats)
    local ok = false
    if bb.writeToFile then
        local ok_call, ret = pcall(bb.writeToFile, bb, self.output_file, "png", nil, true)
        ok = ok_call and ret
    elseif bb.writePNG then
        local ok_call, ret = pcall(bb.writePNG, bb, self.output_file)
        ok = ok_call and ret
    end
    if not ok then
        if bb.free then bb:free() end
        return nil, _("写入 PNG 壁纸失败。")
    end
    -- 额外写入自定义保存路径（可选）：便于在安卓等平台手动设为系统锁屏/桌面壁纸。
    -- 仅覆盖同名文件，不清理用户目录，避免误删其原有文件。
    local custom = self:customOutputFile()
    if custom then
        local cdir = custom:match("^(.+)/[^/]+$")
        if cdir and ensureDir(cdir) then
            local ok_custom = pcall(function()
                if bb.writeToFile then
                    bb:writeToFile(custom, "png", nil, true)
                elseif bb.writePNG then
                    bb:writePNG(custom)
                end
            end)
            if not ok_custom then
                logger.warn("[InkStain] 自定义路径写入失败（已忽略）：", custom)
            end
        end
    end
    if bb.free then bb:free() end
    return self.output_file
end

function InkStain:isUsingInkStainScreensaver()
    local custom = self:customOutputFile()
    local screensaver_type = G_reader_settings:readSetting("screensaver_type")
    local screensaver_dir = G_reader_settings:readSetting("screensaver_dir") or ""
    local screensaver_document_cover = G_reader_settings:readSetting("screensaver_document_cover") or ""
    return screensaver_document_cover == self.output_file
        or (custom and screensaver_document_cover == custom)
        or screensaver_dir == self.output_dir
        or screensaver_dir:find("/inkstain", 1, true) ~= nil
        or (screensaver_type == "document_cover" and screensaver_document_cover:find("/inkstain", 1, true) ~= nil)
end

function InkStain:backupScreensaverSettings()
    if self.settings.previous_screensaver and self.settings.previous_screensaver.version == 2 then
        return
    end
    local values = {}
    for _, key in ipairs(SCREENSAVER_SETTING_KEYS) do
        local has_key = true
        if G_reader_settings.has then
            has_key = G_reader_settings:has(key)
        end
        values[key] = {
            has = has_key,
            value = G_reader_settings:readSetting(key),
        }
    end
    self.settings.previous_screensaver = {
        version = 2,
        values = values,
    }
    self:saveSettings()
end

function InkStain:applyScreensaverSettings(flush)
    -- flush 默认 true：正常生成壁纸时（generate，设备清醒）需持久化设置；
    -- 锁屏热路径（onSuspend）传 false，避免休眠设置同步落盘拖慢锁屏——
    -- KOReader 在 beforeSuspend 已统一 flush，且 Screensaver:setup 读取内存设置。
    -- “仅自定义路径”模式下，KOReader 原生屏保也指向自定义保存文件
    local target = self.output_file
    local custom = self:customOutputFile()
    if self.settings.wallpaper_save_only_custom and custom then
        target = custom
    end
    if not self:isUsingInkStainScreensaver() then
        self:backupScreensaverSettings()
    end
    G_reader_settings:saveSetting("screensaver_type", "document_cover")
    G_reader_settings:saveSetting("screensaver_document_cover", target)
    G_reader_settings:makeTrue("screensaver_stretch_images")
    G_reader_settings:makeFalse("screensaver_show_message")
    G_reader_settings:saveSetting("screensaver_img_background", "white")
    if flush ~= false then
        if G_reader_settings.flush then
            G_reader_settings:flush()
        end
    end
end

function InkStain:restorePreviousScreensaverSettings()
    local prev = self.settings.previous_screensaver
    if prev and prev.version == 2 and prev.values then
        for _, key in ipairs(SCREENSAVER_SETTING_KEYS) do
            local item = prev.values[key]
            if item and item.has then
                G_reader_settings:saveSetting(key, item.value)
            elseif G_reader_settings.delSetting then
                G_reader_settings:delSetting(key)
            end
        end
        self.settings.previous_screensaver = nil
        self:saveSettings()
    elseif prev then
        if prev.screensaver_type then
            G_reader_settings:saveSetting("screensaver_type", prev.screensaver_type)
        else
            G_reader_settings:saveSetting("screensaver_type", "disable")
        end
        if prev.screensaver_dir and prev.screensaver_dir ~= "" then
            G_reader_settings:saveSetting("screensaver_dir", prev.screensaver_dir)
        elseif G_reader_settings.delSetting then
            G_reader_settings:delSetting("screensaver_dir")
        end
        if prev.screensaver_show_message then
            G_reader_settings:makeTrue("screensaver_show_message")
        else
            G_reader_settings:makeFalse("screensaver_show_message")
        end
        if prev.screensaver_stretch_images then
            G_reader_settings:makeTrue("screensaver_stretch_images")
        else
            G_reader_settings:makeFalse("screensaver_stretch_images")
        end
        if prev.screensaver_img_background then
            G_reader_settings:saveSetting("screensaver_img_background", prev.screensaver_img_background)
        end
        self.settings.previous_screensaver = nil
        self:saveSettings()
    else
        G_reader_settings:saveSetting("screensaver_type", "disable")
        G_reader_settings:makeTrue("screensaver_show_message")
        if G_reader_settings.delSetting then
            G_reader_settings:delSetting("screensaver_dir")
        end
    end
    if G_reader_settings.flush then
        G_reader_settings:flush()
    end
end

function InkStain:shouldApplyInCurrentContext()
    return not (self.settings.menu_scope == "home" and self.ui and self.ui.document)
end

function InkStain:generate(quiet)
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    local stats = self:readStats()
    local output, err = self:writeWallpaper(stats)
    if not output then
        if not quiet then
            UIManager:show(InfoMessage:new{
                text = T(_("墨痕壁纸生成失败：%1"), tostring(err)),
                timeout = 4,
            })
        end
        return false
    end

    if self.settings.auto_set_screensaver and self:shouldApplyInCurrentContext() then
        self:applyScreensaverSettings()
    end
    self.last_refresh_ts = os.time()
    self._wallpaper_generated_once = true
    -- 记录阅读数据库修改时间作为“数据指纹”：周期刷新据此判断是否有新阅读记录，
    -- 数据未变时跳过整次重绘（省电）。无数据库时记为 -1（哨兵）。
    self._last_db_mtime = (lfs.attributes(self.db_location, "modification")) or -1
    -- 已生成，清除“设置变更需刷新”标记
    self._wallpaper_dirty = false
    -- 持久化到设置，重启后仍能识别上次刷新时间，避免重启后首次休眠强制生成
    -- 注意：此处用直接持久化而非 saveSettings()，避免把本次生成误标脏、导致周期刷新反复重绘
    self.settings.last_refresh_ts = self.last_refresh_ts
    G_reader_settings:saveSetting(self.settings_key, self.settings)
    if G_reader_settings.flush then G_reader_settings:flush() end

    if not quiet then
        UIManager:show(InfoMessage:new{
            text = T(_("墨痕壁纸已生成：\n%1"), output),
            timeout = 5,
        })
    end
    return true
end

function InkStain:onSuspend()
    -- 休眠时取消尚未开始/正在执行的自动更新检查，避免网络任务跨越休眠。
    self:_cancelAutoUpdateCheck("suspend")
    -- 停止所有待执行的周期刷新任务，避免休眠时仍有壁纸生成在排队。
    -- generation 自增后，所有已调度的回调都会因 generation 不匹配而自动跳过。
    self:_stopPeriodicRefresh()
    -- 3.5.8：休眠时绝不生成壁纸——同步 generate() 会阻塞休眠流程，
    -- 导致设备"卡死"无法唤醒。壁纸应由 onCloseDocument / 周期定时器负责更新。
    -- 休眠时只做最轻量的事：确保屏保设置指向正确的文件。
    if not self.settings.auto_set_screensaver then return end
    if not self:shouldApplyInCurrentContext() then return end
    -- 确保屏保设置指向正确的文件（不做任何生成）
    -- 注：isUsingInkStainScreensaver() 仅做内存中的设置读取比较，极轻量；
    -- 仅当设置确实不对时才调用 applyScreensaverSettings(false)——锁屏热路径
    -- 不落盘（flush=false），落盘交给 KOReader beforeSuspend 统一处理。
    if not self:isUsingInkStainScreensaver() then
        self:applyScreensaverSettings(false)
    end
end

--- 关闭文档后生成壁纸（此时阅读统计已更新，且不影响休眠响应速度）
function InkStain:onCloseDocument()
    -- 3.5.8：移除 _scheduleAutoUpdateCheck 调用——每次关闭文档都触发 OTA 检查
    -- 会导致频繁加载 OTA 模块（ssl.https/json/sha256），造成卡顿。
    -- OTA 自动检查仅在 init 时延迟调度一次，不在阅读过程中反复触发。
    if not self.settings.auto_refresh_on_suspend then return end
    if not self.settings.auto_set_screensaver then return end
    -- 觅阅后台活跃时跳过：关闭文档后如果觅阅正在后台下载/同步，
    -- 不触发壁纸生成，避免资源竞争。后续周期刷新会补上。
    if self:_isMiureadBackgroundActive() then return end
    local now = os.time()
    -- 关闭文档时的刷新间隔短一些（300 秒），避免频繁翻页关闭时重复生成
    if now - (self.last_refresh_ts or 0) < 300 then return end
    -- 3.5.8：延迟 0.5 秒生成，避免阻塞文档关闭动画
    -- 使用 generation 机制确保旧任务可被取消
    self._periodic_refresh_generation = (tonumber(self._periodic_refresh_generation) or 0) + 1
    local gen = self._periodic_refresh_generation
    UIManager:scheduleIn(0.5, function()
        if gen ~= (tonumber(self._periodic_refresh_generation) or 0) then return end
        -- 再次检查觅阅后台状态，防止 0.5 秒内状态变化
        if self:_isMiureadBackgroundActive() then return end
        self:generate(true)
    end)
end

function InkStain:toggleSetting(key)
    self.settings[key] = not self.settings[key]
    self:saveSettings()
end

function InkStain:setDays(days)
    self.settings.days = days
    self:saveSettings()
end

function InkStain:setTopN(top_n)
    self.settings.top_n = top_n
    self:saveSettings()
end

--- 字体选择器（移植自 bookends，精简版）
function InkStain:showFontPicker(current_face, on_select)
    if not Font then Font = require("ui/font") end
    local Button = require("ui/widget/button")
    local ButtonTable = require("ui/widget/buttontable")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local FrameContainer = require("ui/widget/container/framecontainer")
    local Geom = require("ui/geometry")
    local GestureRange = require("ui/gesturerange")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local HorizontalSpan = require("ui/widget/horizontalspan")
    local InputContainer = require("ui/widget/container/inputcontainer")
    local LeftContainer = require("ui/widget/container/leftcontainer")
    local LineWidget = require("ui/widget/linewidget")
    local Size = require("ui/size")
    local TopContainer = require("ui/widget/container/topcontainer")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")

    -- 构建字体列表：每个字体族一个条目，优先 Regular 字重
    local fonts = {}
    local families_base = {}
    local families_variant = {}
    for font_file, font_info in pairs(FontList.fontinfo) do
        local info = font_info and font_info[1]
        if info then
            local lbase = (font_file:match("([^/]+)$") or ""):lower()
            local is_variant = info.bold or info.italic
                or lbase:find("bold") or lbase:find("italic") or lbase:find("oblique")
            local name = info.name or FontList:getLocalizedFontName(font_file, 0)
            local rank = 0
            if info.bold then rank = rank + 2 end
            if info.italic then rank = rank + 2 end
            if lbase:find("regular") then
                rank = rank - 1
            elseif lbase:find("bold") or lbase:find("italic") or lbase:find("oblique") then
                rank = rank + 2
            elseif lbase:find("light") or lbase:find("thin") or lbase:find("heavy")
                or lbase:find("black") or lbase:find("medium") or lbase:find("semibold")
                or lbase:find("extrabold") or lbase:find("extralight")
                or lbase:find("ultralight") or lbase:find("demibold") or lbase:find("book") then
                rank = rank + 1
            end
            local bucket = is_variant and families_variant or families_base
            local prev = bucket[name]
            if not prev or rank < prev.rank then
                bucket[name] = { file = font_file, name = name, rank = rank }
            end
        end
    end
    local families = {}
    for name, entry in pairs(families_base) do
        families[name] = entry
    end
    for name, entry in pairs(families_variant) do
        if not families[name] then
            families[name] = entry
        end
    end
    -- 过滤无法加载的字体
    for _, entry in pairs(families) do
        local ok_face = Font:getFace(entry.file, 12)
        if ok_face then
            table.insert(fonts, { file = entry.file, name = entry.name, display = entry.name })
        end
    end
    table.sort(fonts, function(a, b)
        return ffiutil.strcoll(a.name, b.name)
    end)

    local selected = current_face or ""
    local per_page = 10
    local page = 1
    -- 找到当前字体所在页
    for i, f in ipairs(fonts) do
        if f.file == selected then
            page = math.ceil(i / per_page)
            break
        end
    end
    local total_pages = math.ceil(#fonts / per_page)

    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    local width = math.floor(math.min(screen_w, screen_h) * 0.9)
    local font_size = 22
    local row_height = Screen:scaleBySize(42)
    local left_pad = Size.padding.large

    local picker

    local function buildPage()
        local title_face = Font:getFace("infofont", font_size)
        local title_text = TextWidget:new{
            text = _("选择壁纸字体"),
            face = title_face,
            fgcolor = Blitbuffer.COLOR_BLACK,
            bold = true,
        }
        local title_row_height = Screen:scaleBySize(48)
        title_text.forced_height = title_row_height
        title_text.forced_baseline = math.floor(title_row_height * 0.7)
        local title_row = LeftContainer:new{
            dimen = Geom:new{ w = width, h = title_row_height },
            HorizontalGroup:new{
                HorizontalSpan:new{ width = left_pad },
                title_text,
            },
        }
        local title_line = LineWidget:new{
            background = Blitbuffer.COLOR_BLACK,
            dimen = Geom:new{ w = width, h = Size.line.thick },
        }

        local list_group = VerticalGroup:new{ align = "left" }
        local start_idx = (page - 1) * per_page + 1
        local end_idx = math.min(start_idx + per_page - 1, #fonts)

        for i = start_idx, end_idx do
            local f = fonts[i]
            local is_selected = (f.file == selected)
            local face = Font:getFace(f.file, font_size)
                      or Font:getFace("cfont", font_size)
            local baseline = math.floor(row_height * 0.65)
            local check_w = TextWidget:new{
                text = is_selected and "\xE2\x9C\x93 " or "",
                face = Font:getFace("cfont", font_size),
                forced_height = row_height,
                forced_baseline = baseline,
                fgcolor = Blitbuffer.COLOR_BLACK,
                bold = true,
            }
            local check_width = Screen:scaleBySize(30)
            local text_w = TextWidget:new{
                text = f.display,
                face = face,
                forced_height = row_height,
                forced_baseline = baseline,
                max_width = width - 2 * left_pad - check_width,
                fgcolor = Blitbuffer.COLOR_BLACK,
                bold = is_selected,
            }
            local row_group = HorizontalGroup:new{
                HorizontalSpan:new{ width = left_pad },
                CenterContainer:new{
                    dimen = Geom:new{ w = check_width, h = row_height },
                    check_w,
                },
                text_w,
            }
            local item_container = InputContainer:new{
                dimen = Geom:new{ w = width, h = row_height },
                row_group,
            }
            item_container.ges_events = {
                TapSelect = { GestureRange:new{ ges = "tap", range = item_container.dimen } },
            }
            local font_file = f.file
            item_container.onTapSelect = function()
                selected = font_file
                on_select(font_file)
                picker:rebuild()
                return true
            end
            table.insert(list_group, item_container)
        end

        -- 分页导航
        local chev_size = Screen:scaleBySize(32)
        local page_info_text = Button:new{
            text = T(_("第 %1 / %2 页"), page, total_pages),
            text_font_size = 15,
            callback = function() end,
            bordersize = 0,
            show_parent = picker,
        }
        local page_first = Button:new{
            icon = "chevron.first", icon_width = chev_size, icon_height = chev_size,
            callback = function() page = 1; picker:rebuild() end,
            bordersize = 0, enabled = page > 1, show_parent = picker,
        }
        local page_left = Button:new{
            icon = "chevron.left", icon_width = chev_size, icon_height = chev_size,
            callback = function() page = page - 1; picker:rebuild() end,
            bordersize = 0, enabled = page > 1, show_parent = picker,
        }
        local page_right = Button:new{
            icon = "chevron.right", icon_width = chev_size, icon_height = chev_size,
            callback = function() page = page + 1; picker:rebuild() end,
            bordersize = 0, enabled = page < total_pages, show_parent = picker,
        }
        local page_last = Button:new{
            icon = "chevron.last", icon_width = chev_size, icon_height = chev_size,
            callback = function() page = total_pages; picker:rebuild() end,
            bordersize = 0, enabled = page < total_pages, show_parent = picker,
        }
        local nav_span = Screen:scaleBySize(32)
        local page_nav = HorizontalGroup:new{
            align = "center",
            page_first, HorizontalSpan:new{ width = nav_span },
            page_left, HorizontalSpan:new{ width = nav_span },
            page_info_text, HorizontalSpan:new{ width = nav_span },
            page_right, HorizontalSpan:new{ width = nav_span },
            page_last,
        }

        local hairline = CenterContainer:new{
            dimen = Geom:new{ w = width, h = Size.line.thin },
            LineWidget:new{
                background = Blitbuffer.COLOR_DARK_GRAY,
                dimen = Geom:new{ w = width - 2 * Size.padding.default, h = Size.line.thin },
            },
        }

        local action_buttons = ButtonTable:new{
            width = width - 2 * Size.padding.default,
            buttons = {{
                {
                    text = _("关闭"),
                    callback = function()
                        if selected ~= current_face then
                            on_select(current_face or "")
                        end
                        UIManager:close(picker)
                    end,
                },
                {
                    text = _("内置字体"),
                    callback = function()
                        selected = ""
                        on_select("")
                        UIManager:close(picker)
                    end,
                },
                {
                    text = _("确认"),
                    is_enter_default = true,
                    callback = function()
                        UIManager:close(picker)
                    end,
                },
            }},
            zero_sep = true,
            show_parent = picker,
        }

        local list_height = per_page * row_height
        local content = VerticalGroup:new{
            align = "center",
            title_row, title_line,
            TopContainer:new{
                dimen = Geom:new{ w = width, h = list_height },
                list_group,
            },
            hairline,
            VerticalSpan:new{ width = Size.span.vertical_default },
            CenterContainer:new{
                dimen = Geom:new{ w = width, h = page_nav:getSize().h },
                page_nav,
            },
            VerticalSpan:new{ width = Size.span.vertical_default },
            CenterContainer:new{
                dimen = Geom:new{ w = width, h = action_buttons:getSize().h },
                action_buttons,
            },
        }

        return FrameContainer:new{
            radius = Size.radius.window,
            bordersize = Size.border.window,
            padding = 0,
            margin = 0,
            background = Blitbuffer.COLOR_WHITE,
            content,
        }
    end

    picker = InputContainer:new{
        ges_events = {
            TapClose = {
                GestureRange:new{
                    ges = "tap",
                    range = Geom:new{ w = screen_w, h = screen_h },
                },
            },
            Swipe = {
                GestureRange:new{
                    ges = "swipe",
                    range = Geom:new{ w = screen_w, h = screen_h },
                },
            },
        },
    }

    function picker:rebuild()
        local ok, frame = xpcall(buildPage, debug.traceback)
        if not ok then
            logger.warn("墨痕壁纸：字体选择器构建失败", frame)
            UIManager:close(self)
            return
        end
        self[1] = CenterContainer:new{
            dimen = Geom:new{ w = screen_w, h = screen_h },
            frame,
        }
        self.frame = frame
        UIManager:setDirty(self, "ui")
    end

    function picker:onSwipe(_, ges_ev)
        local dir = ges_ev.direction
        if dir == "west" or dir == "north" then
            if page < total_pages then
                page = page + 1
                self:rebuild()
            end
        elseif dir == "east" or dir == "south" then
            if page > 1 then
                page = page - 1
                self:rebuild()
            end
        end
        return true
    end

    function picker:onTapClose(_, ges_ev)
        if self.frame and ges_ev.pos and not ges_ev.pos:intersectWith(self.frame.dimen) then
            if selected ~= current_face then
                on_select(current_face or "")
            end
            UIManager:close(self)
            return true
        end
        return false
    end

    function picker:onShow()
        UIManager:setDirty(self, "ui")
        return true
    end

    function picker:onCloseWidget()
        UIManager:setDirty(nil, "ui")
    end

    picker:rebuild()
    UIManager:show(picker)
end

--- 设置自定义壁纸字体（可视化选择器）
function InkStain:setCustomFont()
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    local current = self.settings.font_name or ""
    self:showFontPicker(current, function(font_filename)
        self.settings.font_name = font_filename or ""
        self:saveSettings()
        if font_filename and font_filename ~= "" then
            local display_name = font_filename:match("([^/]+)$") or font_filename
            -- 尝试从 FontList 获取友好名称
            local info = FontList.fontinfo[font_filename]
            if info and info[1] and info[1].name then
                display_name = info[1].name
            end
            UIManager:show(InfoMessage:new{ text = _("壁纸字体：") .. display_name, timeout = 3 })
        else
            UIManager:show(InfoMessage:new{ text = _("已切换为内置字体。"), timeout = 3 })
        end
    end)
end

--- 设置自定义背景图片（文件选择器）
function InkStain:setCustomBgImage()
    if not PathChooser then PathChooser = require("ui/widget/pathchooser") end
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    local current_dir = "/"
    if self.settings.bg_image_path and self.settings.bg_image_path ~= "" then
        local dir = self.settings.bg_image_path:match("^(.+)/[^/]+$")
        if dir and lfs.attributes(dir, "mode") == "directory" then
            current_dir = dir
        end
    end

    local path_chooser = PathChooser:new{
        title = _("选择背景图片"),
        select_file = true,
        select_directory = false,
        show_files = true,
        detailed_file_info = true,
        path = current_dir,
        file_filter = function(filename)
            local lower = filename:lower()
            return lower:match("%.png$") or lower:match("%.jpg$") or lower:match("%.jpeg$")
        end,
        onConfirm = function(path)
            if path and lfs.attributes(path, "mode") == "file" then
                self.settings.bg_image_path = path
                self.settings.bg_mode = "image"
                self:saveSettings()
                UIManager:show(InfoMessage:new{ text = _("背景图片已设置。"), timeout = 3 })
            end
        end,
    }
    UIManager:show(path_chooser)
end

--- 设置自定义壁纸保存目录（目录选择器）
-- 用户在安卓等平台上把壁纸存到共享目录（如 Pictures），即可手动设为系统锁屏/桌面壁纸。
function InkStain:setCustomWallpaperPath()
    if not PathChooser then PathChooser = require("ui/widget/pathchooser") end
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    local current_dir = "/"
    if self.settings.wallpaper_save_path and self.settings.wallpaper_save_path ~= "" then
        current_dir = self.settings.wallpaper_save_path:gsub("/$", "")
    end
    local path_chooser = PathChooser:new{
        title = _("选择壁纸保存目录"),
        select_file = false,
        select_directory = true,
        show_files = false,
        detailed_file_info = false,
        path = current_dir,
        onConfirm = function(path)
            if not path or path == "" then return end
            self.settings.wallpaper_save_path = path:gsub("/$", "")
            self:saveSettings()
            self:generate(true)
            UIManager:show(InfoMessage:new{
                text = _("壁纸保存目录已设为：\n") .. self.settings.wallpaper_save_path
                    .. "\n\n" .. _("已重新生成壁纸到该目录（文件名 inkstain_wallpaper.png）。可在系统相册/设置中手动设为壁纸。"),
                timeout = 6,
            })
        end,
    }
    UIManager:show(path_chooser)
end

function InkStain:setScreensaverScope(scope)
    self.settings.menu_scope = scope
    self:saveSettings()
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    UIManager:show(InfoMessage:new{
        text = _("锁屏使用范围已保存。"),
        timeout = 4,
    })
end

local function external_quiet(opts)
    return type(opts) == "table" and opts.quiet == true
end

--- Public API v1 ------------------------------------------------------------
-- MiuRead and other plugins should use these methods instead of changing
-- InkStain settings or KOReader screensaver keys directly.
function InkStain:getApiVersion()
    return self.api_version or 1
end

function InkStain:isEnabled()
    return self.settings and self.settings.auto_set_screensaver == true
end

function InkStain:isActive()
    return self:isUsingInkStainScreensaver() == true
end

function InkStain:getStatus()
    return {
        api_version = self:getApiVersion(),
        version = PLUGIN_VERSION,
        enabled = self:isEnabled(),
        active = self:isActive(),
        auto_refresh = self.settings and self.settings.auto_refresh_on_suspend == true,
        scope = self.settings and self.settings.menu_scope or "home",
        output_file = self.output_file,
    }
end

function InkStain:enable(opts)
    local quiet = external_quiet(opts)
    local previous_auto_set = self.settings.auto_set_screensaver
    local previous_auto_refresh = self.settings.auto_refresh_on_suspend

    self.settings.auto_set_screensaver = true
    self.settings.auto_refresh_on_suspend = true
    self:saveSettings()

    local ok = self:generate(true)
    if not ok then
        -- 开启失败时不要留下“设置显示已开启、实际没有壁纸”的半状态。
        self.settings.auto_set_screensaver = previous_auto_set
        self.settings.auto_refresh_on_suspend = previous_auto_refresh
        self:saveSettings()
        return false
    end

    self:_schedulePeriodicRefresh()
    if not quiet then
        if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
        UIManager:show(InfoMessage:new{
            text = _("墨痕壁纸已开启。"),
            timeout = 3,
        })
    end
    return true
end

function InkStain:disable(opts)
    local quiet = external_quiet(opts)
    local was_active = self:isUsingInkStainScreensaver()

    self.settings.auto_refresh_on_suspend = false
    self.settings.auto_set_screensaver = false
    self:_stopPeriodicRefresh()

    if was_active then
        self:restorePreviousScreensaverSettings()
    else
        -- 如果锁屏已被别的插件接管，不覆盖对方，只丢弃旧快照，避免下次
        -- 再开启/关闭时恢复到过期的屏保配置。
        self.settings.previous_screensaver = nil
        self:saveSettings()
    end

    if not quiet then
        if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
        UIManager:show(InfoMessage:new{
            text = _("墨痕壁纸已关闭。"),
            timeout = 3,
        })
    end
    return true
end

function InkStain:refresh(opts)
    return self:generate(external_quiet(opts))
end

--- 返回 InkStain 自己的完整设置树，供其他插件嵌入入口时使用。
-- 设置仍由 InkStain 自己维护，调用方无需复制任何选项。
function InkStain:getSettingsMenuItems()
    local holder = {}
    self:addToMainMenu(holder)
    local entry = holder.inkstain_wallpaper
    return entry and entry.sub_item_table or {}
end

--- Public API v2: return the plugin-owned settings tree.
-- Kept as a compatibility alias for external callers that used the earlier name.
function InkStain:getSettingsMenu()
    return self:getSettingsMenuItems()
end

--- Public API v2: open InkStain's own native KOReader settings UI.
-- External plugins should call this instead of copying/re-rendering our menu tree.
function InkStain:openSettings(opts)
    opts = type(opts) == "table" and opts or {}

    if self._settings_menu_container and UIManager:isWidgetShown(self._settings_menu_container) then
        return true
    end

    local ok_center, CenterContainer = pcall(require, "ui/widget/container/centercontainer")
    local ok_touch, TouchMenu = pcall(require, "ui/widget/touchmenu")
    if not ok_center or not CenterContainer or not ok_touch or not TouchMenu then
        logger.warn("[InkStain] native settings UI unavailable", tostring(CenterContainer), tostring(TouchMenu))
        return false, _("当前 KOReader 无法打开墨痕设置界面。")
    end

    local items = self:getSettingsMenuItems()
    if type(items) ~= "table" or #items == 0 then
        return false, _("墨痕设置为空。")
    end

    -- TouchMenu expects each tab to be both an item table and carry an icon.
    -- Use a fresh array so opening the standalone UI never mutates the menu tree
    -- registered with KOReader's own main menu.
    local tab = { icon = "appbar.tools" }
    for i, item in ipairs(items) do tab[i] = item end

    local container = CenterContainer:new{
        covers_header = true,
        ignore = "height",
        dimen = Screen:getSize(),
    }
    local menu = TouchMenu:new{
        width = Screen:getWidth(),
        last_index = 1,
        tab_item_table = { tab },
        show_parent = container,
    }

    menu.close_callback = function()
        if self._settings_menu_container == container then
            self._settings_menu_container = nil
        end
        if UIManager:isWidgetShown(container) then
            UIManager:close(container)
        end
        if type(opts.on_close) == "function" then
            pcall(opts.on_close)
        end
    end

    container[1] = menu
    self._settings_menu_container = container
    UIManager:show(container)
    return true
end

function InkStain:disableWallpaper()
    return self:disable({ quiet = false, source = "inkstain" })
end

function InkStain:enableFromNativeScreensaverMenu()
    return self:enable({ quiet = false, source = "native_screensaver" })
end

function InkStain:restoreFromNativeScreensaverMenu()
    return self:disable({ quiet = false, source = "native_screensaver" })
end

-- ===== OTA Update (基于 pluginota 通用框架) =====

-- 默认自动检查间隔（秒）
local OTA_DEFAULT_INTERVAL = 7 * 86400 -- 7 天
local OTA_MIN_INTERVAL = 21600 -- 最短 6 小时（防止过于频繁）

function InkStain:_updatePreferences()
    self.settings = self.settings or {}
    local defaults = {
        auto_check = false,
        interval = OTA_DEFAULT_INTERVAL,
        last_attempt_at = 0,
        last_success_at = 0,
        last_prompted_version = "",
        restart_mode = "ask",
    }
    if type(self.settings.update) ~= "table" then
        self.settings.update = {}
    end
    for k, v in pairs(defaults) do
        if self.settings.update[k] == nil then
            self.settings.update[k] = v
        end
    end
    return self.settings, self.settings.update
end

function InkStain:_saveUpdatePreferences(update)
    self.settings.update = update or {}
    self:saveSettings()
end

function InkStain:_updateIntervalLabel(seconds)
    seconds = tonumber(seconds) or OTA_DEFAULT_INTERVAL
    if seconds <= 86400 then return "每天" end
    if seconds <= 3 * 86400 then return "每 3 天" end
    return "每 7 天"
end

function InkStain:updateFrequencyMenu()
    local values = { { 86400, "每天" }, { 3 * 86400, "每 3 天" }, { 7 * 86400, "每 7 天" } }
    local rows = {}
    for _idx, entry in ipairs(values) do
        local seconds, label = entry[1], entry[2]
        rows[#rows + 1] = {
            text = label,
            radio = true,
            checked_func = function()
                local _prefs, u = self:_updatePreferences()
                return tonumber(u.interval) == seconds
            end,
            callback = function()
                local _prefs, u = self:_updatePreferences()
                u.interval = seconds
                self:_saveUpdatePreferences(u)
                if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
                UIManager:show(InfoMessage:new{ text = _("更新检查频率已设为") .. label, timeout = 2 })
            end,
        }
    end
    return rows
end

function InkStain:updateRestartMenu()
    local choices = {
        { "ask", "安装后询问（推荐）" },
        { "auto", "安装后自动重启" },
        { "never", "稍后手动重启" },
    }
    local rows = {}
    for _, entry in ipairs(choices) do
        local mode, label = entry[1], entry[2]
        rows[#rows + 1] = {
            text = label,
            radio = true,
            checked_func = function()
                local _prefs, u = self:_updatePreferences()
                return (u.restart_mode or "ask") == mode
            end,
            callback = function()
                local _prefs, u = self:_updatePreferences()
                u.restart_mode = mode
                self:_saveUpdatePreferences(u)
                if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
                UIManager:show(InfoMessage:new{ text = label, timeout = 2 })
            end,
        }
    end
    return rows
end

function InkStain:updateSettingsMenu()
    local _prefs, update = self:_updatePreferences()
    local channel_label = "稳定版"
    -- 安全地读取 OTA 配置（纯 Lua 文件，不加载 C 扩展），用于显示通道名称
    if not self._ota_config_cache then
        local ok, cfg = pcall(require, "ota_config")
        if ok and type(cfg) == "table" then
            self._ota_config_cache = cfg
        end
    end
    if self._ota_config_cache and self._ota_config_cache.channel == "beta" then
        channel_label = "测试版"
    end
    return {
        {
            text = _("自动检查更新"),
            checked_func = function()
                local _prefs, u = self:_updatePreferences()
                return u.auto_check ~= false
            end,
            keep_menu_open = true,
            callback = function()
                local _prefs, u = self:_updatePreferences()
                u.auto_check = u.auto_check == false
                self:_saveUpdatePreferences(u)
                if u.auto_check then
                    self:_scheduleAutoUpdateCheck(2)
                else
                    self:_cancelAutoUpdateCheck("disabled")
                end
            end,
        },
        {
            text = _("检查频率 · ") .. self:_updateIntervalLabel(update.interval),
            sub_item_table_func = function() return self:updateFrequencyMenu() end,
        },
        {
            text = _("安装完成后 · ..."),
            sub_item_table_func = function() return self:updateRestartMenu() end,
        },
        {
            text = _("检查") .. channel_label .. _("更新"),
            callback = function() self:checkForUpdate(false) end,
        },
        {
            text = _("手动下载地址"),
            callback = function()
                if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
                local repo_url = "github.com/Estela-Zelin84/inkstain.koplugin/releases"
                UIManager:show(InfoMessage:new{
                    text = _("手动下载最新版：\n\n") .. repo_url .. "\n\n"
                        .. _("下载后将 inkstain.koplugin 文件夹复制到 KOReader 插件目录即可。"),
                    timeout = 0,
                })
            end,
        },
        {
            text = _("当前运行版本 · ") .. tostring(PLUGIN_VERSION),
            enabled = false,
        },
        {
            text = _("更新通道 · ") .. channel_label,
            enabled = false,
        },
        {
            text = _("基于 Plugin OTA 框架"),
            enabled = false,
        },
    }
end

function InkStain:_restartKOReader(source)
    if self._koreader_restart_requested then return true end
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    local Device = require("device")
    if Device and Device.isAndroid and Device:isAndroid() then
        UIManager:show(InfoMessage:new{
            text = _("Android 设备不支持自动重启，请手动退出并重新打开 KOReader。"),
            timeout = 5,
        })
        return false
    end
    if Device and type(Device.canRestart) == "function" and not Device:canRestart() then
        UIManager:show(InfoMessage:new{
            text = _("当前设备不支持自动重启，请手动退出并重新打开 KOReader。"),
            timeout = 5,
        })
        return false
    end
    self._koreader_restart_requested = true
    self:saveSettings()
    if Device and Device.saveSettings then pcall(Device.saveSettings, Device) end
    if not Event then Event = require("ui/event") end
    UIManager:broadcastEvent(Event:new("Restart"))
    if tonumber(UIManager._exit_code) ~= 85 then
        UIManager:quit(85)
    end
    return true
end

function InkStain:_showUpdateCompleteDialog(version, allow_restart)
    if not ConfirmBox then ConfirmBox = require("ui/widget/confirmbox") end
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    local dialog
    local buttons = {}
    if allow_restart ~= false then
        buttons[#buttons + 1] = {
            {
                text = _("立即重启 KOReader"),
                callback = function()
                    self:_restartKOReader("update-confirmed")
                end,
            },
        }
    end
    buttons[#buttons + 1] = {
        {
            text = _("稍后重启"),
            callback = function()
                UIManager:close(dialog)
                UIManager:show(InfoMessage:new{
                    text = _("新版本将在下次启动 KOReader 时生效"),
                    timeout = 3,
                })
            end,
        },
    }
    dialog = ConfirmBox:new{
        text = _("更新文件已安装：") .. tostring(version) .. ".\n\n"
            .. _("当前仍在运行 ") .. tostring(PLUGIN_VERSION)
            .. _("，重启 KOReader 后才会切换到新版本。"),
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function InkStain:_afterUpdateInstalled(manifest)
    local _prefs, update = self:_updatePreferences()
    local version = tostring(manifest and manifest.version or "新版本")
    if update.restart_mode == "never" then
        self:_showUpdateCompleteDialog(version, false)
    elseif update.restart_mode == "auto" then
        if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
        UIManager:show(InfoMessage:new{
            text = _("更新完成，正在重启 KOReader"),
            timeout = 3,
        })
        UIManager:scheduleIn(0.35, function()
            self:_restartKOReader("update-auto")
        end)
    else
        self:_showUpdateCompleteDialog(version, true)
    end
end

function InkStain:_presentUpdate(manifest, automatic)
    self:_ensureUpdater()
    if not self.ota then return end
    if not ConfirmBox then ConfirmBox = require("ui/widget/confirmbox") end
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    if manifest.current then
        if not automatic then
            UIManager:show(InfoMessage:new{
                text = _("当前已是最新版本\n\n当前版本：") .. tostring(PLUGIN_VERSION),
                timeout = 3,
            })
        end
        return
    end
    -- 自动检查：同一版本只提示一次
    local _prefs, update = self:_updatePreferences()
    if automatic and tostring(update.last_prompted_version or "") == tostring(manifest.version or "") then
        return
    end
    update.last_prompted_version = tostring(manifest.version or "")
    self:_saveUpdatePreferences(update)

    local channel_label = "稳定版"
    if self._ota_config and self._ota_config.channel == "beta" then
        channel_label = "测试版"
    end
    local text = _("发现") .. channel_label .. _("版本 ") .. tostring(manifest.version)
    local notes = tostring(manifest.summary or "")
    if notes == "" then notes = tostring(manifest.notes or "") end
    if notes ~= "" then text = text .. "\n\n更新内容\n" .. notes end
    text = text .. "\n\n是否下载并安装"

    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("下载并安装"),
        ok_callback = function()
            if not NetworkMgr then NetworkMgr = require("ui/network/manager") end
            if NetworkMgr and not NetworkMgr:isConnected() then
                if NetworkMgr.willRereadConnect then
                    NetworkMgr:willRereadConnect(function()
                        self:_downloadAndUpdate(manifest)
                    end)
                else
                    UIManager:show(InfoMessage:new{ text = _("当前网络不可用"), timeout = 3 })
                end
                return
            end
            self:_downloadAndUpdate(manifest)
        end,
    })
end

function InkStain:_downloadAndUpdate(manifest)
    self:_ensureUpdater()
    if not self.ota then
        if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
        UIManager:show(InfoMessage:new{
            text = self._ota_error or _("更新功能不可用"),
            timeout = 5,
        })
        return
    end
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    UIManager:show(InfoMessage:new{
        text = _("正在后台下载并校验安装包……"),
        timeout = 0,
    })

    -- 使用 Async 子进程执行 download + install：完全隔离，防止崩溃影响主进程
    local async = self:_getOtaAsync()
    if not async then
        -- 子进程不可用时回退到主线程 pcall
        logger.warn("[InkStain] OTA async unavailable for download, falling back to main thread")
        UIManager:scheduleIn(0.5, function()
            self:_doDownloadAndInstallInMainThread(manifest)
        end)
        return
    end

    local plugin_path = self.path
    local ok_started = async:run("ota_download_install", function()
        -- 子进程内执行下载和安装
        local Updater = require("pluginota.updater")
        local OtaConfig = require("ota_config")
        local ota, err = Updater:new{
            plugin_root = plugin_path,
            plugin_dir = OtaConfig.plugin_dir,
            plugin_id = OtaConfig.plugin_id,
            repo = OtaConfig.repo,
            channel = OtaConfig.channel,
            channel_tag = OtaConfig.channel_tag,
            github_mirrors = OtaConfig.github_mirrors,
            connect_timeout = 5,
            total_timeout = 20,
            download_timeout = 180,
        }
        if not ota then
            return { success = false, phase = "init", error = err }
        end
        local package_path, dl_err = ota:download(manifest)
        if not package_path then
            return { success = false, phase = "download", error = dl_err }
        end
        local installed, inst_err = ota:install(package_path, manifest)
        if installed then
            return { success = true, phase = "install" }
        end
        return { success = false, phase = "install", error = inst_err }
    end, function(result)
        self:_handleDownloadInstallResult(result, manifest)
    end, 240) -- 下载+安装给 240 秒超时

    if not ok_started then
        -- 启动子进程失败，回退到主线程
        logger.warn("[InkStain] OTA async download start failed, falling back")
        UIManager:scheduleIn(0.5, function()
            self:_doDownloadAndInstallInMainThread(manifest)
        end)
    end
end

--- 主线程回退版下载安装（子进程不可用时使用）
function InkStain:_doDownloadAndInstallInMainThread(manifest)
    local ok_dl, package_path, download_err = pcall(function() return self.ota:download(manifest) end)
    if not ok_dl then
        logger.warn("[InkStain] OTA download crashed:", package_path)
        if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
        UIManager:show(InfoMessage:new{
            text = _("更新下载失败：\n") .. tostring(package_path or "未知错误"),
            timeout = 5,
        })
        return
    end
    if not package_path then
        if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
        UIManager:show(InfoMessage:new{
            text = _("更新下载失败：\n") .. tostring(download_err or "下载失败"),
            timeout = 5,
        })
        return
    end
    UIManager:show(InfoMessage:new{
        text = _("安装包校验完成，正在安装……"),
        timeout = 1,
    })
    UIManager:scheduleIn(0.5, function()
        local ok_inst, install_ok, install_err = pcall(function() return self.ota:install(package_path, manifest) end)
        if not ok_inst then
            logger.warn("[InkStain] OTA install crashed:", install_ok)
            if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
            UIManager:show(InfoMessage:new{
                text = _("更新失败：\n") .. tostring(install_ok or "未知错误"),
                timeout = 0,
            })
            return
        end
        if install_ok then
            self:_afterUpdateInstalled(manifest)
        else
            if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
            UIManager:show(InfoMessage:new{
                text = _("更新失败：\n") .. tostring(install_err),
                timeout = 0,
            })
        end
    end)
end

--- 统一处理下载安装结果（兼容子进程和主线程）
function InkStain:_handleDownloadInstallResult(result, manifest)
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end

    if result.ok and result.value and type(result.value) == "table" and result.value.success then
        self:_afterUpdateInstalled(manifest)
        return
    end

    local err_msg = "未知错误"
    local phase = ""
    if result.value and type(result.value) == "table" then
        if result.value.error then err_msg = tostring(result.value.error) end
        if result.value.phase then phase = tostring(result.value.phase) end
    elseif result.error then
        err_msg = tostring(result.error)
    end

    logger.warn("[InkStain] OTA download/install failed:", phase, err_msg)

    local phase_text = ""
    if phase == "download" then
        phase_text = _("更新下载失败：\n")
    elseif phase == "install" then
        phase_text = _("更新失败：\n")
    else
        phase_text = _("更新失败：\n")
    end

    UIManager:show(InfoMessage:new{
        text = phase_text .. err_msg,
        timeout = 0,
    })
end

function InkStain:_cancelAutoUpdateCheck(reason)
    if self._auto_update_check_task then
        pcall(UIManager.unschedule, UIManager, self._auto_update_check_task)
        self._auto_update_check_task = nil
    end
    if reason then
        logger.info("[InkStain] OTA scheduled check cancelled:", tostring(reason))
    end
end

function InkStain:_scheduleAutoUpdateCheck(delay)
    local _prefs, update = self:_updatePreferences()
    if update.auto_check == false then return false end
    if self._auto_update_check_running or self._auto_update_check_task then return false end

    local interval = math.max(OTA_MIN_INTERVAL, tonumber(update.interval) or OTA_DEFAULT_INTERVAL)
    local last = tonumber(update.last_attempt_at) or 0
    if os.time() - last < interval then return false end

    local task
    task = function()
        if self._auto_update_check_task ~= task then return end
        self._auto_update_check_task = nil
        -- 自动检查只在主页执行，不在阅读过程中突然联网或弹出更新提示。
        if self.ui and self.ui.document then return end
        self:maybeAutoCheckUpdate(false)
    end
    self._auto_update_check_task = task
    UIManager:scheduleIn(tonumber(delay) or 8, task)
    return true
end

function InkStain:maybeAutoCheckUpdate(force)
    local _prefs, update = self:_updatePreferences()
    if not force and update.auto_check == false then return false end
    if self._auto_update_check_running then return false end

    local now = os.time()
    local interval = math.max(OTA_MIN_INTERVAL, tonumber(update.interval) or OTA_DEFAULT_INTERVAL)
    local last = tonumber(update.last_attempt_at) or 0
    if not force and now - last < interval then return false end

    if not NetworkMgr then NetworkMgr = require("ui/network/manager") end
    if NetworkMgr and not NetworkMgr:isConnected() then return false end

    -- 只加载 ota_config（纯 Lua，安全），不加载 pluginota
    local ok_cfg, OtaConfig = pcall(require, "ota_config")
    if not ok_cfg or type(OtaConfig) ~= "table" then return false end

    self._auto_update_check_running = true
    update.last_attempt_at = now
    self:_saveUpdatePreferences(update)

    -- 自动检查也用安全的 curl 方式（不加载 OTA 重模块）
    UIManager:scheduleIn(0.1, function()
        local ok, manifest = self:_doSafeAutoCheck(OtaConfig)
        self._auto_update_check_running = false
        self:_finishAutoCheckSafe(ok, manifest, interval, OtaConfig)
    end)

    return true
end

--- 安全自动检查内部实现（纯 curl + 字符串匹配）
function InkStain:_doSafeAutoCheck(OtaConfig)
    local channel_tag = OtaConfig.channel_tag or (OtaConfig.channel == "beta" and "beta-channel" or "stable-channel")
    local manifest_url = "https://github.com/" .. OtaConfig.repo .. "/releases/download/" .. channel_tag .. "/update.json"

    local DataStorage = require("datastorage")
    local temp_dir = DataStorage:getDataDir() .. "/inkstain_ota"
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs and type(lfs.mkdir) == "function" then
        pcall(lfs.mkdir, temp_dir)
    end
    local temp_file = temp_dir .. "/auto_check_" .. tostring(os.time()) .. ".json"

    local cmd = "curl -L --fail --silent --connect-timeout 4 --max-time 12 -o "
        .. "'" .. temp_file .. "' '" .. manifest_url .. "' 2>/dev/null"

    local rc = os.execute(cmd)
    if rc ~= true and rc ~= 0 then
        os.remove(temp_file)
        return false, nil
    end

    local f = io.open(temp_file, "r")
    local raw = f and f:read("*a") or ""
    if f then f:close() end
    os.remove(temp_file)

    if raw == "" then return false, nil end

    local version = raw:match('"version"%s*:%s*"([^"]+)"')
    if not version then return false, nil end

    if not self:_versionIsNewer(version, PLUGIN_VERSION) then
        return true, nil -- 成功但无新版本
    end

    -- 有新版本，构造 manifest
    local manifest = {
        version = version,
        package_url = raw:match('"package_url"%s*:%s*"([^"]+)"'),
        sha256 = raw:match('"sha256"%s*:%s*"([^"]+)"'),
        size = tonumber(raw:match('"size"%s*:%s*(%d+)')),
        notes = raw:match('"notes"%s*:%s*"([^"]+)"') or "",
        summary = raw:match('"summary"%s*:%s*"([^"]+)"') or "",
        name = raw:match('"name"%s*:%s*"([^"]+)"') or "",
        channel = OtaConfig.channel,
    }
    return true, manifest
end

--- 安全版自动检查收尾
function InkStain:_finishAutoCheckSafe(ok, manifest, interval, OtaConfig)
    local _prefs, fresh = self:_updatePreferences()
    if ok and type(manifest) == "table" then
        fresh.last_success_at = os.time()
        self:_saveUpdatePreferences(fresh)
        self:_presentUpdateSafe(manifest, OtaConfig, true)
        return true
    end
    if not ok then
        logger.warn("[InkStain] OTA auto-check failed")
    end
    -- 失败后最早 6 小时再尝试
    fresh.last_attempt_at = os.time() - math.max(0, interval - OTA_MIN_INTERVAL)
    self:_saveUpdatePreferences(fresh)
    return false
end

function InkStain:checkForUpdate(automatic)
    -- 最外层 pcall 兜底：任何 Lua 级别的错误都不会导致闪退
    local ok, result = pcall(function()
        if automatic then return self:maybeAutoCheckUpdate(true) end
        -- 手动检查：不调用 _ensureUpdater()，直接走安全路径
        if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
        if not NetworkMgr then NetworkMgr = require("ui/network/manager") end
        if NetworkMgr and not NetworkMgr:isConnected() then
            if NetworkMgr.willRereadConnect then
                NetworkMgr:willRereadConnect(function()
                    self:_manualCheckUpdate()
                end)
            else
                UIManager:show(InfoMessage:new{ text = _("当前网络不可用"), timeout = 3 })
            end
            return false
        end
        self:_manualCheckUpdate()
        return true
    end)
    if not ok then
        logger.warn("[InkStain] checkForUpdate crashed:", result)
        local ok2, InfoMessage2 = pcall(require, "ui/widget/infomessage")
        if ok2 and InfoMessage2 then
            pcall(function()
                UIManager:show(InfoMessage2:new{
                    text = _("检查更新失败：\n") .. tostring(result or "未知错误"),
                    timeout = 5,
                })
            end)
        end
        return false
    end
    return result
end

function InkStain:_manualCheckUpdate()
    -- 注意：这里不调用 _ensureUpdater()，避免在主线程加载 pluginota 重模块
    -- 只用 ota_config（纯 Lua 表）+ curl 检查，绝对安全
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end

    -- 只加载 ota_config（纯 Lua 配置，无 C 扩展，安全）
    local ok_cfg, OtaConfig = pcall(require, "ota_config")
    if not ok_cfg or type(OtaConfig) ~= "table" then
        UIManager:show(InfoMessage:new{
            text = _("更新配置加载失败。"),
            timeout = 5,
        })
        return
    end

    local channel_label = OtaConfig.channel == "beta" and "测试版" or "稳定版"
    local channel_tag = OtaConfig.channel_tag or (OtaConfig.channel == "beta" and "beta-channel" or "stable-channel")
    local repo = OtaConfig.repo or ""
    if repo == "" then
        UIManager:show(InfoMessage:new{ text = _("更新配置无效"), timeout = 3 })
        return
    end

    UIManager:show(InfoMessage:new{
        text = _("正在后台检查") .. channel_label .. _("版本……"),
        timeout = 2,
    })

    -- 用 UIManager:scheduleIn 延迟执行，让提示先显示出来
    UIManager:scheduleIn(0.3, function()
        self:_doSafeCheckUpdate(OtaConfig, channel_label, channel_tag, repo)
    end)
end

--- 安全检查更新：只用 curl + 字符串匹配，不加载任何 OTA 重模块
--- 这是防止崩溃的核心：主线程只跑纯 Lua + 外部 curl 命令
function InkStain:_doSafeCheckUpdate(OtaConfig, channel_label, repo)
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end

    local channel_tag = OtaConfig.channel_tag or (OtaConfig.channel == "beta" and "beta-channel" or "stable-channel")
    local manifest_url = "https://github.com/" .. OtaConfig.repo .. "/releases/download/" .. channel_tag .. "/update.json"

    -- 使用临时文件保存结果
    local DataStorage = require("datastorage")
    local temp_dir = DataStorage:getDataDir() .. "/inkstain_ota"
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs and type(lfs.mkdir) == "function" then
        pcall(lfs.mkdir, temp_dir)
    end
    local temp_file = temp_dir .. "/update_check_" .. tostring(os.time()) .. ".json"

    -- curl 命令（和 pluginota 框架用的一样，但通过 os.execute 外部调用）
    local cmd = "curl -L --fail --silent --show-error --connect-timeout 5 --max-time 20 -o "
        .. "'" .. temp_file .. "' '" .. manifest_url .. "' 2>/dev/null"

    -- os.execute 的返回值：0 表示成功
    local rc = os.execute(cmd)
    local success = (rc == true or rc == 0)

    local _prefs, update = self:_updatePreferences()
    update.last_attempt_at = os.time()

    if not success then
        os.remove(temp_file)
        self:_saveUpdatePreferences(update)
        UIManager:show(InfoMessage:new{
            text = _("检查更新失败：\n无法连接到更新服务器"),
            timeout = 5,
        })
        return
    end

    -- 读取文件内容
    local f = io.open(temp_file, "r")
    local raw = f and f:read("*a") or ""
    if f then f:close() end
    os.remove(temp_file)

    if raw == "" then
        self:_saveUpdatePreferences(update)
        UIManager:show(InfoMessage:new{
            text = _("检查更新失败：\n服务器返回空数据"),
            timeout = 5,
        })
        return
    end

    -- 用简单字符串匹配提取 version 和 sha256（不用 json 库，避免加载 C 扩展）
    local version = raw:match('"version"%s*:%s*"([^"]+)"')
    local package_url = raw:match('"package_url"%s*:%s*"([^"]+)"')
    local sha256 = raw:match('"sha256"%s*:%s*"([^"]+)"')
    local size = raw:match('"size"%s*:%s*(%d+)')
    local notes = raw:match('"notes"%s*:%s*"([^"]+)"')
    local summary = raw:match('"summary"%s*:%s*"([^"]+)"')
    local name = raw:match('"name"%s*:%s*"([^"]+)"')

    if not version then
        self:_saveUpdatePreferences(update)
        UIManager:show(InfoMessage:new{
            text = _("检查更新失败：\n无法解析更新信息"),
            timeout = 5,
        })
        return
    end

    update.last_success_at = os.time()
    self:_saveUpdatePreferences(update)

    -- 比较版本
    local current = PLUGIN_VERSION
    local is_newer = self:_versionIsNewer(version, current)

    if not is_newer then
        UIManager:show(InfoMessage:new{
            text = _("当前已是最新版本\n\n当前版本：") .. tostring(current),
            timeout = 3,
        })
        return
    end

    -- 有新版本，构造 manifest 表并显示更新确认
    local manifest = {
        version = version,
        package_url = package_url,
        sha256 = sha256,
        size = tonumber(size),
        notes = notes or "",
        summary = summary or "",
        name = name or "",
        channel = OtaConfig.channel,
    }

    self:_presentUpdateSafe(manifest, OtaConfig, false)
end

--- 简单语义化版本比较（纯 Lua，不依赖任何外部模块）
function InkStain:_versionIsNewer(new_ver, old_ver)
    local function parse(v)
        local major, minor, patch = tostring(v or ""):match("^v?(%d+)%.(%d+)%.(%d+)")
        if not major then return nil end
        return tonumber(major), tonumber(minor), tonumber(patch)
    end
    local n1, n2, n3 = parse(new_ver)
    local o1, o2, o3 = parse(old_ver)
    if not n1 or not o1 then
        return tostring(new_ver) ~= tostring(old_ver)
    end
    if n1 ~= o1 then return n1 > o1 end
    if n2 ~= o2 then return n2 > o2 end
    return n3 > o3
end

--- 安全版更新确认（不加载 OTA 模块，只显示信息）
function InkStain:_presentUpdateSafe(manifest, OtaConfig, automatic)
    if not ConfirmBox then ConfirmBox = require("ui/widget/confirmbox") end
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end

    if manifest.current then
        if not automatic then
            UIManager:show(InfoMessage:new{
                text = _("当前已是最新版本\n\n当前版本：") .. tostring(PLUGIN_VERSION),
                timeout = 3,
            })
        end
        return
    end

    -- 自动检查：同一版本只提示一次
    local _prefs, update = self:_updatePreferences()
    if automatic and tostring(update.last_prompted_version or "") == tostring(manifest.version or "") then
        return
    end
    update.last_prompted_version = tostring(manifest.version or "")
    self:_saveUpdatePreferences(update)

    local channel_label = OtaConfig.channel == "beta" and "测试版" or "稳定版"
    local text = _("发现") .. channel_label .. _("版本 ") .. tostring(manifest.version)
    local notes = tostring(manifest.summary or "")
    if notes == "" then notes = tostring(manifest.notes or "") end
    -- 处理转义的换行符
    notes = notes:gsub("\\n", "\n")
    if notes ~= "" then text = text .. "\n\n更新内容\n" .. notes end
    text = text .. "\n\n是否下载并安装"

    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("下载并安装"),
        ok_callback = function()
            if not NetworkMgr then NetworkMgr = require("ui/network/manager") end
            if NetworkMgr and not NetworkMgr:isConnected() then
                if NetworkMgr.willRereadConnect then
                    NetworkMgr:willRereadConnect(function()
                        self:_downloadAndUpdateSafe(manifest, OtaConfig)
                    end)
                else
                    UIManager:show(InfoMessage:new{ text = _("当前网络不可用"), timeout = 3 })
                end
                return
            end
            self:_downloadAndUpdateSafe(manifest, OtaConfig)
        end,
    })
end

--- 安全版下载更新：在 Async 子进程中加载完整 OTA 模块并执行下载安装
function InkStain:_downloadAndUpdateSafe(manifest, OtaConfig)
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    UIManager:show(InfoMessage:new{
        text = _("正在后台下载并校验安装包……"),
        timeout = 0,
    })

    -- 使用 Async 子进程：完整 OTA 模块只在子进程中加载
    local async = self:_getOtaAsync()
    if not async then
        -- 子进程不可用时，尝试在主线程用 pcall 加载（风险较高但至少能用）
        logger.warn("[InkStain] OTA async unavailable, trying main thread pcall")
        UIManager:scheduleIn(0.5, function()
            self:_ensureUpdater()
            if self.ota then
                self:_doDownloadAndInstallInMainThread(manifest)
            else
                UIManager:show(InfoMessage:new{
                    text = self._ota_error or _("更新功能不可用"),
                    timeout = 5,
                })
            end
        end)
        return
    end

    local plugin_path = self.path
    local ok_started = async:run("ota_download_install", function()
        -- 子进程内加载 OTA 模块（完全隔离，崩溃不影响主进程）
        local Updater = require("pluginota.updater")
        local ota, err = Updater:new{
            plugin_root = plugin_path,
            plugin_dir = OtaConfig.plugin_dir,
            plugin_id = OtaConfig.plugin_id,
            repo = OtaConfig.repo,
            channel = OtaConfig.channel,
            channel_tag = OtaConfig.channel_tag,
            github_mirrors = OtaConfig.github_mirrors,
            connect_timeout = 5,
            total_timeout = 20,
            download_timeout = 180,
        }
        if not ota then
            return { success = false, phase = "init", error = err }
        end
        local package_path, dl_err = ota:download(manifest)
        if not package_path then
            return { success = false, phase = "download", error = dl_err }
        end
        local installed, inst_err = ota:install(package_path, manifest)
        if installed then
            return { success = true, phase = "install" }
        end
        return { success = false, phase = "install", error = inst_err }
    end, function(result)
        self:_handleDownloadInstallResult(result, manifest)
    end, 240)

    if not ok_started then
        -- 启动子进程失败，回退到主线程 pcall
        logger.warn("[InkStain] OTA async download start failed, falling back")
        UIManager:scheduleIn(0.5, function()
            self:_ensureUpdater()
            if self.ota then
                self:_doDownloadAndInstallInMainThread(manifest)
            else
                UIManager:show(InfoMessage:new{
                    text = self._ota_error or _("更新功能不可用"),
                    timeout = 5,
                })
            end
        end)
    end
end

function InkStain:showBetaDialog()
    -- 普通提示框：显示 QQ 群号，点一下关闭
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    UIManager:show(InfoMessage:new{
        text = _("加入内测 QQ群：627525507"),
        timeout = 10,
    })
end

function InkStain:addToMainMenu(menu_items)
    -- 菜单构建时预加载 InfoMessage（回调中大量使用）
    if not InfoMessage then InfoMessage = require("ui/widget/infomessage") end
    menu_items.inkstain_wallpaper = {
        text = _("墨痕壁纸"),
        sorting_hint = "tools",
        sub_item_table = {
            -- ===== 操作区 =====
            {
                text = _("查看墨痕统计"),
                callback = function()
                    self:showStatsScreen()
                end,
            },
            {
                text = _("生成并设为休眠壁纸"),
                callback = function()
                    self:enable({ quiet = false, source = "inkstain_menu" })
                end,
            },
            {
                text = _("关闭墨痕壁纸"),
                callback = function()
                    self:disableWallpaper()
                end,
                separator = true,
            },
            -- ===== 数据与统计 =====
            {
                text = _("数据与统计"),
                sub_item_table = {
                    {
                        text = _("统计周期"),
                        sub_item_table = {
                            {
                                text = _("今天"),
                                checked_func = function() return self.settings.days == 1 end,
                                callback = function() self:setDays(1) end,
                            },
                            {
                                text = _("最近 7 天"),
                                checked_func = function() return self.settings.days == 7 end,
                                callback = function() self:setDays(7) end,
                            },
                            {
                                text = _("最近 30 天"),
                                checked_func = function() return self.settings.days == 30 end,
                                callback = function() self:setDays(30) end,
                            },
                            {
                                text = _("最近一个季度"),
                                checked_func = function() return self.settings.days == 90 end,
                                callback = function() self:setDays(90) end,
                            },
                            {
                                text = _("最近半年"),
                                checked_func = function() return self.settings.days == 180 end,
                                callback = function() self:setDays(180) end,
                            },
                            {
                                text = _("最近一年"),
                                checked_func = function() return self.settings.days == 365 end,
                                callback = function() self:setDays(365) end,
                            },
                            {
                                text = _("最近 10 年"),
                                checked_func = function() return self.settings.days == 3650 end,
                                callback = function() self:setDays(3650) end,
                            },
                        },
                    },
                    {
                        text = _("书单数量"),
                        sub_item_table = {
                            {
                                text = "Top 2",
                                checked_func = function() return self.settings.top_n == 2 end,
                                callback = function() self:setTopN(2) end,
                            },
                            {
                                text = "Top 3",
                                checked_func = function() return self.settings.top_n == 3 end,
                                callback = function() self:setTopN(3) end,
                            },
                            {
                                text = "Top 4",
                                checked_func = function() return self.settings.top_n == 4 end,
                                callback = function() self:setTopN(4) end,
                            },
                            {
                                text = "Top 5",
                                checked_func = function() return self.settings.top_n == 5 end,
                                callback = function() self:setTopN(5) end,
                            },
                        },
                    },
                    {
                        text = _("数据源"),
                        sub_item_table = {
                            {
                                text = _("KOReader 阅读统计"),
                                checked_func = function() return (self.settings.data_source or "koreader") == "koreader" end,
                                callback = function()
                                    self.settings.data_source = "koreader"
                                    self:saveSettings()
                                    UIManager:show(InfoMessage:new{ text = _("数据源已切换为 KOReader 阅读统计。"), timeout = 3 })
                                end,
                            },
                            {
                                text = _("觅阅书架"),
                                checked_func = function() return self.settings.data_source == "miuread" end,
                                callback = function()
                                    local miuread_path = DataStorage:getSettingsDir() .. "/miuread.lua"
                                    if lfs.attributes(miuread_path, "mode") ~= "file" then
                                        UIManager:show(InfoMessage:new{ text = _("未检测到觅阅插件数据。\n请先安装并使用觅阅插件。"), timeout = 5 })
                                        return
                                    end
                                    self.settings.data_source = "miuread"
                                    self:saveSettings()
                                    UIManager:show(InfoMessage:new{ text = _("数据源已切换为觅阅书架。"), timeout = 3 })
                                end,
                            },
                            {
                                text = _("两者合并"),
                                checked_func = function() return self.settings.data_source == "both" end,
                                callback = function()
                                    self.settings.data_source = "both"
                                    self:saveSettings()
                                    UIManager:show(InfoMessage:new{ text = _("数据源已切换为 KOReader + 觅阅合并。"), timeout = 3 })
                                end,
                            },
                        },
                    },
                    {
                        text = _("进度模式"),
                        sub_item_table = {
                            {
                                text = _("总进度"),
                                checked_func = function() return (self.settings.progress_mode or "total") == "total" end,
                                callback = function()
                                    self.settings.progress_mode = "total"
                                    self:saveSettings()
                                    UIManager:show(InfoMessage:new{ text = _("进度模式已切换为总进度（全期阅读位置）。"), timeout = 3 })
                                end,
                            },
                            {
                                text = _("本期进度"),
                                checked_func = function() return self.settings.progress_mode == "period" end,
                                callback = function()
                                    self.settings.progress_mode = "period"
                                    self:saveSettings()
                                    UIManager:show(InfoMessage:new{ text = _("进度模式已切换为本期进度（本期阅读页数占比）。"), timeout = 3 })
                                end,
                            },
                        },
                    },
                },
            },
            -- ===== 外观设置 =====
            {
                text = _("外观设置"),
                sub_item_table = {
                    {
                        text = _("背景模式"),
                        sub_item_table = {
                            {
                                text = _("纯白背景"),
                                checked_func = function() return (self.settings.bg_mode or "white") == "white" end,
                                callback = function()
                                    self.settings.bg_mode = "white"
                                    self:saveSettings()
                                    UIManager:show(InfoMessage:new{ text = _("已切换为纯白背景。"), timeout = 2 })
                                end,
                            },
                            {
                                text = _("自定义图片"),
                                checked_func = function() return self.settings.bg_mode == "image" end,
                                callback = function()
                                    if not self.settings.bg_image_path or self.settings.bg_image_path == "" then
                                        self:setCustomBgImage()
                                    else
                                        self.settings.bg_mode = "image"
                                        self:saveSettings()
                                        UIManager:show(InfoMessage:new{ text = _("已切换为自定义图片背景。"), timeout = 2 })
                                    end
                                end,
                            },
                        },
                    },
                    {
                        text = _("选择背景图片"),
                        callback = function()
                            self:setCustomBgImage()
                        end,
                    },
                    {
                        text = _("清除背景图片"),
                        callback = function()
                            self.settings.bg_image_path = ""
                            self.settings.bg_mode = "white"
                            self:saveSettings()
                            UIManager:show(InfoMessage:new{ text = _("已清除背景图片。"), timeout = 3 })
                        end,
                    },
                    {
                        text = _("墨水污渍效果"),
                        checked_func = function() return self.settings.show_stains end,
                        callback = function()
                            self:toggleSetting("show_stains")
                            UIManager:show(InfoMessage:new{
                                text = self.settings.show_stains and _("墨水污渍效果已开启。") or _("墨水污渍效果已关闭。"),
                                timeout = 2,
                            })
                        end,
                    },
                    {
                        text = _("图表样式"),
                        sub_item_table = {
                            {
                                text = _("折线图"),
                                checked_func = function() return (self.settings.chart_mode or "line") == "line" end,
                                callback = function()
                                    self.settings.chart_mode = "line"
                                    self:saveSettings()
                                    UIManager:show(InfoMessage:new{ text = _("图表样式已切换为折线图。"), timeout = 2 })
                                end,
                            },
                            {
                                text = _("热力图（26周）"),
                                checked_func = function() return self.settings.chart_mode == "heatmap" end,
                                callback = function()
                                    self.settings.chart_mode = "heatmap"
                                    self:saveSettings()
                                    UIManager:show(InfoMessage:new{ text = _("图表样式已切换为热力图（显示最近26周阅读分布）。"), timeout = 3 })
                                end,
                            },
                        },
                    },
                    {
                        text = _("统计界面署名"),
                        keep_menu_open = true,
                        callback = function()
                            local ok_id, InputDialog = pcall(require, "ui/widget/inputdialog")
                            if not (ok_id and InputDialog) then
                                UIManager:show(InfoMessage:new{ text = _("当前固件不支持文本输入。"), timeout = 3 })
                                return
                            end
                            local current = self.settings.brand_text
                            if not current or current == "" then current = "墨痕" end
                            local dialog
                            dialog = InputDialog:new{
                                title = _("品牌署名（墨痕）"),
                                input = current,
                                input_hint = _("同时用于锁屏壁纸与统计界面的品牌字样，如：墨痕 / 书斋"),
                                input_type = "string",
                                fullscreen = false,
                                buttons = {
                                    {
                                        {
                                            text = _("取消"),
                                            callback = function()
                                                UIManager:close(dialog)
                                            end,
                                        },
                                        {
                                            text = _("确定"),
                                            callback = function()
                                                local val = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                                                if val == "" then val = "墨痕" end
                                                self.settings.brand_text = val
                                                self:saveSettings()
                                                UIManager:close(dialog)
                                                UIManager:show(InfoMessage:new{
                                                    text = _("署名已设为「" .. val .. "」，锁屏壁纸与统计界面立即生效；\n导航栏文字需重启 KOReader 后更新。"),
                                                    timeout = 4,
                                                })
                                            end,
                                        },
                                    },
                                },
                            }
                            UIManager:show(dialog)
                        end,
                    },
                    {
                        text = _("壁纸字体"),
                        sub_item_table = {
                            {
                                text = _("选择字体"),
                                callback = function()
                                    self:setCustomFont()
                                end,
                            },
                            {
                                text = _("恢复内置字体"),
                                callback = function()
                                    self.settings.font_name = ""
                                    self:saveSettings()
                                    UIManager:show(InfoMessage:new{ text = _("已切换为内置字体。"), timeout = 3 })
                                end,
                            },
                        },
                    },
                    {
                        text = _("壁纸语言"),
                        sub_item_table = {
                            {
                                text = _("简体中文"),
                                checked_func = function() return (self.settings.wallpaper_lang or "zh") == "zh" end,
                                callback = function()
                                    self.settings.wallpaper_lang = "zh"
                                    self:saveSettings()
                                    if not i18n then i18n = dofile(self.path .. "/i18n.lua") end
                                    i18n.clearCache()
                                    UIManager:show(InfoMessage:new{ text = _("壁纸语言已切换为简体中文。"), timeout = 3 })
                                end,
                            },
                            {
                                text = _("繁體中文（香港）"),
                                checked_func = function() return self.settings.wallpaper_lang == "zh-HK" end,
                                callback = function()
                                    self.settings.wallpaper_lang = "zh-HK"
                                    self:saveSettings()
                                    if not i18n then i18n = dofile(self.path .. "/i18n.lua") end
                                    i18n.clearCache()
                                    UIManager:show(InfoMessage:new{ text = _("壁紙語言已切換為繁體中文（香港）。"), timeout = 3 })
                                end,
                            },
                            {
                                text = _("English"),
                                checked_func = function() return self.settings.wallpaper_lang == "en" end,
                                callback = function()
                                    self.settings.wallpaper_lang = "en"
                                    self:saveSettings()
                                    if not i18n then i18n = dofile(self.path .. "/i18n.lua") end
                                    i18n.clearCache()
                                    UIManager:show(InfoMessage:new{ text = _("Wallpaper language switched to English."), timeout = 3 })
                                end,
                            },
                        },
                    },
                },
            },
            -- ===== 通用设置 =====
            {
                text = _("通用设置"),
                sub_item_table = {
                    {
                        text = _("仅生成壁纸"),
                        callback = function()
                            self:generate(false)
                        end,
                    },
                    {
                        text = _("休眠前自动刷新"),
                        checked_func = function()
                            return self.settings.auto_refresh_on_suspend
                        end,
                        callback = function()
                            self:toggleSetting("auto_refresh_on_suspend")
                            if self.settings.auto_refresh_on_suspend and self.settings.auto_set_screensaver then
                                self:_schedulePeriodicRefresh()
                            end
                        end,
                    },
                    {
                        text = _("自动设置 KOReader 休眠屏幕"),
                        checked_func = function()
                            return self.settings.auto_set_screensaver
                        end,
                        callback = function()
                            if self:isEnabled() then
                                self:disable({ quiet = false, source = "inkstain_menu" })
                            else
                                self:enable({ quiet = false, source = "inkstain_menu" })
                            end
                        end,
                    },
                    {
                        text = _("锁屏使用范围"),
                        sub_item_table = {
                            {
                                text = _("只在主页使用"),
                                checked_func = function()
                                    return self.settings.menu_scope == "home"
                                end,
                                callback = function()
                                    self:setScreensaverScope("home")
                                end,
                            },
                            {
                                text = _("主页和阅读界面都使用"),
                                checked_func = function()
                                    return self.settings.menu_scope == "both"
                                end,
                                callback = function()
                                    self:setScreensaverScope("both")
                                end,
                            },
                        },
                    },
                    {
                        text = _("软件更新"),
                        sub_item_table_func = function()
                            return self:updateSettingsMenu()
                        end,
                    },
                    {
                        text = _("自定义壁纸保存路径"),
                        callback = function()
                            self:setCustomWallpaperPath()
                        end,
                    },
                    {
                        text = _("仅使用自定义路径（关闭原生屏保）"),
                        checked_func = function()
                            return self.settings.wallpaper_save_only_custom and self:customOutputFile() ~= nil
                        end,
                        callback = function()
                            self.settings.wallpaper_save_only_custom = not self.settings.wallpaper_save_only_custom
                            self:saveSettings()
                            if self.settings.wallpaper_save_only_custom and self:customOutputFile() then
                                self:generate(true)
                                UIManager:show(InfoMessage:new{ text = _("已切换为仅自定义路径，并重新生成壁纸。"), timeout = 3 })
                            else
                                UIManager:show(InfoMessage:new{ text = _("已恢复：额外保存一份，原生屏保保留。"), timeout = 3 })
                            end
                        end,
                    },
                    {
                        text = _("显示输出路径"),
                        callback = function()
                            local msg = _("KOReader 屏保路径：\n") .. self.output_file
                            local custom = self:customOutputFile()
                            if custom then
                                msg = msg .. "\n\n" .. _("自定义保存路径：\n") .. custom
                            else
                                msg = msg .. "\n\n" .. _("自定义保存路径：未设置")
                            end
                            UIManager:show(InfoMessage:new{
                                text = msg,
                                timeout = 8,
                            })
                        end,
                    },
                },
            },
            -- ===== 加入内测 =====
            {
                text = _("加入内测"),
                callback = function()
                    self:showBetaDialog()
                end,
            },
            -- ===== 关于 =====
            {
                text = T(_("关于（v%1）"), PLUGIN_VERSION),
                callback = function()
                    UIManager:show(InfoMessage:new{
                        text = _("墨痕壁纸 v") .. PLUGIN_VERSION .. "\nDesign by Estela-Zelin84",
                        timeout = 6,
                    })
                end,
            },
        },
    }
end

-- ===== 导航栏入口注册 =====
-- 1. simpleui：QA.register 注册一个快捷动作，用户可在 simpleui 底部栏设置中
--    把"墨痕统计"加为 tab。
-- 2. KOReader Dispatcher：注册一个全局 action（"墨痕统计"），用户可在
--    「设置 → 手势」里把任意手势（轻扫/长按/双击等）绑到它，从而用手势
--    调出统计面板。该 action 不依赖 zenos / simpleui，二者都会自动识别。
-- 均用 pcall 保护：对应模块缺失时静默跳过，不影响墨痕本体。
function InkStain:_registerNavigationEntries()
    local brand = self.settings.brand_text
    if not brand or brand == "" then brand = "墨痕" end
    local entry_label = brand .. "统计"

    -- simpleui 快捷动作注册
    pcall(function()
        local ok_qa, QA = pcall(require, "features/sui_quickactions")
        if ok_qa and QA and type(QA.register) == "function" then
            -- 导航栏图标：使用去边距的墨痕 Logo（在 simpleui 图标框里占得更满，视觉上更大）
            local icon = (self.path or "") .. "/resources/inkstain_logo_nav.png"
            pcall(function()
                if lfs.attributes(icon, "mode") ~= "file" then
                    local ok_cfg, Config = pcall(require, "infra/sui_config")
                    if ok_cfg and Config and Config.ICON and Config.ICON.stats then
                        icon = Config.ICON.stats
                    end
                end
            end)
            QA.register{
                id = "inkstain_stats",
                label = entry_label,
                icon = icon,
                show_confirm = false,
                execute = function()
                    local inst = rawget(_G, "InkStainWallpaper")
                    if inst and type(inst.showStatsScreen) == "function" then
                        inst:showStatsScreen()
                    end
                end,
            }
            logger.info("[InkStain] simpleui 导航栏入口已注册")
        end
    end)

    -- KOReader 全局 Dispatcher 动作注册：供「设置 → 手势」及 ZenOS 导航栏「添加操作」绑定。
    -- 关键点：
    --   * general = true —— 与 ZenOS 自带动作结构一致（ZenOS 补丁过的 Dispatcher 选择器按
    --     general/reader 分区，缺此标志的动作在列表/添加流程中会被错误处理导致 KOReader 闪退）。
    --   * event = "InkStainShowStats" —— Dispatcher:execute 对 category="none" 的动作会
    --     调 UIManager:sendEvent(Event:new(event))。若不设 event，则 Event:new(nil) 被发出，
    --     无 handler 匹配，手势触发后什么也不会发生（不崩但不工作）。
    --     设了 event 后，KOReader 会在当前顶层 widget 的事件链中寻找 onInkStainShowStats
    --     handler；我们在文件底部定义了 InkStain:onInkStainShowStats() 来接收并调出统计面板。
    --   * 必须用「冒号」调用 registerAction，这是修「设置手势/快捷键闪退」的根因。
    pcall(function()
        local ok_disp, Dispatcher = pcall(require, "dispatcher")
        if ok_disp and Dispatcher and type(Dispatcher.registerAction) == "function" then
            Dispatcher:registerAction("inkstain_stats", {
                event = "InkStainShowStats",
                title = entry_label,
                category = "none",
                general = true,
            })
            logger.info("[InkStain] Dispatcher 入口已注册（手势/导航栏可调出统计面板）")
        end
    end)
end

-- ===== 墨痕阅读统计全屏界面 =====
-- 全新统计面板（非壁纸图）。复用 readStats() 数据与本地绘制工具。
-- 入口：simpleui QA / zenos Dispatcher / 本插件菜单（菜单项见 addToMainMenu）。

-- 在给定 Blitbuffer 上绘制"墨痕阅读统计"面板（全屏）。
-- 会在 self.stats_close_rect 写入右上角关闭键的屏幕坐标矩形，供 StatsScreen 注册触摸区。
-- renderStatsScreen 已移入 renderer.lua；下方事件入口保持不变


-- Dispatcher 手势/快捷键触发时由 Event:new("InkStainShowStats") 调入
function InkStain:onInkStainShowStats()
    self:showStatsScreen()
end

function InkStain:showStatsScreen()
    if not StatsScreen then StatsScreen = require("stats_screen") end
    -- 统计窗口默认“年”
    if not self.stats_range then self.stats_range = "year" end
    -- 全屏：直接用屏幕原生宽高，不做横竖交换，保证绘制坐标与触摸坐标（ges.pos）一致
    local w, h = Screen:getWidth(), Screen:getHeight()
    if w < 300 or h < 300 then w, h = 824, 1200 end
    local bb = Blitbuffer.new(w, h, Screen.bb:getType())
    self:renderStatsScreen(bb)
    local widget = StatsScreen:new{
        dimen = Geom:new{ x = 0, y = 0, w = w, h = h },
        plugin = self,
        bb = bb,
        close_rect = self.stats_close_rect,
    }
    UIManager:show(widget)
end

-- zenos Dispatcher 事件回调
function InkStain:onInkStainStats()
    self:showStatsScreen()
    return true
end

return InkStain
