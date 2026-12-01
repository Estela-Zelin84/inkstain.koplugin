--[[
墨痕壁纸 - 统计读取模块 (stats_reader.lua)
从 main.lua 拆出：KOReader 阅读统计数据库 / 觅阅云端缓存 / 书库进度 的读取逻辑。

拆分目的：这些方法仅在首次生成壁纸或打开统计面板时被调用，与插件生命周期无关。
移到独立模块后，KOReader 启动期不再解析这部分约 950 行代码，加快启动速度。

用法：local sr = require("stats_reader").new{
    DEFAULT_SETTINGS = DEFAULT_SETTINGS, HEATMAP_WEEKS = HEATMAP_WEEKS,
    dayStart = dayStart, dateKey = dateKey, shortDate = shortDate,
}
主文件用薄包装方法 self:readStats() 等转发到本模块，返回结构与行为完全一致。
--]]

local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local DataStorage = require("datastorage")

local M = {}

function M.new(deps)
    -- 注入依赖（原 main.lua 顶层 local）
    local DEFAULT_SETTINGS = deps.DEFAULT_SETTINGS
    local HEATMAP_WEEKS   = deps.HEATMAP_WEEKS
    local dayStart        = deps.dayStart
    local dateKey         = deps.dateKey
    local shortDate       = deps.shortDate
    local SQ3             -- 懒加载：sqlite3
    local LuaSettings     -- 懒加载：luasettings

    local S = {}
function S:getRange()
    local days = tonumber(self.settings.days) or DEFAULT_SETTINGS.days
    if days < 1 then days = 1 end
    local today = dayStart()
    local start_ts = today - (days - 1) * 86400
    local end_ts = today + 86400
    return start_ts, end_ts, days
end

--- 从 miuread.lua 获取书架进度信息
-- 觅阅通过 KOReader 打开书籍，阅读统计已写入 statistics.sqlite3，
-- 这里只需获取觅阅书架的进度（progress_local_percent）来补充 KOReader 统计结果
-- 数据来源（按优先级）：
--   1. shelf_cache.books（云端书架-书籍）
--   2. shelf_cache.mp（云端书架-公众号/漫画）
--   3. library（本地书库）：用户下载到本地的书籍元数据
-- 进度存储在 sessions[bookId] 中，优先级（对齐觅阅 v4.9.0 local_progress + 书架展示逻辑）：
--   pending.percent > pending_progress.progress > progress_local_percent
--   > local_position_snapshot.progress(safe) > verified_local_percent
--   > progress_upload_percent > progress_remote_percent > row.progress
--- 从 miuread.lua 读取微信读书阅读时长统计（云端同步数据）
-- 数据来源：觅阅插件的 home_weread_stats_cache（从微信读书 API 拉取后本地缓存）
-- 返回：{ has_data, total_seconds, daily = { date -> seconds }, books = { title, seconds } }
function S:readMiureadReadStats()
    local miuread_path = DataStorage:getSettingsDir() .. "/miuread.lua"
    local result = {
        has_data = false,
        total_seconds = 0,
        daily = {},          -- { "2026-08-27" -> seconds }
        books = {},          -- { { title, seconds } }
        read_days = 0,
    }
    if lfs.attributes(miuread_path, "mode") ~= "file" then
        return result
    end
    if not LuaSettings then LuaSettings = require("luasettings") end
    local ok_open, miuread_db = pcall(LuaSettings.open, LuaSettings, miuread_path)
    if not ok_open or not miuread_db then
        return result
    end

    local cache = miuread_db:readSetting("home_weread_stats_cache", nil)
    if type(cache) ~= "table" then
        return result
    end

    -- 缓存中按周期（weekly/monthly/annually/overall）存储
    -- 根据当前设置的天数选择最合适的周期
    local days = tonumber(self.settings.days) or DEFAULT_SETTINGS.days
    local period_data = nil

    -- 优先选择匹配的周期
    local weekly = type(cache.weekly) == "table" and cache.weekly or nil
    local monthly = type(cache.monthly) == "table" and cache.monthly or nil
    local annually = type(cache.annually) == "table" and cache.annually or nil
    local overall = type(cache.overall) == "table" and cache.overall or nil

    if days <= 7 and weekly and weekly.daily then
        period_data = weekly
    elseif days <= 31 and monthly and monthly.daily then
        period_data = monthly
    elseif annually and annually.daily then
        period_data = annually
    else
        period_data = overall
    end

    if not period_data then
        return result
    end

    result.has_data = true
    result.total_seconds = tonumber(period_data.total_seconds) or 0
    result.read_days = tonumber(period_data.read_days) or 0

    -- 解析每日数据（readTimes 格式：timestamp -> seconds）
    local read_times = type(period_data.readTimes) == "table" and period_data.readTimes or {}
    local daily_arr = type(period_data.daily) == "table" and period_data.daily or {}

    -- 从 daily 数组解析（更直观的格式）
    local function normalized_timestamp(key)
        local stamp = tonumber(key)
        if not stamp then return nil end
        -- 微信读书的时间戳可能是毫秒
        if stamp > 10000000000 then stamp = math.floor(stamp / 1000) end
        return stamp
    end

    if #daily_arr > 0 then
        for _, item in ipairs(daily_arr) do
            if type(item) == "table" then
                local stamp = normalized_timestamp(item.stamp)
                local secs = tonumber(item.seconds) or 0
                if stamp and secs >= 0 then
                    local date_str = os.date("%Y-%m-%d", stamp)
                    result.daily[date_str] = (result.daily[date_str] or 0) + secs
                end
            end
        end
    end

    -- 从 readTimes 解析（补充 daily 没有的数据）
    for key, value in pairs(read_times) do
        local stamp = normalized_timestamp(key)
        local secs = tonumber(value) or 0
        if stamp and secs >= 0 then
            local date_str = os.date("%Y-%m-%d", stamp)
            if not result.daily[date_str] then
                result.daily[date_str] = secs
            end
        end
    end

    -- 解析书籍排行 readLongest
    local rank = type(period_data.readLongest) == "table" and period_data.readLongest or {}
    for _, item in ipairs(rank) do
        if type(item) == "table" then
            local book_info = type(item.book) == "table" and item.book
                or (type(item.albumInfo) == "table" and item.albumInfo or nil)
            local title = tostring((book_info and book_info.title) or item.title or item.bookTitle or "")
            local secs = tonumber(item.readTime) or 0
            if title ~= "" and secs > 0 then
                table.insert(result.books, { title = title, seconds = secs })
            end
        end
    end

    return result
end

--- 从觅阅读取微信读书全年每日数据（热力图专用）
-- 返回 { "YYYY-MM-DD" -> seconds } 表
function S:readMiureadReadStatsYearly(start_ts, end_ts)
    local miuread_path = DataStorage:getSettingsDir() .. "/miuread.lua"
    local result = {}
    if lfs.attributes(miuread_path, "mode") ~= "file" then
        return result
    end
    if not LuaSettings then LuaSettings = require("luasettings") end
    local ok_open, miuread_db = pcall(LuaSettings.open, LuaSettings, miuread_path)
    if not ok_open or not miuread_db then
        return result
    end

    local cache = miuread_db:readSetting("home_weread_stats_cache", nil)
    if type(cache) ~= "table" then
        return result
    end

    -- 优先用 annually（年度数据），其次 overall（全部数据）
    local period_data = nil
    local annually = type(cache.annually) == "table" and cache.annually or nil
    local overall = type(cache.overall) == "table" and cache.overall or nil
    if annually and annually.daily then
        period_data = annually
    elseif overall and overall.daily then
        period_data = overall
    end

    if not period_data then
        return result
    end

    local function normalized_timestamp(key)
        local stamp = tonumber(key)
        if not stamp then return nil end
        if stamp > 10000000000 then stamp = math.floor(stamp / 1000) end
        return stamp
    end

    -- 从 daily 数组解析
    local daily_arr = type(period_data.daily) == "table" and period_data.daily or {}
    if #daily_arr > 0 then
        for _, item in ipairs(daily_arr) do
            if type(item) == "table" then
                local stamp = normalized_timestamp(item.stamp)
                local secs = tonumber(item.seconds) or 0
                if stamp and secs >= 0 and stamp >= start_ts and stamp < end_ts then
                    local date_str = os.date("%Y-%m-%d", stamp)
                    result[date_str] = (result[date_str] or 0) + secs
                end
            end
        end
    end

    -- 从 readTimes 解析（补充）
    local read_times = type(period_data.readTimes) == "table" and period_data.readTimes or {}
    for key, value in pairs(read_times) do
        local stamp = normalized_timestamp(key)
        local secs = tonumber(value) or 0
        if stamp and secs >= 0 and stamp >= start_ts and stamp < end_ts then
            local date_str = os.date("%Y-%m-%d", stamp)
            if not result[date_str] then
                result[date_str] = secs
            end
        end
    end

    return result
end

function S:readMiureadProgress()
    local miuread_path = DataStorage:getSettingsDir() .. "/miuread.lua"
    local result = {
        progress_map = {},        -- 原始标题 -> 进度
        normalized_map = {},      -- 规范化标题 -> 进度（用于模糊匹配）
        has_miuread = lfs.attributes(miuread_path, "mode") == "file",
        book_count = 0,
    }
    if not result.has_miuread then
        return result
    end
    if not LuaSettings then LuaSettings = require("luasettings") end
    local ok_open, miuread_db = pcall(LuaSettings.open, LuaSettings, miuread_path)
    if not ok_open or not miuread_db then
        logger.warn("墨痕壁纸：无法打开觅阅设置文件", tostring(miuread_db or "unknown"))
        return result
    end

    local shelf = miuread_db:readSetting("shelf_cache", nil)
    local library = miuread_db:readSetting("library", nil)
    local sessions = miuread_db:readSetting("sessions", nil)
    -- 仅读取，不调用 close()/flush()，避免重写觅阅设置文件造成数据竞争

    if type(sessions) ~= "table" then sessions = {} end
    if type(library) ~= "table" then library = {} end

    -- 辅助：规范化书名用于模糊匹配（去空格、去标点、统一大小写等）
    local function normalizeTitle(t)
        if not t then return "" end
        t = tostring(t)
        -- 去除所有空白字符
        t = t:gsub("%s+", "")
        -- 去除常见标点
        t = t:gsub("[%p%c　]", "")
        -- 全角转半角（常见符号）
        t = t:gsub("：", ":"):gsub("（", "("):gsub("）", ")")
        t = t:gsub("【", "["):gsub("】", "]"):gsub("《", ""):gsub("》", "")
        t = t:gsub("「", ""):gsub("」", ""):gsub("『", ""):gsub("』", "")
        return t:lower()
    end

    -- 辅助：从 session + row 中提取进度
    -- 对齐觅阅 v4.9.0 的 local_progress() 与书架展示 _decorate_rows() 逻辑：
    --   1. session.pending.percent          — 觅阅 local_progress 首选
    --   2. session.pending_progress.progress — 待上传进度快照（注意是 .progress 非 .percent）
    --   3. session.progress_local_percent    — 本地阅读进度（书架展示首选）
    --   4. session.local_position_snapshot.progress (safe) — 本地位置快照
    --   5. session.verified_local_percent    — 云端验证进度
    --   6. session.progress_upload_percent   — 上传中进度
    --   7. session.progress_remote_percent   — 远端进度
    --   8. row.progress                      — 书架/书库条目自带进度
    local function getProgress(session, row)
        session = type(session) == "table" and session or {}
        row = type(row) == "table" and row or {}
        local pending = type(session.pending) == "table" and session.pending or {}
        local pending_progress = type(session.pending_progress) == "table" and session.pending_progress or {}
        local snapshot = type(session.local_position_snapshot) == "table" and session.local_position_snapshot or {}
        -- local_position_snapshot 仅在 safe=true 时才采用（与觅阅书架展示一致）
        local snapshot_progress = (snapshot.safe == true) and tonumber(snapshot.progress) or nil
        local p = tonumber(pending.percent
            or pending_progress.progress
            or session.progress_local_percent
            or snapshot_progress
            or session.verified_local_percent
            or session.progress_upload_percent
            or session.progress_remote_percent
            or row.progress or 0) or 0
        -- 觅阅 book() 中 finished=true 或 progress>=100 均视为读完
        if row.finished == true or (tonumber(row.progress or 0) or 0) >= 100 then
            p = 100
        end
        return p
    end

    -- 辅助：将一本书加入进度表
    local function addBook(title, progress)
        if not title or title == "" or not progress or progress <= 0 then return end
        local p = math.min(100, math.max(0, progress))
        -- 精确标题映射
        if not result.progress_map[title] then
            result.progress_map[title] = p
            result.book_count = result.book_count + 1
        end
        -- 规范化标题映射（取最高进度）
        local norm = normalizeTitle(title)
        if norm ~= "" then
            if not result.normalized_map[norm] or result.normalized_map[norm] < p then
                result.normalized_map[norm] = p
            end
        end
    end

    -- 1. 从 shelf_cache（云端书架）读取
    local shelf_book_count = 0
    if type(shelf) == "table" then
        -- 收集所有书架分组：books（书籍）+ mp（公众号/漫画）
        local groups = {}
        if type(shelf.books) == "table" then
            table.insert(groups, shelf.books)
        end
        if type(shelf.mp) == "table" then
            table.insert(groups, shelf.mp)
        end
        -- 兼容旧格式：shelf 本身就是数组
        if #groups == 0 and #shelf > 0 and type(shelf[1]) == "table" and shelf[1].title then
            table.insert(groups, shelf)
        end

        for _, group in ipairs(groups) do
            for _, row in ipairs(group) do
                if type(row) == "table" then
                    -- 跳过流式加载占位条目（觅阅 stream 模式下未加载完的书目）
                    if row._stream_placeholder == true then
                        -- 占位条目跳过，等待后续加载完成后再读取
                    else
                        local book_id = tostring(row.bookId or row.book_id or "")
                        local session = (book_id ~= "") and (sessions[book_id] or {}) or {}
                        -- 觅阅 v4.9.0 的 book() 会从 row.bookInfo 或 row.book 中提取嵌套字段
                        local info = type(row.bookInfo) == "table" and row.bookInfo
                            or (type(row.book) == "table" and row.book or nil)
                        local title = (info and info.title) or row.title or ""
                        local progress = getProgress(session, row)
                        addBook(title, progress)
                        shelf_book_count = shelf_book_count + 1
                    end
                end
            end
        end
    end

    -- 2. 从 library（本地书库）读取
    --    补充 shelf_cache 中没有的本地下载书籍，或 stream 模式下书架不完整的情况
    --    觅阅 v4.9.0 的 LocalMetadata 会从 KOReader sidecar 中提取进度（percent_finished）
    --    并存入 library 条目的 progress 字段，这里一并读取
    local library_book_count = 0
    for id, row in pairs(library) do
        if type(row) == "table" then
            local book_id = tostring(row.book_id or id or "")
            local session = (book_id ~= "") and (sessions[book_id] or {}) or {}
            -- 觅阅 v4.9.0 的 book() 会从 row.bookInfo 或 row.book 中提取嵌套字段
            local info = type(row.bookInfo) == "table" and row.bookInfo
                or (type(row.book) == "table" and row.book or nil)
            local title = (info and info.title) or row.title or ""
            local progress = getProgress(session, row)
            -- 仅在精确标题未命中时补充（shelf 数据更权威）
            if title ~= "" and progress > 0 and not result.progress_map[title] then
                addBook(title, progress)
                library_book_count = library_book_count + 1
            end
        end
    end

    logger.info("墨痕壁纸：觅阅数据读取完成，书架", shelf_book_count,
        "本，本地库补充", library_book_count, "本，有效进度", result.book_count, "条")
    logger.dbg("墨痕壁纸：觅阅进度表", result.progress_map)
    return result
end

--- 匹配书名获取进度（精确匹配 + 规范化匹配 + 前缀匹配）
local function matchProgress(progress_data, title)
    if not title or title == "" then return nil end
    if not progress_data then return nil end

    local progress_map = progress_data.progress_map or progress_data
    local normalized_map = progress_data.normalized_map or nil

    -- 1. 精确匹配
    if progress_map[title] then
        return progress_map[title]
    end

    -- 2. 规范化匹配（去空格、标点后对比）
    if normalized_map then
        local function normalize(t)
            if not t then return "" end
            t = tostring(t):gsub("%s+", ""):gsub("[%p%c　]", "")
            t = t:gsub("：", ":"):gsub("（", "("):gsub("）", ")")
            t = t:gsub("【", "["):gsub("】", "]"):gsub("《", ""):gsub("》", "")
            t = t:gsub("「", ""):gsub("」", ""):gsub("『", ""):gsub("』", "")
            return t:lower()
        end
        local norm = normalize(title)
        if norm ~= "" and normalized_map[norm] then
            return normalized_map[norm]
        end
    end

    -- 3. 前缀/包含模糊匹配
    for shelf_title, shelf_progress in pairs(progress_map) do
        if shelf_title and title then
            local st, tt = tostring(shelf_title), tostring(title)
            -- 前缀匹配
            if #st >= 2 and #tt >= 2 then
                if st:sub(1, #tt) == tt or tt:sub(1, #st) == st then
                    return shelf_progress
                end
                -- 互相包含（短标题在长标题中）
                local short = #st < #tt and st or tt
                local long = #st >= #tt and st or tt
                if #short >= 3 and long:find(short, 1, true) then
                    return shelf_progress
                end
            end
        end
    end
    return nil
end

-- 标注/笔记统计（回退方案）：KOReader 把每本书的标注存在该书 docsettings 里，
-- 新版为 "annotations" 列表（高亮与笔记统一存放，item.drawer 存在即为一条标注，
-- item.note 非空即为笔记）；旧版为 "highlight" 表（按页分组）。
-- 注意：ReadHistory.hist 的条目只有 { time, file }，并没有 title 字段，
-- 所以必须用「文件名（去扩展名）」与书名做归一化比对，否则永远匹配不到、恒为 0。
-- 统计库 book 表的 highlights/notes 列可用时优先用库里的值，此函数仅作旧库回退。
local _anno_note_cache = {}
local function normalizeTitleKey(t)
    if not t then return "" end
    t = tostring(t):gsub("%s+", ""):gsub("[%p%c　]", "")
    return t:lower()
end

local function countAnnoNoteFromDocSettings(ds)
    local anno, note = 0, 0
    -- 新版：annotations 列表
    local ok_a, anns = pcall(function() return ds:readSetting("annotations") end)
    if ok_a and type(anns) == "table" and #anns > 0 then
        for _, item in ipairs(anns) do
            if type(item) == "table" and item.drawer then
                anno = anno + 1
                local n = item.note
                if n and tostring(n) ~= "" then note = note + 1 end
            end
        end
        return anno, note
    end
    -- 旧版：highlight 表（按页分组，值是该页的高亮数组）
    local ok_h, hl = pcall(function() return ds:readSetting("highlight") end)
    if ok_h and type(hl) == "table" then
        for _, page_hl in pairs(hl) do
            if type(page_hl) == "table" then
                for _, h in ipairs(page_hl) do
                    if type(h) == "table" then
                        anno = anno + 1
                        local n = h.note
                        if n and tostring(n) ~= "" then note = note + 1 end
                    end
                end
            end
        end
    end
    return anno, note
end

local function getBookAnnoNote(title)
    local key = normalizeTitleKey(title)
    if key == "" then return 0, 0 end
    if _anno_note_cache[key] then
        return _anno_note_cache[key].anno, _anno_note_cache[key].note
    end
    local anno, note = 0, 0
    local ok_rh, ReadHistory = pcall(require, "readhistory")
    if ok_rh and ReadHistory and type(ReadHistory.hist) == "table" then
        for _, entry in ipairs(ReadHistory.hist) do
            local file = entry and entry.file
            if file then
                local base = file:match("([^/\\]+)$") or ""
                local base_noext = base:gsub("%.[^%.]+$", "")
                local matched = normalizeTitleKey(base_noext) == key
                    or normalizeTitleKey(base) == key
                    or (entry.title and normalizeTitleKey(entry.title) == key)
                if matched then
                    local ok_ds, DocSettings = pcall(require, "docsettings")
                    if ok_ds and DocSettings then
                        local ok_open, ds = pcall(DocSettings.open, file)
                        if ok_open and ds then
                            local ok_c, ca, cn = pcall(countAnnoNoteFromDocSettings, ds)
                            if ok_c then anno, note = tonumber(ca) or 0, tonumber(cn) or 0 end
                        end
                    end
                    break
                end
            end
        end
    end
    _anno_note_cache[key] = { anno = anno, note = note }
    return anno, note
end

function S:readStats(range, force_heatmap, book_limit)
    -- 书单上限：统计界面可传更大的 book_limit；壁纸/默认沿用设置 top_n（封顶5）
    local book_cap = book_limit and math.max(1, math.floor(book_limit))
        or math.max(1, math.min(5, tonumber(self.settings.top_n) or DEFAULT_SETTINGS.top_n))

    local start_ts, end_ts, days
    if range == "week" then
        days = 7
    elseif range == "month" then
        days = 30
    elseif range == "year" then
        days = 365
    else
        -- 未指定 range：沿用原 getRange()（尊重 settings.days），保持壁纸行为不变
        start_ts, end_ts, days = self:getRange()
    end
    if range then
        local today = dayStart()
        start_ts = today - (days - 1) * 86400
        end_ts = today + 86400
    end
    local result = {
        start_ts = start_ts,
        end_ts = end_ts,
        days = days,
        books = {},
        daily = {},
        total_seconds = 0,
        total_pages = 0,
        book_count = 0,
        has_db = lfs.attributes(self.db_location, "mode") == "file",
    }

    for i = 1, days do
        local ts = start_ts + (i - 1) * 86400
        result.daily[i] = {
            date = dateKey(ts),
            label = shortDate(ts),
            seconds = 0,
        }
    end

    if not result.has_db then
        return result
    end

    if not SQ3 then SQ3 = require("lua-ljsqlite3/init") end
    local ok, conn = pcall(SQ3.open, self.db_location)
    if not ok or not conn then
        result.error = "无法打开统计数据库"
        return result
    end

    local ok_query, err = pcall(function()
        local daily_sql = string.format([[
            SELECT strftime('%%Y-%%m-%%d', start_time, 'unixepoch', 'localtime') AS day,
                   sum(duration) AS seconds,
                   count(DISTINCT page) AS pages
            FROM page_stat_data
            WHERE start_time >= %d AND start_time < %d
            GROUP BY day
            ORDER BY day;
        ]], start_ts, end_ts)
        local daily_rows = conn:exec(daily_sql)
        local by_day = {}
        if daily_rows then
            local days_col, seconds_col, pages_col = daily_rows[1] or {}, daily_rows[2] or {}, daily_rows[3] or {}
            for i, day in ipairs(days_col) do
                by_day[day] = {
                    seconds = tonumber(seconds_col[i]) or 0,
                    pages = tonumber(pages_col[i]) or 0,
                }
            end
        end
        for _, item in ipairs(result.daily) do
            if by_day[item.date] then
                item.seconds = by_day[item.date].seconds
                result.total_pages = result.total_pages + by_day[item.date].pages
            end
        end

        local total_sql = string.format([[
            SELECT sum(duration), count(DISTINCT id_book)
            FROM page_stat_data
            WHERE start_time >= %d AND start_time < %d;
        ]], start_ts, end_ts)
        local total_seconds, book_count = conn:rowexec(total_sql)
        result.total_seconds = tonumber(total_seconds) or 0
        result.book_count = tonumber(book_count) or 0

        local min_seconds = math.max(0, tonumber(self.settings.min_minutes) or 0) * 60
        local top_n = book_cap
        local books_sql = string.format([[
            SELECT b.title,
                   ifnull(b.authors, ''),
                   sum(p.duration) AS seconds,
                   count(DISTINCT p.page) AS read_pages,
                   max(ifnull(b.pages, 0)) AS pages,
                   max(p.start_time) AS last_time,
                   (SELECT MAX(ps.page) FROM page_stat_data ps WHERE ps.id_book = p.id_book) AS max_page
            FROM page_stat_data p
            JOIN book b ON b.id = p.id_book
            WHERE p.start_time >= %d AND p.start_time < %d
            GROUP BY p.id_book
            HAVING seconds >= %d
            ORDER BY seconds DESC, last_time DESC
            LIMIT %d;
        ]], start_ts, end_ts, min_seconds, top_n)
        local book_rows = conn:exec(books_sql)
        if book_rows then
            local titles = book_rows[1] or {}
            local authors = book_rows[2] or {}
            local seconds = book_rows[3] or {}
            local read_pages = book_rows[4] or {}
            local pages = book_rows[5] or {}
            local last_times = book_rows[6] or {}
            local max_pages_col = book_rows[7] or {}
            for i, title in ipairs(titles) do
                table.insert(result.books, {
                    title = title ~= "" and title or "未命名书籍",
                    authors = authors[i] ~= "" and authors[i] or "未知作者",
                    seconds = tonumber(seconds[i]) or 0,
                    read_pages = tonumber(read_pages[i]) or 0,
                    pages = tonumber(pages[i]) or 0,
                    max_page = tonumber(max_pages_col[i]) or 0,
                    last_time = tonumber(last_times[i]) or 0,
                    source = "koreader",
                })
            end
        end

        -- 标注/笔记数量：直接读统计库 book 表的 highlights/notes 两列，按书名建立映射。
        -- 说明：这两列由 KOReader statistics 插件维护（打开书籍/标注增删时同步，
        -- 见 readerannotation:getNumberOfHighlightsAndNotes 与 statistics 的 onAnnotationsModified）。
        -- 语义：highlights = 纯标注（无笔记）条数，notes = 带笔记的条数，
        -- 因此面板「标注」= highlights + notes，「笔记」= notes（与 KOReader 自带统计口径一致）。
        -- 这里查全库（不限于统计窗口），这样觅阅/微信读书来源的书单也能按书名匹配到。
        -- 单独 pcall 执行：极旧的统计库可能没有这两列，失败时不影响主书单（后面走 docsettings 回退）。
        pcall(function()
            local anno_sql = [[
                SELECT title,
                       max(ifnull(highlights, 0)),
                       max(ifnull(notes, 0))
                FROM book
                GROUP BY title;
            ]]
            local anno_rows = conn:exec(anno_sql)
            if anno_rows then
                local a_titles = anno_rows[1] or {}
                local a_hl = anno_rows[2] or {}
                local a_nt = anno_rows[3] or {}
                local by_title = {}
                for i, t in ipairs(a_titles) do
                    local k = normalizeTitleKey(t)
                    if k ~= "" then
                        local n = tonumber(a_nt[i]) or 0
                        by_title[k] = {
                            anno = (tonumber(a_hl[i]) or 0) + n,
                            note = n,
                        }
                    end
                end
                result.anno_note_by_title = by_title
            end
        end)

        -- 按书名去重聚合：同一本书可能在 KOReader 中有多个 id（多副本/反复导入）
        -- 合并规则：时长相加、页数取最大、进度页取最大、最后阅读时间取最新
        do
            local dedup = {}
            local order = {}
            for _, b in ipairs(result.books) do
                local key = b.title
                if dedup[key] then
                    local existing = dedup[key]
                    existing.seconds = existing.seconds + b.seconds
                    existing.read_pages = existing.read_pages + b.read_pages
                    existing.pages = math.max(existing.pages, b.pages)
                    existing.max_page = math.max(existing.max_page, b.max_page)
                    -- 保留最新的 last_time（SQL 已经按 seconds+last_time 排序，
                    -- 这里简单比较即可，不影响最终排序）
                    if b.last_time and (not existing.last_time or b.last_time > existing.last_time) then
                        existing.last_time = b.last_time
                    end
                else
                    dedup[key] = b
                    order[#order + 1] = key
                end
            end
            -- 重建 books 数组（保持原排序的总时长优先逻辑，
            -- 但合并后需要重新按总时长排序，因为合并后顺序可能变化）
            result.books = {}
            for _, key in ipairs(order) do
                result.books[#result.books + 1] = dedup[key]
            end
            -- 重新按阅读时长降序排列
            table.sort(result.books, function(a, b)
                if a.seconds ~= b.seconds then
                    return a.seconds > b.seconds
                end
                return (a.last_time or 0) > (b.last_time or 0)
            end)
            -- 更新 book_count（去重后的真实数量）
            result.book_count = #result.books
        end
    end)

    conn:close()
    if not ok_query then
        result.error = tostring(err)
        logger.warn("墨痕壁纸：读取统计数据失败：", err)
    end

    local source = self.settings.data_source or "koreader"
    if source == "miuread" or source == "both" then
        local miuread_data = self:readMiureadProgress()
        result.has_miuread = miuread_data.has_miuread

        -- 读取微信读书云端阅读时长统计
        local weread_stats = self:readMiureadReadStats()

        local matched = 0
        if source == "miuread" then
            -- 觅阅数据源：使用微信读书云端统计（时长/书单/每日数据）+ 觅阅进度
            result.data_source_key = "miuread"
            if weread_stats.has_data then
                -- 用微信读书云端数据替换总时长和每日数据
                result.total_seconds = weread_stats.total_seconds
                result.read_days = weread_stats.read_days or result.read_days
                -- 替换每日数据
                if weread_stats.daily and next(weread_stats.daily) then
                    for _, item in ipairs(result.daily) do
                        item.seconds = weread_stats.daily[item.date] or 0
                    end
                end
                -- 替换书单用微信读书 readLongest 排行
                if #weread_stats.books > 0 then
                    result.books = {}
                    local top_n = book_cap
                    local seen_titles = {}
                    for i, book in ipairs(weread_stats.books) do
                        if i > top_n then break end
                        local found_progress = matchProgress(miuread_data, book.title)
                        table.insert(result.books, {
                            title = book.title,
                            authors = "",
                            seconds = book.seconds,
                            read_pages = 0,
                            pages = 0,
                            max_page = 0,
                            last_time = 0,
                            progress = found_progress and found_progress or 0,
                            source = "miuread",
                        })
                        seen_titles[book.title] = true
                    end
                    result.book_count = #weread_stats.books
                    -- 微信读书书单不足时，用觅阅进度表补充
                    logger.info("墨痕壁纸：微信读书书单", #weread_stats.books, "本，top_n", top_n,
                        "，进度表", miuread_data.book_count, "条，需补充", math.max(0, top_n - #result.books), "本")
                    if #result.books < top_n and miuread_data.progress_map then
                        -- 把觅阅进度表按进度排序
                        local prog_list = {}
                        for title, prog in pairs(miuread_data.progress_map) do
                            if not seen_titles[title] and prog > 0 then
                                table.insert(prog_list, { title = title, progress = prog })
                            end
                        end
                        table.sort(prog_list, function(a, b) return a.progress > b.progress end)
                        for _, pb in ipairs(prog_list) do
                            if #result.books >= top_n then break end
                            table.insert(result.books, {
                                title = pb.title,
                                authors = "",
                                seconds = 0,
                                read_pages = 0,
                                pages = 0,
                                max_page = 0,
                                last_time = 0,
                                progress = pb.progress,
                                source = "miuread",
                            })
                        end
                    end
                    logger.info("墨痕壁纸：补充后书单", #result.books, "本")
                end
                -- 进度匹配
                for _, b in ipairs(result.books) do
                    local found = matchProgress(miuread_data, b.title)
                    if found and found > 0 then
                        b.progress = found
                        b.source = "miuread"
                        matched = matched + 1
                    end
                end
            else
                -- 没有微信读书数据时回退到本地统计 + 觅阅进度
                for _, b in ipairs(result.books) do
                    local found = matchProgress(miuread_data, b.title)
                    if found and found > 0 then
                        b.progress = found
                        b.source = "miuread"
                        matched = matched + 1
                    end
                end
            end
        elseif source == "both" then
            -- 混合模式：时长取本地和云端的较大值（微信读书云端可能包含其他设备）
            -- 进度优先用觅阅的，书单以本地为主
            result.data_source_key = "both"
            if weread_stats.has_data and weread_stats.total_seconds > result.total_seconds then
                result.total_seconds = weread_stats.total_seconds
                -- 每日数据也合并：取较大值
                if weread_stats.daily and next(weread_stats.daily) then
                    for _, item in ipairs(result.daily) do
                        local wr_secs = weread_stats.daily[item.date] or 0
                        if wr_secs > item.seconds then
                            item.seconds = wr_secs
                        end
                    end
                end
            end
            for _, b in ipairs(result.books) do
                local found = matchProgress(miuread_data, b.title)
                if found and found > 0 then
                    b.progress = found
                    matched = matched + 1
                end
            end
        end
        -- 统一兜底：任何分支书单仍为空且觅阅进度表有数据时，从进度表补充
        if #result.books == 0 and miuread_data and miuread_data.progress_map then
            logger.info("墨痕壁纸：书单仍为空，从觅阅进度表兜底补充")
            local top_n = book_cap
            local prog_list = {}
            for title, prog in pairs(miuread_data.progress_map) do
                if prog > 0 then
                    table.insert(prog_list, { title = title, progress = prog })
                end
            end
            table.sort(prog_list, function(a, b) return a.progress > b.progress end)
            for _, pb in ipairs(prog_list) do
                if #result.books >= top_n then break end
                table.insert(result.books, {
                    title = pb.title,
                    authors = "",
                    seconds = 0,
                    read_pages = 0,
                    pages = 0,
                    max_page = 0,
                    last_time = 0,
                    progress = pb.progress,
                    source = "miuread",
                })
            end
            result.book_count = #prog_list
        end
        logger.info("墨痕壁纸：觅阅进度匹配", matched, "/", #result.books, "本",
            weread_stats.has_data and ("（微信读书时长" .. tostring(math.floor(weread_stats.total_seconds / 60)) .. "分钟）") or "")
    else
        result.data_source_key = "koreader"
    end

    local top_n = book_cap
    while #result.books > top_n do
        table.remove(result.books)
    end

    -- 生成热力图数据：区间与当前统计窗口（周/月/年）对齐，起始日对齐到周一
    if (self.settings.chart_mode == "heatmap" or force_heatmap) and result.has_db then
        local heat_end = dayStart(result.end_ts - 1) + 86400  -- 包含结束当天
        -- 起始日对齐到周一，保证第一列是完整的一周
        -- 壁纸（range=nil）沿用 HEATMAP_WEEKS（26 周）；统计界面（显式 range）跟随所选窗口
        local raw_start = heat_end - HEATMAP_WEEKS * 7 * 86400
        if range then raw_start = result.start_ts end
        local raw_wday = os.date("*t", raw_start).wday  -- 1=周日, 2=周一 ...
        local heat_start = raw_start - ((raw_wday + 5) % 7) * 86400  -- 回退到周一
        local heat_days = math.floor((heat_end - heat_start) / 86400 + 0.5)
        if heat_days < 7 then heat_days = 7 end
        local heat_daily = {}
        for i = 1, heat_days do
            local ts = heat_start + (i - 1) * 86400
            heat_daily[i] = {
                date = dateKey(ts),
                ts = ts,
                seconds = 0,
            }
        end
        -- 从 KOReader 统计读取热力图区间数据
        local ok_heat, err_heat = pcall(function()
            if not SQ3 then SQ3 = require("lua-ljsqlite3/init") end
            local h_conn = SQ3.open(self.db_location)
            local heat_sql = string.format([[
                SELECT strftime('%%Y-%%m-%%d', start_time, 'unixepoch', 'localtime') AS day,
                       sum(duration) AS seconds
                FROM page_stat_data
                WHERE start_time >= %d AND start_time < %d
                GROUP BY day;
            ]], heat_start, heat_end)
            local heat_rows = h_conn:exec(heat_sql)
            if heat_rows then
                local h_days = heat_rows[1] or {}
                local h_secs = heat_rows[2] or {}
                local h_map = {}
                for i, d in ipairs(h_days) do
                    h_map[d] = tonumber(h_secs[i]) or 0
                end
                for _, item in ipairs(heat_daily) do
                    item.seconds = h_map[item.date] or 0
                end
            end
            h_conn:close()
        end)
        -- 合并微信读书全年数据（如果有）
        if source == "miuread" or source == "both" then
            local wr_heat = self:readMiureadReadStatsYearly(heat_start, heat_end)
            if wr_heat and next(wr_heat) then
                for _, item in ipairs(heat_daily) do
                    local wr_secs = wr_heat[item.date] or 0
                    if source == "miuread" then
                        item.seconds = wr_secs
                    elseif wr_secs > item.seconds then
                        item.seconds = wr_secs
                    end
                end
            end
        end
        result.heatmap_daily = heat_daily
        result.heatmap_start = heat_start
        result.heatmap_end = heat_end
    end

    -- 为每本书补充标注/笔记数量：
    --   1) 优先用统计库 book 表的 highlights/notes（readStats 里已按书名建好映射，与书单同源、最可靠）；
    --   2) 统计库里没有该书名（或旧库没有这两列）时，回退去读 ReadHistory + docsettings。
    --      回退路径有磁盘 I/O，只在缓存未命中时才走。
    local anno_by_title = result.anno_note_by_title or {}
    for _, b in ipairs(result.books) do
        local m = anno_by_title[normalizeTitleKey(b.title)]
        if m then
            b.anno_count = m.anno
            b.note_count = m.note
        else
            local a, n = getBookAnnoNote(b.title)
            b.anno_count = a
            b.note_count = n
        end
    end

    return result
end

-- 字体对象缓存：避免每次绘制文字都重新走“自定义→basename→内置→系统”的回退链
-- （尤其是内置 24MB 字体，重复加载很慢）。键为 “字体名@字号”，切换字体/字号后自动按新键重取。
local _font_cache = {}

    return S
end

return M
