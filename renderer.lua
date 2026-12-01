--[[
墨痕壁纸 - 渲染绘制模块 (renderer.lua)
从 main.lua 拆出：壁纸与统计面板的全部 Blitbuffer 绘制逻辑。

拆分目的：这些函数仅在首次生成壁纸或打开统计面板时被调用。
移到独立模块后，KOReader 启动期不再解析这部分约 1050 行代码（含 24MB 字体渲染路径），
显著加快启动速度并降低启动期内存占用。

用法：local r = require("renderer").new{ ...deps... }
主文件用薄包装方法 self:buildPng()/self:renderStatsScreen() 等转发，行为完全一致。
--]]

local Blitbuffer = require("ffi/blitbuffer")
local FontList = require("fontlist")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local Screen = require("device").screen

local M = {}

function M.new(deps)
    -- 注入依赖（原 main.lua 顶层 local / helper）
    local DEFAULT_SETTINGS     = deps.DEFAULT_SETTINGS
    local HEATMAP_WEEKS        = deps.HEATMAP_WEEKS
    local PLUGIN_FONT_NAME     = deps.PLUGIN_FONT_NAME
    local truncate             = deps.truncate
    local formatDuration       = deps.formatDuration
    local ensureDir            = deps.ensureDir
    local cleanupImageFilesInDir = deps.cleanupImageFilesInDir
    local _active_font_name    = ""
    local CODE128_PATTERNS = {
        "212222","222122","222221","121223","121322","131222","122213","122312","132212","221213",
        "221312","231212","112232","122132","122231","113222","123122","123221","223211","221132",
        "221231","213212","223112","312131","311222","321122","321221","312212","322112","322211",
        "212123","212321","232121","111323","131123","131321","112313","132113","132311","211313",
        "231113","231311","112133","112331","132131","113123","113321","133121","313121","211331",
        "231131","213113","213311","213131","311123","311321","331121","312113","312311","332111",
        "314111","221411","431111","111224","111422","121124","121421","141122","141221","112214",
        "112412","122114","122411","142112","142211","241211","221114","413111","241112","134111",
        "111242","121142","121241","114212","124112","124211","411212","421112","421211","212141",
        "214121","412121","111143","111341","131141","114113","114311","411113","411311","113141",
        "114131","311141","411131","211412","211214","211232","2331112",
    }
    -- 懒加载 UI 模块（模块内部独立持有，不依赖主文件）
    local T, i18n, Font, RenderImage, TextWidget, TextBoxWidget, ImageWidget

    local R = {}
-- 字体对象缓存：避免每次绘制文字都重新走“自定义→basename→内置→系统”的回退链
-- （尤其是内置 24MB 字体，重复加载很慢）。键为 “字体名@字号”，切换字体/字号后自动按新键重取。
local _font_cache = {}

local function getFontFace(size, font_name)
    if not Font then Font = require("ui/font") end
    local sz = math.max(8, math.floor(size))
    local fname = font_name or _active_font_name
    local cache_key = (fname or "") .. "@" .. sz
    local cached = _font_cache[cache_key]
    if cached ~= nil then
        return cached  -- 命中缓存（含 nil：极端加载失败时不再反复回退/打日志）
    end
    local face
    -- 优先使用用户自定义字体
    if fname and fname ~= "" then
        -- Font:getFace 支持字体族名（如 "Noto Sans CJK SC"）或文件名（如 "NotoSansCJKsc-Regular.otf"）
        -- 不支持完整文件路径，如果传入路径则提取文件名
        local ok_face, f = pcall(Font.getFace, Font, fname, sz)
        if ok_face and f then
            face = f
        else
            -- 尝试从路径提取文件名
            local basename = fname:match("([^/]+)$")
            if basename and basename ~= fname then
                local ok2, f2 = pcall(Font.getFace, Font, basename, sz)
                if ok2 and f2 then face = f2 end
            end
        end
        if not face then
            logger.warn("墨痕壁纸：自定义字体加载失败，回退到内置字体", fname)
        end
    end
    -- 回退到内置字体
    if not face then
        local font_dest = FontList.fontdir .. "/" .. PLUGIN_FONT_NAME
        if lfs.attributes(font_dest, "mode") == "file" then
            local ok_builtin, face_builtin = pcall(Font.getFace, Font, PLUGIN_FONT_NAME, sz)
            if ok_builtin and face_builtin then face = face_builtin end
        end
    end
    -- 最终回退到系统字体
    if not face then
        local ok_sys, face_sys = pcall(Font.getFace, Font, "cfont", sz)
        if ok_sys and face_sys then face = face_sys end
    end
    _font_cache[cache_key] = face
    return face
end

local function drawText(bb, text, x, y, size, bold, max_width, align, color)
    if not TextWidget then TextWidget = require("ui/widget/textwidget") end
    local face = getFontFace(size)
    if not face then
        -- 字体加载失败，返回空尺寸，避免崩溃
        return { w = 0, h = 0 }
    end
    local widget = TextWidget:new{
        text = tostring(text or ""),
        face = face,
        bold = bold and true or false,
        fgcolor = color or Blitbuffer.COLOR_BLACK,
        max_width = max_width,
    }
    widget:updateSize()
    local draw_x = math.floor(x)
    if align == "right" then
        draw_x = math.floor(x - widget:getSize().w)
    elseif align == "center" then
        draw_x = math.floor(x - widget:getSize().w / 2)
    end
    widget:paintTo(bb, draw_x, math.floor(y))
    local widget_size = widget:getSize()
    if widget.free then widget:free() end
    return widget_size
end

-- 静态 Logo 解码缓存：路径+尺寸相同的图只解码一次，后续渲染直接复用 Blitbuffer，
-- 避免每次生成壁纸/统计面板都重新解码 PNG（省 CPU、减少临时内存分配）。
-- 注意：缓存的 image 由本模块持有，绝不 free；ImageWidget 仅负责把它贴到目标 bb。
local _logo_image_cache = {}

local function drawImage(bb, path, x, y, size)
    if not RenderImage then RenderImage = require("ui/renderimage") end
    if not ImageWidget then ImageWidget = require("ui/widget/imagewidget") end
    local key = path .. "@" .. tostring(size)
    local image = _logo_image_cache[key]
    if not image then
        local ok, img = pcall(RenderImage.renderImageFile, RenderImage, path, false, size, size)
        if not (ok and img) then return false end
        image = img
        _logo_image_cache[key] = img
    end
    -- 用 ImageWidget 绘制：透明像素会按 alpha 与底图（白底）混合，
    -- 避免直接 blitFrom 在墨水屏上把透明区域填成黑色。
    -- 关键：必须显式传 image_disposable = false。
    -- ImageWidget 的 image_disposable 默认为 true，其 free() 会释放我们传入的 Blitbuffer；
    -- 而这个 Blitbuffer 是 _logo_image_cache 中的复用缓存。一旦被释放，下一次生成壁纸
    -- 再取出来绘制就是 use-after-free（读到已释放/被复用的内存），表现为
    -- 「二维码/Logo 第一次正常，之后随机消失或变成花屏」。
    local widget = ImageWidget:new{ image = image, alpha = true, image_disposable = false }
    widget:paintTo(bb, math.floor(x), math.floor(y))
    if widget.free then widget:free() end
    return true
end

local function drawBoxText(bb, text, x, y, width, size, bold, align, fg, bg)
    fg = fg or Blitbuffer.COLOR_BLACK
    bg = bg or Blitbuffer.COLOR_WHITE
    if not TextBoxWidget then TextBoxWidget = require("ui/widget/textboxwidget") end
    local widget = TextBoxWidget:new{
        text = tostring(text or ""),
        face = getFontFace(size),
        bold = bold and true or false,
        fgcolor = fg,
        bgcolor = bg,
        width = math.floor(width),
        alignment = align or "left",
        height_overflow_show_ellipsis = true,
    }
    widget:paintTo(bb, math.floor(x), math.floor(y))
    if widget.free then widget:free() end
end

local function drawRect(bb, x, y, w, h, color)
    bb:paintRect(math.floor(x), math.floor(y), math.max(1, math.floor(w)), math.max(1, math.floor(h)), color or Blitbuffer.COLOR_BLACK)
end

local function drawLine(bb, x1, y1, x2, y2, width, color)
    x1, y1, x2, y2 = math.floor(x1), math.floor(y1), math.floor(x2), math.floor(y2)
    width = math.max(1, math.floor(width or 1))
    local dx = math.abs(x2 - x1)
    local sx = x1 < x2 and 1 or -1
    local dy = -math.abs(y2 - y1)
    local sy = y1 < y2 and 1 or -1
    local err = dx + dy
    while true do
        drawRect(bb, x1, y1, width, width, color)
        if x1 == x2 and y1 == y2 then break end
        local e2 = 2 * err
        if e2 >= dy then
            err = err + dy
            x1 = x1 + sx
        end
        if e2 <= dx then
            err = err + dx
            y1 = y1 + sy
        end
    end
end

local function drawFrame(bb, x, y, w, h, width, color)
    width = math.max(1, math.floor(width or 1))
    drawRect(bb, x, y, w, width, color)
    drawRect(bb, x, y + h - width, w, width, color)
    drawRect(bb, x, y, width, h, color)
    drawRect(bb, x + w - width, y, width, h, color)
end

-- 伪随机数生成器（基于种子，保证同一天污渍一致）
local function seededRandom(seed)
    local state = seed % 2147483647
    if state <= 0 then state = state + 2147483646 end
    return function()
        state = (state * 16807) % 2147483647
        return (state - 1) / 2147483646
    end
end

-- 墨水污渍效果（墨点聚集版）
-- 用大量小墨点聚集形成自然的污渍形态，全部是 1-3px 小方块，性能好
local function drawInkStains(bb, w, h, seed, intensity)
    intensity = intensity or 1.0
    local rand = seededRandom(seed)
    local scale = math.min(w / 600, h / 800) * intensity

    -- 在指定区域内生成一团墨点
    local function makeStainCluster(cx, cy, radius, density)
        for i = 1, density do
            -- 极坐标随机分布，越靠近中心越密集
            local angle = rand() * math.pi * 2
            local r_norm = rand()
            -- 用平方根让点更集中在中心（高斯近似）
            local dist = math.sqrt(r_norm) * radius
            local px = cx + math.cos(angle) * dist
            local py = cy + math.sin(angle) * dist

            -- 点的大小：中心大，边缘小
            local size_factor = 1 - dist / radius
            local size = 1
            if size_factor > 0.7 then
                size = 2 + math.floor(rand() * 2) -- 2-3px
            elseif size_factor > 0.4 then
                size = 1 + math.floor(rand() * 2) -- 1-2px
            else
                size = 1
            end
            size = math.max(1, math.floor(size * scale))

            if px >= 0 and px < w and py >= 0 and py < h then
                drawRect(bb, px, py, size, size, Blitbuffer.COLOR_BLACK)
            end
        end
    end

    -- 4-5 个主要污渍团
    local stain_count = 4 + math.floor(rand() * 2)
    for s = 1, stain_count do
        local cx, cy
        local region = math.floor(rand() * 6)
        if region == 0 then
            cx = rand() * w * 0.18
            cy = rand() * h * 0.12
        elseif region == 1 then
            cx = w * 0.82 + rand() * w * 0.18
            cy = rand() * h * 0.15
        elseif region == 2 then
            cx = rand() * w * 0.15
            cy = h * 0.78 + rand() * h * 0.22
        elseif region == 3 then
            cx = w * 0.82 + rand() * w * 0.18
            cy = h * 0.72 + rand() * h * 0.28
        elseif region == 4 then
            cx = rand() * w * 0.05
            cy = h * 0.35 + rand() * h * 0.3
        else
            cx = w * 0.95 + rand() * w * 0.05
            cy = h * 0.3 + rand() * h * 0.4
        end

        local radius = math.max(10, (25 + rand() * 35) * scale)
        local density = math.floor(80 + rand() * 80) -- 每团 80-160 个点
        makeStainCluster(cx, cy, radius, density)

        -- 每团旁边加 2-3 个小副团
        local sub_clusters = 2 + math.floor(rand() * 2)
        for sc = 1, sub_clusters do
            local angle = rand() * math.pi * 2
            local dist = radius * (0.9 + rand() * 1.3)
            local scx = cx + math.cos(angle) * dist
            local scy = cy + math.sin(angle) * dist
            local sr = radius * (0.25 + rand() * 0.35)
            local sd = math.floor(20 + rand() * 25)
            makeStainCluster(scx, scy, sr, sd)
        end

        -- 飞溅小点（更远更散）
        local splash = 15 + math.floor(rand() * 15)
        for sp = 1, splash do
            local angle = rand() * math.pi * 2
            local dist = radius * (1.3 + rand() * 2.2)
            local sx = cx + math.cos(angle) * dist
            local sy = cy + math.sin(angle) * dist
            local ss = math.max(1, math.floor(rand() * 2 + 0.5))
            if sx >= 0 and sx < w and sy >= 0 and sy < h then
                drawRect(bb, sx, sy, ss, ss, Blitbuffer.COLOR_BLACK)
            end
        end
    end

    -- 全图稀疏散点
    local dust = 30 + math.floor(rand() * 30)
    for d = 1, dust do
        local dx = rand() * w
        local dy = rand() * h
        drawRect(bb, dx, dy, 1, 1, Blitbuffer.COLOR_BLACK)
    end
end

local function drawPseudoQR(bb, x, y, size, seed)
    size = math.floor(size)
    local cells = 21
    local cell = math.max(1, math.floor(size / cells))
    local actual = cell * cells
    drawRect(bb, x, y, actual, actual, Blitbuffer.COLOR_WHITE)
    local function finder(fx, fy)
        drawRect(bb, x + fx * cell, y + fy * cell, 7 * cell, 7 * cell, Blitbuffer.COLOR_BLACK)
        drawRect(bb, x + (fx + 1) * cell, y + (fy + 1) * cell, 5 * cell, 5 * cell, Blitbuffer.COLOR_WHITE)
        drawRect(bb, x + (fx + 2) * cell, y + (fy + 2) * cell, 3 * cell, 3 * cell, Blitbuffer.COLOR_BLACK)
    end
    finder(0, 0)
    finder(14, 0)
    finder(0, 14)
    seed = tostring(seed or os.time())
    for row = 0, cells - 1 do
        for col = 0, cells - 1 do
            local in_finder = (row < 7 and col < 7) or (row < 7 and col >= 14) or (row >= 14 and col < 7)
            if not in_finder then
                local s = seed:byte((row + col) % #seed + 1) or 1
                if ((row * 7 + col * 11 + s) % 5) < 2 then
                    drawRect(bb, x + col * cell, y + row * cell, cell, cell, fg)
                end
            end
        end
    end
end

local function code128Patterns(data)
    data = tostring(data or "")
    if data == "" then data = os.date("%Y%m%d") end
    local codes = { 104 } -- Start Code B
    local checksum = 104
    for i = 1, #data do
        local b = data:byte(i)
        if b < 32 or b > 126 then b = 63 end
        local value = b - 32
        codes[#codes + 1] = value
        checksum = checksum + value * i
    end
    codes[#codes + 1] = checksum % 103
    codes[#codes + 1] = 106
    return codes
end

-- 仿 Simple UI 的 5 级灰阶：0 无阅读（白色/空心），1-4 阅读量递增颜色渐深
-- 数值为“黑度”，越大越深，在墨水屏上更接近 GitHub 贡献图习惯
local HEATMAP_LEVEL_GRAY = { 0.16, 0.34, 0.52, 0.70, 0.90 }
local HEATMAP_BORDER_GRAY = 0.85
local function heatmapLevelColor(level)
    if level == 0 then return Blitbuffer.COLOR_WHITE end
    if Blitbuffer.gray then
        return Blitbuffer.gray(HEATMAP_LEVEL_GRAY[level + 1] or HEATMAP_LEVEL_GRAY[1])
    end
    -- 兼容旧版 KOReader：没有 gray() 时退回黑色
    return Blitbuffer.COLOR_BLACK
end
local heatmapBorderColor = (Blitbuffer.gray and Blitbuffer.gray(HEATMAP_BORDER_GRAY)) or Blitbuffer.COLOR_BLACK

--- 绘制阅读热力图（仿 Simple UI 灰阶风格，最近 HEATMAP_WEEKS 周）
-- daily_data: 数组，每项 { ts, seconds }，从早到晚排列
-- 返回实际绘制高度
local function drawHeatmap(bb, daily_data, x, y, width, height)
    if not daily_data or #daily_data == 0 then return 0 end

    local days = #daily_data  -- 365
    local weeks = math.ceil(days / 7)  -- ~53

    -- 计算方块大小和间距
    local gap = 2
    local cell_size = math.floor((height - gap * 6) / 7)
    if cell_size < 2 then cell_size = 2 end
    local total_h = cell_size * 7 + gap * 6

    -- 根据宽度计算 cell_size（确保水平方向也合适）
    local cell_size_w = math.floor((width - gap * (weeks - 1)) / weeks)
    if cell_size_w < cell_size then
        cell_size = math.max(2, cell_size_w)
        total_h = cell_size * 7 + gap * 6
    end
    local total_w = cell_size * weeks + gap * (weeks - 1)

    -- 找出第一天是周几（0=周一, 6=周日）
    local first_ts = daily_data[1].ts
    local first_wday = os.date("*t", first_ts).wday  -- 1=周日, 7=周六
    -- 转为 0=周一 ... 6=周日
    local first_day_idx = (first_wday + 5) % 7

    -- 找最大秒数用于分级，用 90 分位避免极端值拉平
    local max_sec = 1
    local sorted_secs = {}
    for _, d in ipairs(daily_data) do
        if d.seconds > 0 then
            table.insert(sorted_secs, d.seconds)
        end
    end
    table.sort(sorted_secs)
    if #sorted_secs > 0 then
        local p90_idx = math.max(1, math.floor(#sorted_secs * 0.9))
        max_sec = math.max(60, sorted_secs[p90_idx])
    end

    -- 5 级分级：按 busiest 的 25/50/75/100% 切分（与 Simple UI 一致）
    local function getLevel(secs)
        if secs <= 0 or max_sec <= 0 then return 0 end
        local ratio = secs / max_sec
        if ratio <= 0.25 then return 1 end
        if ratio <= 0.50 then return 2 end
        if ratio <= 0.75 then return 3 end
        return 4
    end

    -- 绘制单个格子：1px 深灰边框 + 内部按阅读等级填充灰度
    local function drawCell(cx, cy, level)
        if cell_size <= 2 then
            -- 极小格子直接填充，不做边框
            drawRect(bb, cx, cy, cell_size, cell_size, heatmapLevelColor(level))
            return
        end
        drawFrame(bb, cx, cy, cell_size, cell_size, 1, heatmapBorderColor)
        if level > 0 then
            drawRect(bb, cx + 1, cy + 1, cell_size - 2, cell_size - 2, heatmapLevelColor(level))
        end
    end

    -- 绘制每一天的方块
    for i, day in ipairs(daily_data) do
        local day_in_week = (first_day_idx + i - 1) % 7  -- 0=周一 ... 6=周日
        local week_idx = math.floor((first_day_idx + i - 1) / 7)  -- 0-based

        local cx = x + week_idx * (cell_size + gap)
        local cy = y + day_in_week * (cell_size + gap)

        drawCell(cx, cy, getLevel(day.seconds))
    end

    return total_h
end

local function drawBarcode128(bb, data, x, y, width, height)
    local codes = code128Patterns(data)
    local modules = 0
    for _, code in ipairs(codes) do
        local pattern = CODE128_PATTERNS[code + 1]
        for i = 1, #pattern do
            modules = modules + tonumber(pattern:sub(i, i))
        end
    end
    local module_w = width / modules
    local pos = x
    for _, code in ipairs(codes) do
        local pattern = CODE128_PATTERNS[code + 1]
        local black = true
        for i = 1, #pattern do
            local mw = tonumber(pattern:sub(i, i)) * module_w
            if black then
                drawRect(bb, pos, y, math.max(1, mw), height)
            end
            pos = pos + mw
            black = not black
        end
    end
end

local function pickQuote(stats, T)
    local seed = tonumber(os.date("%j", stats.end_ts - 1)) or 1
    seed = seed + math.floor((stats.total_seconds or 0) / 60) + (stats.book_count or 0) * 7
    local quotes = i18n.getQuotes(T)
    return quotes[(seed % #quotes) + 1]
end

-- 自定义标题渲染
-- 中文模式：墨 + 痕（同字号）+ ink stain（英文在痕下方左对齐）
-- 英文模式：Ink Stain 大字 + ink stain 小字副标题
local function drawCustomTitle(bb, x_right, y, scale, lang, T, brand_text)
    if not TextWidget then TextWidget = require("ui/widget/textwidget") end
    -- brand_text：可自定义的品牌字样（默认“墨痕”）。非默认值时用整体渲染，去掉固定的 ink stain 副标
    local custom = brand_text and brand_text ~= "" and brand_text ~= "墨痕"
    if lang == "en" then
        -- 英文标题：Ink Stain（或自定义字样）
        local main_size = math.max(28, math.min(40, math.floor(38 * scale)))
        local sub_size = math.max(10, math.floor(main_size * 0.32))
        local en_title
        if custom then
            en_title = brand_text
        else
            en_title = T("title_cn1") .. " " .. T("title_cn2")
        end
        local main_w = TextWidget:new{ text = en_title, face = getFontFace(main_size), bold = true , fgcolor = Blitbuffer.COLOR_BLACK}
        main_w:updateSize()
        local total_w = main_w:getSize().w
        local total_h = main_w:getSize().h
        local sub_w
        if not custom then
            sub_w = TextWidget:new{ text = T("title_en"), face = getFontFace(sub_size), bold = false , fgcolor = Blitbuffer.COLOR_BLACK}
            sub_w:updateSize()
            total_w = math.max(total_w, sub_w:getSize().w)
            total_h = total_h + math.max(1, math.floor(2 * scale)) + sub_w:getSize().h
        end
        local start_x = math.floor(x_right - total_w)
        main_w:paintTo(bb, start_x, y)
        if sub_w then
            local sub_y = y + main_w:getSize().h + math.max(1, math.floor(2 * scale))
            sub_w:paintTo(bb, start_x, sub_y)
        end
        if main_w.free then main_w:free() end
        if sub_w and sub_w.free then sub_w:free() end
        return { w = total_w, h = total_h }
    end

    -- 中文标题：默认“墨 + 痕 + ink stain”；自定义字样则整体渲染
    if custom then
        local cn_size = math.max(32, math.min(48, math.floor(42 * scale)))
        local main_w = TextWidget:new{ text = brand_text, face = getFontFace(cn_size), bold = true , fgcolor = Blitbuffer.COLOR_BLACK}
        main_w:updateSize()
        local total_w = main_w:getSize().w
        local start_x = math.floor(x_right - total_w)
        main_w:paintTo(bb, start_x, y)
        if main_w.free then main_w:free() end
        return { w = total_w, h = main_w:getSize().h }
    end

    -- 默认样式：墨 + 痕 + ink stain
    local cn_size = math.max(32, math.min(48, math.floor(42 * scale)))
    local en_size = math.max(10, math.floor(cn_size * 0.32))

    local mo_w = TextWidget:new{ text = T("title_cn1"), face = getFontFace(cn_size), bold = true , fgcolor = Blitbuffer.COLOR_BLACK}
    mo_w:updateSize()
    local mo_w_w, mo_w_h = mo_w:getSize().w, mo_w:getSize().h

    local hen_w = TextWidget:new{ text = T("title_cn2"), face = getFontFace(cn_size), bold = true , fgcolor = Blitbuffer.COLOR_BLACK}
    hen_w:updateSize()
    local hen_w_w, hen_w_h = hen_w:getSize().w, hen_w:getSize().h

    local en_w = TextWidget:new{ text = T("title_en"), face = getFontFace(en_size), bold = false , fgcolor = Blitbuffer.COLOR_BLACK}
    en_w:updateSize()
    local en_w_w, en_w_h = en_w:getSize().w, en_w:getSize().h

    local gap = math.max(2, math.floor(3 * scale))
    -- 墨 痕 横排，ink stain 在痕下方左对齐
    local cn_total_w = mo_w_w + gap + hen_w_w
    local total_w = math.max(cn_total_w, mo_w_w + gap + en_w_w)
    local start_x = math.floor(x_right - total_w)

    -- 墨：左上
    mo_w:paintTo(bb, start_x, y)
    -- 痕：墨右侧，顶部对齐
    local hen_x = start_x + mo_w_w + gap
    hen_w:paintTo(bb, hen_x, y)
    -- ink stain：痕下方，与痕左对齐
    local en_y = y + mo_w_h + math.max(1, math.floor(2 * scale))
    en_w:paintTo(bb, hen_x, en_y)

    if mo_w.free then mo_w:free() end
    if hen_w.free then hen_w:free() end
    if en_w.free then en_w:free() end

    local total_h = mo_w_h + math.max(1, math.floor(2 * scale)) + en_w_h
    return { w = total_w, h = total_h }
end

function R:buildPng(stats)
    _active_font_name = self.settings.font_name or ""
    local w, h = Screen:getWidth(), Screen:getHeight()
    if w > h then
        w, h = h, w
    end
    if w < 300 or h < 300 then
        w, h = 824, 1200
    end

    local bb = Blitbuffer.new(w, h, Screen.bb:getType())
    bb:fill(Blitbuffer.COLOR_WHITE)

    -- 自定义背景图片
    local bg_mode = self.settings.bg_mode or "white"
    if bg_mode == "image" and self.settings.bg_image_path and self.settings.bg_image_path ~= "" then
        local bg_path = self.settings.bg_image_path
        if lfs.attributes(bg_path, "mode") == "file" then
            if not RenderImage then RenderImage = require("ui/renderimage") end
            -- cover 模式：等比例缩放填满屏幕，居中裁剪
            local ok, img_bb = pcall(RenderImage.renderImageFile, RenderImage, bg_path, false, w, h)
            if ok and img_bb then
                local iw = img_bb:getWidth()
                local ih = img_bb:getHeight()
                local scale = math.max(w / iw, h / ih)
                local draw_w = math.floor(iw * scale)
                local draw_h = math.floor(ih * scale)
                local draw_x = math.floor((w - draw_w) / 2)
                local draw_y = math.floor((h - draw_h) / 2)
                -- 重新按目标尺寸缩放
                if img_bb.free then img_bb:free() end
                local ok2, scaled_bb = pcall(RenderImage.renderImageFile, RenderImage, bg_path, false, draw_w, draw_h)
                if ok2 and scaled_bb then
                    pcall(bb.blitFrom, bb, scaled_bb, draw_x, draw_y, 0, 0, math.min(draw_w, w - draw_x), math.min(draw_h, h - draw_y))
                    if scaled_bb.free then scaled_bb:free() end
                end
            end
        end
    end

    -- 墨水污渍效果
    if self.settings.show_stains then
        -- 用日期作为种子，同一天的污渍一致
        local stain_seed = os.date("%Y%m%d") + (stats.total_seconds or 0) % 1000
        drawInkStains(bb, w, h, stain_seed, 1.0)
    end

    local lang = self.settings.wallpaper_lang or "zh"
    -- 3.5.9：用 dofile 加载插件本地 i18n.lua，避免 require("i18n") 命中
    -- KOReader 自带的 i18n 模块（缺少 loadLang/getQuotes 导致崩溃）
    if not i18n then
        local ok_i18n, mod = pcall(dofile, self.path .. "/i18n.lua")
        if ok_i18n and type(mod) == "table" then
            i18n = mod
        else
            logger.warn("[InkStain] i18n.lua 加载失败:", mod)
        end
    end
    local T
    if i18n and i18n.loadLang then
        T = i18n.loadLang(self.path, lang)
    end
    if not T then
        -- 回退：空翻译函数，返回空字符串
        T = function() return "" end
    end

    local scale = math.min(w / 600, h / 800)
    local margin_x = math.max(20, math.floor(w * 0.05))
    local margin_y = math.max(18, math.floor(h * 0.035))
    local title_size = math.max(32, math.min(48, math.floor(42 * scale)))
    local large = math.max(20, math.min(30, math.floor(26 * scale)))
    local normal = math.max(11, math.min(15, math.floor(13 * scale)))
    local small = math.max(9, math.min(12, math.floor(10 * scale)))
    local tiny = math.max(8, math.min(10, math.floor(8 * scale)))
    local line_w = 1
    local content_w = w - margin_x * 2

    local y = margin_y
    local s
    local wallpaper_brand = self.settings.brand_text
    if not wallpaper_brand or wallpaper_brand == "" then wallpaper_brand = "墨痕" end
    local ok_title, title_result = pcall(drawCustomTitle, bb, w - margin_x, y, scale, lang, T, wallpaper_brand)
    if ok_title and title_result then
        s = title_result
    else
        logger.warn("墨痕壁纸：自定义标题渲染失败，回退到普通标题", title_result)
        local fallback_title = (lang == "en") and "Ink Stain" or (self.settings.brand_text or self.settings.title or "墨痕")
        s = drawText(bb, fallback_title, w - margin_x, y, title_size, true, nil, "right")
    end
    drawText(bb, T("serial") .. os.date("%m%d", stats.end_ts - 1), margin_x, y + math.floor(s.h * 0.25), large, true)
    y = y + s.h + math.max(4, math.floor(4 * scale))
    s = drawText(bb, T("period") .. os.date("%Y.%m.%d", stats.start_ts) .. " - " .. os.date("%Y.%m.%d", stats.end_ts - 1), margin_x, y, small, false, content_w)
    y = y + s.h + math.max(2, math.floor(2 * scale))
    local source_key = stats.data_source_key or "koreader"
    local source_label
    if source_key == "miuread" then
        source_label = T("source_miuread")
    elseif source_key == "both" then
        source_label = T("source_both")
    else
        source_label = T("source_koreader")
    end
    s = drawText(bb, T("device_source") .. source_label, margin_x, y, small, false, content_w)
    y = y + s.h + math.max(4, math.floor(4 * scale))
    drawText(bb, T("duration") .. formatDuration(stats.total_seconds, T), margin_x, y, normal, true, content_w * 0.55)
    local top_n = math.max(1, math.min(5, tonumber(self.settings.top_n) or DEFAULT_SETTINGS.top_n))
    s = drawText(bb, T("top_books") .. tostring(top_n), w - margin_x, y, normal, true, nil, "right")
    y = y + s.h + math.max(8, math.floor(8 * scale))
    drawLine(bb, margin_x, y, w - margin_x, y, line_w)

    local table_header_y = y + math.max(8, math.floor(8 * scale))
    local x_no = margin_x
    local x_title = margin_x + math.floor(76 * scale)
    local x_qty = w - margin_x - math.floor(68 * scale)
    local x_unit = w - margin_x - math.floor(18 * scale)
    local title_w = math.max(120, x_qty - x_title - 20 * scale)
    drawText(bb, T("col_category"), x_no, table_header_y, small, false)
    drawText(bb, T("col_anno"), x_qty, table_header_y, small, false, nil, "center")
    drawText(bb, T("col_note"), x_unit, table_header_y, small, false, nil, "center")
    y = table_header_y + math.max(22, math.floor(22 * scale))
    drawLine(bb, margin_x, y, w - margin_x, y, line_w)

    local is_heatmap = (self.settings.chart_mode or "line") == "heatmap"
    -- 热力图需要更高一点，才能让 26 周（半年）的格子铺满宽度
    local chart_h = is_heatmap
        and math.max(96, math.floor(h * 0.14))
        or math.max(68, math.floor(h * 0.115))
    local qr_size = math.max(36, math.floor(42 * scale))
    local footer_h = math.max(82, math.floor(qr_size + 48 * scale))
    local chart_shift_up = math.max(18, math.floor(20 * scale))
    local chart_top = h - footer_h - chart_h - math.max(28, math.floor(28 * scale)) - chart_shift_up
    local table_bottom = chart_top - math.max(44, math.floor(44 * scale))
    local rows_top = y + math.max(8, math.floor(8 * scale))
    local min_row_h = math.max(56, math.floor(58 * scale))
    local avail_h = table_bottom - rows_top
    local max_rows_by_height = math.max(1, math.floor(avail_h / min_row_h))
    local desired_rows = math.min(#stats.books, tonumber(self.settings.top_n) or 5, 5)
    -- 如果默认行高放不下 desired_rows 行，缩小行高使其能放下（最低 36px）
    local row_h
    if max_rows_by_height >= desired_rows then
        row_h = min_row_h
    else
        row_h = math.max(36, math.floor(avail_h / desired_rows))
    end
    local visible_rows = math.min(desired_rows, math.max(1, math.floor(avail_h / row_h)))

    y = rows_top
    if #stats.books == 0 then
        local msg
        if stats.error then
            msg = T("err_read") .. truncate(stats.error, 28)
        elseif not stats.has_db then
            msg = T("err_no_db")
        else
            msg = T("err_empty")
        end
        drawBoxText(bb, msg, margin_x, y + 8 * scale, content_w, normal, true)
    else
        for i = 1, visible_rows do
            local book = stats.books[i]
            local no = string.format("NO.%02d", i)
            local progress_mode = self.settings.progress_mode or "total"
            local progress = "—"
            if progress_mode == "period" then
                -- 本期进度：本期阅读页数 / 总页数
                if book.pages and book.pages > 0 and book.read_pages and book.read_pages > 0 then
                    progress = string.format("%d%%", math.min(100, math.floor(book.read_pages * 100 / book.pages + 0.5)))
                end
            else
                -- 总进度：优先觅阅进度，其次全期最大阅读页 / 总页数
                if book.progress then
                    progress = string.format("%d%%", math.min(100, math.floor(book.progress + 0.5)))
                elseif book.pages and book.pages > 0 and book.max_page and book.max_page > 0 then
                    progress = string.format("%d%%", math.min(100, math.floor(book.max_page * 100 / book.pages + 0.5)))
                end
            end
            drawText(bb, no, x_no, y, normal, true)
            s = drawText(bb, truncate(book.title, 16), x_title, y, normal, true, title_w)
            local meta_y = y + math.max(s.h, 18)
            drawText(bb, T("author") .. truncate(book.authors, 14), x_title, meta_y, tiny, false, title_w)
            drawText(bb, T("progress") .. progress .. T("period_time") .. formatDuration(book.seconds, T), x_title, meta_y + math.max(14, math.floor(14 * scale)), tiny, false, title_w)
            drawText(bb, tostring(book.anno_count or 0), x_qty, y + math.floor(row_h * 0.1), normal, true, nil, "center")
            drawText(bb, tostring(book.note_count or 0), x_unit, y + math.floor(row_h * 0.1), normal, true, nil, "center")
            y = y + row_h
        end
        if #stats.books > visible_rows then
            drawText(bb, T("omitted_prefix") .. tostring(#stats.books - visible_rows) .. T("omitted"), x_title, math.min(y, table_bottom - 18 * scale), tiny, false, title_w)
        end
    end
    drawLine(bb, margin_x, table_bottom, w - margin_x, table_bottom, line_w)

    local chart_w = content_w
    local chart_x = margin_x

    if is_heatmap and stats.heatmap_daily and #stats.heatmap_daily > 0 then
        -- 热力图模式：格子铺满底部宽度，标题在上方，月份标签在下方
        local title_y = chart_top - math.max(24, math.floor(24 * scale))
        local heat_title = T("heatmap_title")
        if not heat_title or heat_title == "" then
            heat_title = (lang == "en") and "Reading Heatmap"
                or (lang == "zh-HK" and "閱讀熱力圖" or "阅读热力图")
        end
        drawText(bb, heat_title, margin_x, title_y, normal, true)
        drawText(bb, T("total") .. formatDuration(stats.total_seconds, T), w - margin_x, title_y, normal, true, nil, "right")

        local first_ts = stats.heatmap_daily[1].ts
        local first_wday = os.date("*t", first_ts).wday
        local first_day_idx = (first_wday + 5) % 7  -- 0=周一
        local total_days = #stats.heatmap_daily
        local weeks = math.ceil((first_day_idx + total_days) / 7)

        -- 优先按宽度铺满，必要时按高度缩小
        local gap = math.max(1, math.floor(1.5 * scale))
        local cell_size = math.floor((chart_w - gap * (weeks - 1)) / weeks)
        if cell_size < 2 then cell_size = 2 end

        -- 若铺满后所需高度超过当前图表高度，尝试适度放大图表高度
        local required_h = cell_size * 7 + gap * 6
        if required_h > chart_h then
            local max_chart_h = h - chart_top - footer_h - math.max(14, math.floor(14 * scale))
            if max_chart_h > chart_h then
                chart_h = math.min(required_h, max_chart_h)
            end
        end

        -- 确保不超出图表高度
        local max_cell_by_h = math.floor((chart_h - gap * 6) / 7)
        if cell_size > max_cell_by_h then
            cell_size = max_cell_by_h
        end
        if cell_size < 2 then cell_size = 2 end

        local actual_grid_w = cell_size * weeks + gap * (weeks - 1)
        local actual_grid_h = cell_size * 7 + gap * 6
        -- 在 chart_w 内居中
        local grid_x = chart_x + math.floor((chart_w - actual_grid_w) / 2)
        -- 垂直方向：偏上居中，给底部月份标签留空间
        local label_space = math.max(14, math.floor(16 * scale))
        local avail_h = chart_h - label_space
        local grid_y = chart_top + math.floor((avail_h - actual_grid_h) / 2)
        if grid_y < chart_top then grid_y = chart_top end

        -- 绘制热力图格子
        drawHeatmap(bb, stats.heatmap_daily, grid_x, grid_y, actual_grid_w, actual_grid_h)

        -- 月份标签：紧挨格子下方，用 small 字号确保可见
        local label_y = grid_y + actual_grid_h + math.max(3, math.floor(4 * scale))
        local month_labels = {}
        local last_month = 0
        for i, day in ipairs(stats.heatmap_daily) do
            local month = os.date("*t", day.ts).month
            if month ~= last_month then
                local week_idx = math.floor((first_day_idx + i - 1) / 7)
                local mx = grid_x + week_idx * (cell_size + gap) + cell_size / 2
                local label_text
                if lang == "en" then
                    local month_names = {"Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"}
                    label_text = month_names[month] or tostring(month)
                else
                    label_text = tostring(month) .. "月"
                end
                table.insert(month_labels, { x = mx, label = label_text })
                last_month = month
            end
        end
        -- 月份标签密度控制：最多显示 6 个
        local month_step = math.max(1, math.ceil(#month_labels / 6))
        for i, ml in ipairs(month_labels) do
            if (i - 1) % month_step == 0 or i == #month_labels then
                drawText(bb, ml.label, ml.x, label_y, small, false, nil, "center")
            end
        end
    else
        -- 折线图模式（默认）
        drawText(bb, T("daily_avg") .. formatDuration(stats.total_seconds / math.max(1, stats.days), T), margin_x, chart_top - math.max(24, math.floor(24 * scale)), normal, true)
        drawText(bb, T("total") .. formatDuration(stats.total_seconds, T), w - margin_x, chart_top - math.max(24, math.floor(24 * scale)), normal, true, nil, "right")
        drawLine(bb, chart_x, chart_top, chart_x, chart_top + chart_h, line_w)
        drawLine(bb, chart_x, chart_top + chart_h, chart_x + chart_w, chart_top + chart_h, line_w)

        local max_seconds = 1
        for _, item in ipairs(stats.daily) do
            if item.seconds > max_seconds then max_seconds = item.seconds end
        end
        local points = {}
        local count = #stats.daily
        local label_step = math.max(1, math.ceil(count / 7))
        for i, item in ipairs(stats.daily) do
            local x = chart_x + (count == 1 and chart_w / 2 or (i - 1) * chart_w / (count - 1))
            local yy = chart_top + chart_h - (item.seconds / max_seconds) * (chart_h - 16 * scale)
            table.insert(points, { x = x, y = yy, label = item.label, seconds = item.seconds, index = i })
        end
        for i = 1, #points - 1 do
            drawLine(bb, points[i].x, points[i].y, points[i + 1].x, points[i + 1].y, 2 * scale)
        end
        for _, p in ipairs(points) do
            drawRect(bb, p.x - 2 * scale, p.y - 2 * scale, 5 * scale, 5 * scale)
            if p.seconds == max_seconds and p.seconds > 0 then
                drawText(bb, tostring(math.floor(p.seconds / 60 + 0.5)) .. T("min_suffix"), p.x, p.y - 18 * scale, tiny, false, nil, "center")
            end
            if count <= 10 or p.index == 1 or p.index == count or (p.index - 1) % label_step == 0 then
                drawText(bb, p.label, p.x, chart_top + chart_h + 10 * scale, tiny, false, nil, "center")
            end
        end
    end

    local footer_y = chart_top + chart_h + math.max(26, math.floor(26 * scale))
    local qr_path = (self.path or "") .. "/assets/github_qr.png"
    if drawImage(bb, qr_path, margin_x, footer_y, qr_size) then
        -- QR 图片加载成功
    else
        drawPseudoQR(bb, margin_x, footer_y, qr_size, os.date("%Y%m%d", stats.end_ts - 1))
    end
    local barcode_y = footer_y
    local x = margin_x + qr_size + 18 * scale
    local barcode_right = w - margin_x
    local barcode_h = math.max(30, math.floor(34 * scale))
    local barcode_data = os.date("%Y%m%d", stats.end_ts - 1) .. "-" .. tostring(math.floor((stats.total_seconds or 0) / 60)) .. "-" .. tostring(stats.book_count or 0)
    drawBarcode128(bb, barcode_data, x, barcode_y, barcode_right - x, barcode_h)

    local bottom_y = footer_y + math.max(qr_size, barcode_h) + math.max(8, math.floor(8 * scale))
    if bottom_y > h - margin_y - 14 * scale then
        bottom_y = h - margin_y - 14 * scale
    end
    drawText(bb, pickQuote(stats, T), margin_x, bottom_y, tiny, false, content_w * 0.56)
    drawText(bb, "Design by Estela-Zelin84", w - margin_x, bottom_y, tiny, true, nil, "right")

    return bb
end

--- 自定义壁纸保存路径（可选）：返回自定义目录下的壁纸文件名，未设置则返回 nil
function R:renderStatsScreen(bb)
    -- 墨痕统计面板：照搬墨痕锁屏（壁纸）样式
    -- 布局：头部信息 -> 书单（置顶，最多 9 本）-> 墨痕图标（底部）
    -- 删掉图表（热力图/折线）、锁屏底部的二维码、条形码、Design、格言；顶部"墨痕"图标沉到底部
    local w, h = Screen:getWidth(), Screen:getHeight()
    if w < 300 or h < 300 then w, h = 824, 1200 end
    bb:fill(Blitbuffer.COLOR_WHITE)

    local range = self.stats_range or "year"
    local stats = self:readStats(range, false, 12)
    local lang = self.settings.wallpaper_lang or "zh"

    if not i18n then
        local ok_i18n, mod = pcall(dofile, self.path .. "/i18n.lua")
        if ok_i18n and type(mod) == "table" then i18n = mod end
    end
    local T
    if i18n and i18n.loadLang then T = i18n.loadLang(self.path, lang) end
    if not T then T = function() return "" end end
    local function L(key, fallback)
        local s = T(key)
        if s and s ~= "" then return s end
        return fallback
    end

    local scale = math.min(w / 600, h / 800)
    local margin_x = math.max(20, math.floor(w * 0.05))
    local margin_y = math.max(18, math.floor(h * 0.035))
    local title_size = math.max(32, math.min(48, math.floor(42 * scale)))
    local normal = math.max(11, math.min(15, math.floor(13 * scale)))
    local small = math.max(9, math.min(12, math.floor(10 * scale)))
    local tiny = math.max(8, math.min(10, math.floor(8 * scale)))
    local line_w = 1
    local content_w = w - margin_x * 2

    -- 右上角关闭键（小 X 图标），触摸区记录在 self.stats_close_rect
    local function drawCloseIcon(bb, cx, cy, r, color)
        local lw = math.max(2, math.floor(r * 0.25))
        local d = r * 0.72
        drawLine(bb, cx - d, cy - d, cx + d, cy + d, lw, color)
        drawLine(bb, cx + d, cy - d, cx - d, cy + d, lw, color)
    end
    local close_r = math.max(12, math.floor(w * 0.022))
    local close_cx = w - margin_x - close_r
    local close_cy = margin_y + close_r
    drawCloseIcon(bb, close_cx, close_cy, close_r, Blitbuffer.COLOR_BLACK)
    local pad = math.max(6, math.floor(close_r * 0.55))
    self.stats_close_rect = {
        x = close_cx - close_r - pad,
        y = close_cy - close_r - pad,
        w = (close_r + pad) * 2,
        h = (close_r + pad) * 2,
    }

    local y = margin_y
    local s

    -- 头部信息（照搬壁纸，删掉单号 serial）
    s = drawText(bb, L("period", "时间") .. os.date("%Y.%m.%d", stats.start_ts) .. " - " .. os.date("%Y.%m.%d", stats.end_ts - 1), margin_x, y, small, false, content_w)
    y = y + s.h + math.max(2, math.floor(2 * scale))
    local source_key = stats.data_source_key or "koreader"
    local source_label
    if source_key == "miuread" then source_label = L("source_miuread", "微信读书")
    elseif source_key == "both" then source_label = L("source_both", "混合")
    else source_label = L("source_koreader", "KOReader") end
    s = drawText(bb, L("device_source", "数据源") .. source_label, margin_x, y, small, false, content_w)
    y = y + s.h + math.max(4, math.floor(4 * scale))
    local show_n = math.min(#stats.books, 9)
    drawText(bb, L("duration", "总时长") .. formatDuration(stats.total_seconds, T), margin_x, y, normal, true, content_w * 0.55)
    s = drawText(bb, L("top_books_stats", "阅读时长前 ") .. tostring(show_n) .. "本", w - margin_x, y, normal, true, nil, "right")
    y = y + s.h + math.max(8, math.floor(8 * scale))
    drawLine(bb, margin_x, y, w - margin_x, y, line_w)

    -- 书单表头（置顶，最多 9 本，沿用壁纸表头与行样式）
    local table_header_y = y + math.max(8, math.floor(8 * scale))
    local x_no = margin_x
    local x_title = margin_x + math.floor(76 * scale)
    local x_qty = w - margin_x - math.floor(68 * scale)
    local x_unit = w - margin_x - math.floor(18 * scale)
    local title_w = math.max(120, x_qty - x_title - 20 * scale)
    drawText(bb, L("col_category", "品类"), x_title, table_header_y, small, false)
    drawText(bb, L("col_anno", "标注"), x_qty, table_header_y, small, false, nil, "center")
    drawText(bb, L("col_note", "笔记"), x_unit, table_header_y, small, false, nil, "center")

    y = table_header_y + math.max(22, math.floor(22 * scale))
    drawLine(bb, margin_x, y, w - margin_x, y, line_w)

    -- 底部墨痕 Logo + 字样（替代被删的二维码/条形码），据此反推书单可用高度
    local icon_h = math.floor(78 * scale)
    local list_end_max = h - margin_y - icon_h - math.max(30, math.floor(30 * scale))
    if list_end_max < y + 60 then list_end_max = y + 60 end
    local min_row_h = math.max(48, math.floor(52 * scale))
    local rows_top = y + math.max(8, math.floor(8 * scale))
    local avail_h = list_end_max - rows_top
    local max_rows_by_height = math.max(1, math.floor(avail_h / min_row_h))
    local desired_rows = math.min(#stats.books, 9)
    -- 如果默认行高放不下 desired_rows 行，缩小行高使其能放下（最低 32px）
    local row_h
    if max_rows_by_height >= desired_rows then
        row_h = min_row_h
    else
        row_h = math.max(32, math.floor(avail_h / desired_rows))
    end
    local visible_rows = math.min(desired_rows, math.max(1, math.floor(avail_h / row_h)))

    y = rows_top
    if #stats.books == 0 then
        local msg
        if stats.error then
            msg = L("err_read", "读取失败：") .. truncate(stats.error, 28)
        elseif not stats.has_db then
            msg = L("err_no_db", "未找到阅读统计数据库")
        else
            msg = L("err_empty", "该周期内暂无阅读记录")
        end
        drawBoxText(bb, msg, margin_x, y + 8 * scale, content_w, normal, true)
    else
        for i = 1, visible_rows do
            local book = stats.books[i]
            local no = string.format("NO.%02d", i)
            local progress_mode = self.settings.progress_mode or "total"
            local progress = "—"
            if progress_mode == "period" then
                if book.pages and book.pages > 0 and book.read_pages and book.read_pages > 0 then
                    progress = string.format("%d%%", math.min(100, math.floor(book.read_pages * 100 / book.pages + 0.5)))
                end
            else
                if book.progress then
                    progress = string.format("%d%%", math.min(100, math.floor(book.progress + 0.5)))
                elseif book.pages and book.pages > 0 and book.max_page and book.max_page > 0 then
                    progress = string.format("%d%%", math.min(100, math.floor(book.max_page * 100 / book.pages + 0.5)))
                end
            end
            drawText(bb, no, x_no, y, normal, true)
            s = drawText(bb, truncate(book.title, 16), x_title, y, normal, true, title_w)
            local meta_y = y + math.max(s.h, 18)
            drawText(bb, L("author", "作者：") .. truncate(book.authors, 14), x_title, meta_y, tiny, false, title_w)
            drawText(bb, L("progress", "进度：") .. progress .. L("period_time", "  本期：") .. formatDuration(book.seconds, T), x_title, meta_y + math.max(14, math.floor(14 * scale)), tiny, false, title_w)
            drawText(bb, tostring(book.anno_count or 0), x_qty, y + math.floor(row_h * 0.1), normal, true, nil, "center")
            drawText(bb, tostring(book.note_count or 0), x_unit, y + math.floor(row_h * 0.1), normal, true, nil, "center")
            y = y + row_h
        end
        if #stats.books > visible_rows then
            drawText(bb, L("omitted_prefix", "还有 ") .. tostring(#stats.books - visible_rows) .. L("omitted", " 本未显示"), x_title, math.min(y, list_end_max - 18 * scale), tiny, false, title_w)
        end
    end
    drawLine(bb, margin_x, list_end_max, w - margin_x, list_end_max, line_w)

    -- 墨痕 Logo + 字样（Logo 在前、文字在后，整体水平居中，Logo 放大）
    local logo_path = self.path .. "/resources/inkstain_logo.png"
    local logo_size = icon_h
    local brand_text = self.settings.brand_text
    if not brand_text or brand_text == "" then brand_text = "墨痕" end
    local brand_size = math.max(28, math.min(40, math.floor(36 * scale)))
    local TextWidget = require("ui/widget/textwidget")
    local tw = TextWidget:new{
        text = brand_text,
        face = getFontFace(brand_size),
        bold = true,
        fgcolor = Blitbuffer.COLOR_BLACK,
    }
    tw:updateSize()
    local text_size = tw:getSize()
    local gap = math.max(10, math.floor(10 * scale))
    local total_w = logo_size + gap + text_size.w
    local start_x = math.floor((w - total_w) / 2)
    local logo_y = list_end_max + math.max(8, math.floor(8 * scale))
    pcall(drawImage, bb, logo_path, start_x, logo_y, logo_size)
    local text_y = logo_y + math.floor((logo_size - text_size.h) / 2)
    tw:paintTo(bb, start_x + logo_size + gap, text_y)
    if tw.free then tw:free() end

    return bb
end
    return R
end

return M
