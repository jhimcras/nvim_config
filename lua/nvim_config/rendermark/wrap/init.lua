-- Soft-wrap for markdown on native 'wrap', which counts concealed text as absent
-- (Neovim 0.13). Every screen row is source text, so the cursor, search, selection
-- and mouse need no translation. Where 'linebreak' can't do it (<br>, `max_width`)
-- inline padding ends the rows instead. Code lines never wrap: what exceeds the row is
-- concealed, and the cursor row shows the part around the cursor. Pipe tables draw
-- borders and wrapped cell rows as virt_lines.

local M = {}
local wrap_text = require('nvim_config.rendermark.wrap.text')
local deco = require('nvim_config.rendermark.deco')
local html = require('nvim_config.rendermark.html')
local inline_style = require('nvim_config.rendermark.wrap.inline')
local table_render = require('nvim_config.rendermark.wrap.table')
local diff = require('nvim_config.rendermark.diff')
local table_state = require('nvim_config.rendermark.table_state')
local views = require('nvim_config.rendermark.view')

local defaults = {
    markdown = true,
    left_pad = 2,        -- left reading margin (columns), via 'statuscolumn'
    right_pad = 2,       -- columns a table leaves free on the right
    max_width = nil,     -- text column width cap (nil = no cap)
    min_text_width = 20, -- show plain source when the text column is narrower than this
    hl = nil,            -- highlight group for table cells (nil = default)
    table = true,               -- render markdown tables with wrapped cells
    table_max_col_width = 30,   -- per-column width cap (display columns)
    table_min_col_width = 5,    -- per-column floor when the table must shrink
    table_border_fade = 0.5,    -- table border fade: 0 = text color, 1 = background
}

local config = vim.deepcopy(defaults)
local ns = vim.api.nvim_create_namespace('markdown_visual_wrap')
local render_namespaces = {
    ns,
    vim.api.nvim_create_namespace('rendermark_deco'),
    vim.api.nvim_create_namespace('rendermark_html'),
}
local group
local diff_options = {}
local saved_state = {} -- per-window saved options, keyed by window id
local list_patterns = {} -- buf -> 'formatlistpat' to restore
local table_rows = table_state.rows
local table_ticks = {} -- buf -> changedtick its table_rows belong to
M.table_row = table_state.table_row
M.table_source_rows = table_state.table_source_rows
M.split_cells_pos = table_render.split_cells_pos
M.split_cells = table_render.split_cells
M.parse_aligns = table_render.parse_aligns
M.wrap_cell = table_render.wrap_cell
M.compute_table_layout = table_render.compute_table_layout
-- Per-window fold-change detection state (see the decoration provider in M.setup).
local win_seen, win_settled = {}, {}
-- Last full render per window, for the incremental cursor path: { buf, key, foreign,
-- tick, cursor, covered = { [row0] = true }, tables, sigs = { [row0] = table row state },
-- fills = rows with padding, unpadded = code, table and image rows,
-- code = { [row0] = start byte of the code }, clips = { [row0] = shown { from, stop } } }.
local rendered = {}
local typing = {} -- win -> generation of the pending insert-mode refresh
local TYPING_DEBOUNCE_MS = 100

local code_query -- lazy treesitter query: code blocks
local function get_code_query()
    if code_query == nil then
        local ok, q = pcall(vim.treesitter.query.parse, 'markdown',
            '[(fenced_code_block) (indented_code_block) (minus_metadata)] @cb')
        code_query = ok and q or false
    end
    return code_query or nil
end

-- Continuation indent in display columns.
function M.compute_indent(text)
    return wrap_text.compute_indent(text, deco.metrics())
end

-- Flatten overlapping intervals { s, e, hl, conceal, priority, seq } into sorted,
-- non-overlapping runs (0-based, end-exclusive bytes). Later (priority, seq) wins;
-- conceal_anchor ensures a replacement char is emitted once.
function M.flatten_runs(intervals, line_len)
    return wrap_text.flatten_runs(intervals, line_len)
end

-- Returns first_end_byte (nil if it fits), continuation lines, and their byte spans.
function M.wrap_line(text, width1, widthN, indent, runs, inserts)
    return wrap_text.wrap_line(text, width1, widthN, indent, runs, inserts)
end

local is_markdown_buffer = diff.is_markdown

local function buffer_enabled(buf)
    return vim.g.markdown_visual_wrap_enabled ~= false and vim.b[buf].markdown_visual_wrap == true
end

-- Visible { first, last } ranges (0-based, half-open) with closed folds removed.
local function visible_segments(win, topline, botline)
    return vim.api.nvim_win_call(win, function()
        local segs, lnum = {}, topline
        while lnum <= botline do
            if vim.fn.foldclosed(lnum) == -1 then
                local s = lnum
                repeat
                    lnum = lnum + 1
                until lnum > botline or vim.fn.foldclosed(lnum) ~= -1
                segs[#segs + 1] = { s - 1, lnum - 1 }
            else
                lnum = vim.fn.foldclosedend(lnum) + 1
            end
        end
        return segs
    end)
end

-- What table rows depend on besides the text: cursor, mode, selection, search.
local function table_context(win)
    local mode = vim.api.nvim_get_mode().mode
    local ctx = { insert = mode:match('^[iR]') ~= nil }
    if vim.w[win].read_mode_active then
        ctx.insert = false
    else
        ctx.cursor = vim.api.nvim_win_get_cursor(win)
    end
    if win == vim.api.nvim_get_current_win() and mode:match('^[vV\22]') then
        local a, b = vim.fn.getpos('v'), vim.fn.getpos('.')
        if a[2] > b[2] or a[2] == b[2] and a[3] > b[3] then a, b = b, a end
        ctx.visual = { mode = mode:sub(1, 1), first = a[2], last = b[2], from = a[3] - 1, to = b[3] - 1 }
    end
    local pattern = vim.v.hlsearch == 1 and vim.o.hlsearch and vim.fn.getreg('/') or ''
    if pattern ~= '' then
        local fold = vim.o.ignorecase and not (vim.o.smartcase and pattern:find('%u'))
        ctx.search = (fold and '\\c' or '\\C') .. pattern
    end
    return ctx
end

-- State of one table row for its draw(), with a signature to skip repeats.
local function table_row_state(buf, row, ctx, tall)
    local state, sig = {}, ''
    local on_cursor = ctx.cursor and ctx.cursor[1] == row + 1
    if on_cursor and ctx.insert then return { raw = true }, 'raw' end
    -- The rest only shows in wrapped cell rows.
    if tall == false then return state, sig end
    if on_cursor then
        state.cursor = ctx.cursor[2]
        sig = 'c' .. state.cursor
    end
    local v = ctx.visual
    if v and (row + 1 < v.first or row + 1 > v.last) then v = nil end
    if v then
        local from = (v.mode == 'v' and row + 1 > v.first or v.mode == 'V') and 0 or v.from
        local to = (v.mode == 'v' and row + 1 < v.last or v.mode == 'V') and math.huge or v.to
        if from > to then from, to = to, from end
        v = { from, to }
        sig = sig .. 'v' .. from .. '-' .. to
    end
    local found
    if ctx.search then
        sig = sig .. '/' .. ctx.search
        local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ''
        local at = 0
        while at <= #line do
            local ok, m = pcall(vim.fn.matchstrpos, line, ctx.search, at)
            if not ok or m[2] < 0 then break end
            found = found or {}
            found[#found + 1] = { m[2], m[3] }
            at = math.max(m[3], m[2] + 1)
        end
    end
    if v or found then
        state.highlight = function(b)
            if v and b >= v[1] and b <= v[2] then return 'Visual' end
            for _, m in ipairs(found or {}) do
                if b >= m[1] and b < m[2] then return 'Search' end
            end
        end
    end
    return state, sig
end

local function draw_table_row(last, buf, t, row, ctx)
    local state, sig = table_row_state(buf, row, ctx)
    t.draw(row, state)
    if not t.tall[row] and not state.raw then sig = '' end
    last.sigs[row] = sig
end

local function table_at(last, row)
    for _, t in ipairs(last and last.tables or {}) do
        if row >= t.first and row <= t.last then return t end
    end
end

-- A table row stays rendered under the cursor, except while inserting, and a clipped
-- code row always; other rows reveal their source.
local function sync_concealcursor(win)
    if vim.w[win].read_mode_active or not saved_state[win] then return end
    local last = rendered[win]
    local row = vim.api.nvim_win_get_cursor(win)[1] - 1
    local want = last and (last.clips[row] and 'nvic' or table_at(last, row) and 'nvc')
        or saved_state[win].concealcursor
    if vim.wo[win].concealcursor ~= want then vim.wo[win].concealcursor = want end
end

-- End the screen rows of a line at `pad_width`, where 'linebreak' can't.
local function pad_row(view, last_render, row, text, full, runs, inserts, breaks)
    local indent = text:match('^%s*#') and 0 or M.compute_indent(text)
    for _, fill in ipairs(wrap_text.fills(text, full, last_render.pad_width, indent, runs, inserts, breaks)) do
        vim.api.nvim_buf_set_extmark(view.buf, view.wrap, row, fill[1], {
            virt_text = { { string.rep(' ', fill[2]) } }, virt_text_pos = 'inline', hl_mode = 'combine',
        })
    end
    last_render.fills[row] = true
end

-- Keep a code line on one screen row. `inserts` are its inline virt_texts, `cursor`
-- the cursor byte when it is on the row.
local function clip_row(view, last_render, row, text, full, inserts, cursor)
    local prev = last_render.clips[row]
    last_render.clips[row] = nil
    local start = math.min(last_render.code[row], #text)
    local extra = 0
    for _, insert in ipairs(inserts or {}) do extra = extra + insert.w end
    local col = wrap_text.dw(text:sub(1, start)) + extra
    local width = vim.fn.strdisplaywidth(text:sub(start + 1), col)
    -- Inserting at the end of the line takes one more column.
    if col + width + (cursor == #text and 1 or 0) <= full then return end
    local from, stop = wrap_text.clip(text, start, col, full - col, cursor, prev and prev[1])
    local function conceal(first, last, char)
        vim.api.nvim_buf_set_extmark(view.buf, view.wrap, row, first, {
            end_col = last, conceal = char, hl_group = 'RendermarkCodeInfo',
        })
    end
    if from > start then
        conceal(start, from, '…')
        -- Nvim misplaces a tab drawn after concealed text.
        for b in text:sub(from + 1, stop):gmatch('()\t') do conceal(from + b - 1, from + b, ' ') end
    end
    if stop < #text then conceal(stop, #text, '…') end
    last_render.clips[row] = { from > start and from or 0, stop < #text and stop or math.huge }
end

-- The cursor left the shown part of its clipped code row.
local function outside_clip(last, cursor)
    local clip = last.clips[cursor[1] - 1]
    return clip ~= nil and (cursor[2] < clip[1] or cursor[2] >= clip[2])
end

-- Lay out tables, code and padded rows of one visible range [first, last).
local function render_range(win, view, last_render, first, last, full, cursor_row, images_active)
    local buf = view.buf
    local ts_ok, parser = pcall(vim.treesitter.get_parser, buf, 'markdown')
    if not ts_ok or not parser then return end
    local ok_tree, trees = pcall(function() return parser:parse({ first, last }) end)
    local tree = ok_tree and trees and trees[1]
    if not tree then return end
    local root, skip, code = tree:root(), {}, {}
    local cq = get_code_query()
    if cq then
        for _, node in cq:iter_captures(root, buf, first, last) do
            local r1, c1, r2, c2 = node:range()
            if c2 == 0 then r2 = r2 - 1 end -- node ends at start of r2: exclude r2
            for l = r1, r2 do skip[l] = true end
            if node:type() ~= 'minus_metadata' then
                -- Inside a quote the node also covers the next row's '> '.
                local tail = c2 > 0 and vim.api.nvim_buf_get_text(buf, r2, 0, r2, c2, {})[1]
                if tail and tail:match('^[%s>]*$') then r2 = r2 - 1 end
                -- Not the opening fence: a clipped cursor row would hide its backticks.
                if node:type() == 'fenced_code_block' then r1 = r1 + 1 end
                for l = math.max(r1, first), math.min(r2, last - 1) do code[l] = c1 end
            end
        end
    end
    local tables = {}
    for _, t in ipairs(table_state.find_tables(buf, root, first, last)) do
        for l = t[1], t[2] do skip[l] = true end
        if not table_at(last_render, t[1]) then tables[#tables + 1] = t end
    end

    for row = first, last - 1 do last_render.unpadded[row] = skip[row] end
    local padded = {}
    local image = images_active and require('nvim_config.rendermark.image') or nil
    for row = first, last - 1 do
        last_render.fills[row] = nil
        last_render.code[row] = not html.is_hidden(buf, row) and code[row] or nil
        if not last_render.code[row] or row + 1 ~= cursor_row then last_render.clips[row] = nil end
        if not skip[row] and not html.is_hidden(buf, row) then
            local breaks = html.breaks(buf, row)
            local text = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ''
            -- rendermark.image lays out image-link lines itself.
            if image and image.line_has_image_link(text, buf) then
                last_render.unpadded[row] = true
            elseif last_render.pad_width then
                padded[#padded + 1] = { row = row, text = text, breaks = breaks }
            end
        end
    end
    if #tables == 0 and #padded == 0 and next(code) == nil then return end

    -- Foreign extmark metrics, so the layout matches the displayed width.
    local img_ns = vim.api.nvim_create_namespace('rendermark_neopp_images')
    local conceals, inserts = inline_style.collect_deco(buf, first, last, view.wrap, img_ns,
        function(ns_id) return views.visible(view, ns_id) end)
    for row = first, last - 1 do
        if last_render.code[row] then
            local text = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ''
            clip_row(view, last_render, row, text, full, inserts[row],
                row + 1 == cursor_row and vim.api.nvim_win_get_cursor(win)[2] or nil)
        end
    end
    if #tables == 0 and #padded == 0 then return end
    local inline = inline_style.collect_inline(parser, buf, first, last, conceals)

    for _, item in ipairs(padded) do
        local row, bytes = item.row, #item.text
        for _, insert in ipairs(inserts[row] or {}) do bytes = bytes + insert.w end
        if item.breaks or bytes > last_render.pad_width then
            pad_row(view, last_render, row, item.text, full, row + 1 ~= cursor_row and inline[row] or nil,
                inserts[row], item.breaks)
        end
    end

    for _, t in ipairs(tables) do
        local folded = vim.api.nvim_win_call(win, function()
            local rows = {}
            for row = t[1], t[2] do
                rows[row] = vim.fn.foldclosed(row + 1) ~= -1
            end
            return rows
        end)
        local grid = table_render.layout_table(buf, t[1], t[2], math.min(config.max_width or math.huge, full - config.right_pad),
            inline, config, view.wrap, t[3], folded, table_state.window(win))
        if grid then last_render.tables[#last_render.tables + 1] = grid end
    end
end

-- Draw the table rows in view whose state changed. Returns whether any was drawn.
local function draw_tables(win, buf, segs)
    local last = rendered[win]
    if #last.tables == 0 then return false end
    local ctx, drawn = table_context(win), false
    for _, seg in ipairs(segs) do
        for row = seg[1], seg[2] - 1 do
            local t = table_at(last, row)
            if t then
                local old = last.sigs[row]
                local _, sig = table_row_state(buf, row, ctx, t.tall[row] or false)
                if old == nil or old ~= sig then
                    draw_table_row(last, buf, t, row, ctx)
                    drawn = true
                end
            end
        end
    end
    return drawn
end

-- Columns after which rows end by padding, or nil when 'linebreak' wraps them.
-- 'linebreak' counts padding as part of a word, so a window uses one or the other.
local function padding_width(win, buf, full)
    local limit = config.max_width and config.max_width > 0 and config.max_width or math.huge
    local pad = (limit < full or html.has_breaks(buf)) and math.min(limit, full - 1) or nil
    if vim.wo[win].linebreak ~= (pad == nil) then vim.wo[win].linebreak = pad == nil end
    return pad
end

local function paint_deco(view, segs, rule_width, cursor_row, pad_width)
    deco.clear(view.buf, nil, nil, view.deco)
    for _, seg in ipairs(segs) do
        deco.render_range(view.buf, seg[1], seg[2], rule_width, cursor_row, view.deco, pad_width)
    end
end

local function text_width(win, info)
    local width = vim.api.nvim_win_get_width(win) - info.textoff
    if config.max_width and config.max_width > 0 then
        width = math.min(width, config.max_width)
    end
    return width
end

-- Everything besides the cursor row that a render depends on.
local function view_key(win, buf, info, images_active, tick)
    local m = deco.metrics()
    return table.concat({
        buf, tick or vim.api.nvim_buf_get_changedtick(buf), info.width, info.height,
        info.textoff, info.topline, tostring(vim.w[win].read_mode_active),
        tostring(images_active), m.heading, m.checkbox,
    }, ':')
end

-- Other plugins' extmarks feed collect_deco; any change there needs a full render.
local own_ns
local function foreign_sig(buf, segs)
    if not own_ns then
        own_ns = {}
        for _, name in ipairs({ 'rendermark_html_state', 'rendermark_neopp_images' }) do
            own_ns[vim.api.nvim_create_namespace(name)] = true
        end
    end
    local image_namespaces = require('nvim_config.rendermark.image.extmarks').owned_namespaces()
    local parts = {}
    for _, seg in ipairs(segs) do
        local marks = vim.api.nvim_buf_get_extmarks(buf, -1, { seg[1], 0 }, { seg[2] - 1, -1 },
            { details = true })
        for _, m in ipairs(marks) do
            local d = m[4]
            if not own_ns[d.ns_id] and not views.owned(d.ns_id) and not image_namespaces[d.ns_id] then
                local text = {}
                for _, ch in ipairs(d.virt_text or {}) do
                    text[#text + 1] = ch[1]
                end
                parts[#parts + 1] = table.concat({
                    d.ns_id, m[2], m[3], d.end_row or '', d.end_col or '',
                    d.conceal or '', tostring(d.hl_group), d.priority or '',
                    d.virt_text_pos or '', table.concat(text),
                }, ':')
            end
        end
    end
    return table.concat(parts, '|')
end

-- Nvim keeps a line's virt_lines above the first line out of view until asked.
local function show_first_border(win, info)
    local last = rendered[win]
    if info.topline ~= 1 or last.topline == 1 or html.passing() or not table_at(last, 0) then return end
    vim.api.nvim_win_call(win, function()
        if vim.fn.winsaveview().topfill == 0 then vim.fn.winrestview({ topfill = 1 }) end
    end)
end

-- A cursor row whose virt_lines outgrow the window can't keep a scrolloff margin;
-- nvim then snaps topline back and C-e/C-y stall on tall images.
local function sync_scrolloff(win, buf, info, images_active)
    if vim.w[win].read_mode_active or not saved_state[win] then return end
    local want = saved_state[win].scrolloff
    if images_active and want ~= 0 then
        local image = require('nvim_config.rendermark.image')
        for _, text in ipairs(vim.api.nvim_buf_get_lines(buf, math.max(0, info.topline - 2), info.botline + 1, false)) do
            if image.line_has_image_link(text, buf) then want = 0; break end
        end
    end
    if vim.wo[win].scrolloff ~= want then vim.wo[win].scrolloff = want end
end

local function drop_window(win)
    if rendered[win] then table_state.drop_window(win, rendered[win].buf) end
    rendered[win] = nil
    views.drop(win)
end

local function clear_render(buf)
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do drop_window(win) end
    for _, name in ipairs(render_namespaces) do vim.api.nvim_buf_clear_namespace(buf, name, 0, -1) end
    table_rows[buf], table_ticks[buf] = nil, nil
    html.clear(buf)
end

local schedule_refresh

-- Other windows on the buffer that no longer match its text or namespaces.
local function refresh_siblings(win, buf)
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    for _, other in ipairs(vim.fn.win_findbuf(buf)) do
        if other ~= win and saved_state[other] and not diff.active(other) then
            local last = rendered[other]
            local _, changed = views.get(other)
            if changed or last and last.tick ~= tick then
                rendered[other] = nil
                schedule_refresh(other)
            end
        end
    end
end

function M.refresh(win, after_edit)
    if not win or win == 0 then
        win = vim.api.nvim_get_current_win()
    end
    if not vim.api.nvim_win_is_valid(win) or diff.active(win) then
        return
    end
    local buf = vim.api.nvim_win_get_buf(win)
    if not buffer_enabled(buf) then
        return
    end
    if not vim.wo[win].wrap then vim.wo[win].wrap = true end
    local info = vim.fn.getwininfo(win)[1]
    local images_active = require('nvim_config.rendermark.image').is_active()
    local width = text_width(win, info)
    if width - config.right_pad < config.min_text_width then
        drop_window(win)
        if #vim.fn.win_findbuf(buf) == 1 then clear_render(buf) end
        return
    end
    if is_markdown_buffer(buf) then deco.visible_fences(buf, true) end

    local view, changed = views.get(win)
    local last = not changed and rendered[win] or nil
    if after_edit and last and not vim.w[win].read_mode_active then
        local tick = vim.api.nvim_buf_get_changedtick(buf)
        local cursor_row = vim.api.nvim_win_get_cursor(win)[1]
        if last.tick ~= tick and last.cursor == cursor_row and not last.fills[cursor_row - 1]
            and last.key == view_key(win, buf, info, images_active, last.tick) then
            local segs = visible_segments(win, math.max(1, info.topline - 1), info.botline)
            if last.foreign == foreign_sig(buf, segs)
                and html.reuse_prose(buf, cursor_row - 1, last.tick, segs, view.html) then
                -- The current source row is already raw. The other rows are unchanged.
                last.tick = tick
                last.key = view_key(win, buf, info, images_active, tick)
                typing[win] = nil
                refresh_siblings(win, buf)
                return
            end
        end
    end

    vim.api.nvim_buf_clear_namespace(buf, view.wrap, 0, -1)
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    if table_ticks[buf] ~= tick then table_rows[buf], table_ticks[buf] = {}, tick end
    table_state.drop_window(win, buf)
    -- read_mode wraps the cursor line too: -1 matches no line.
    local cursor_row = vim.w[win].read_mode_active and -1
        or vim.api.nvim_win_get_cursor(win)[1]
    -- Keep the line above topline decorated so Ctrl-Y scrolls one row at a time.
    local segs = visible_segments(win, math.max(1, info.topline - 1), info.botline)
    local full = vim.api.nvim_win_get_width(win) - info.textoff
    html.refresh(buf, cursor_row - 1, segs, full, view.html)
    -- Decorations first: collect_deco snapshots them for line widths.
    local pad_width = padding_width(win, buf, full)
    paint_deco(view, segs, full, cursor_row, pad_width)
    local covered = {}
    for _, seg in ipairs(segs) do
        for row = seg[1], seg[2] - 1 do covered[row] = true end
    end
    local render = {
        buf = buf, key = view_key(win, buf, info, images_active), foreign = foreign_sig(buf, segs),
        tick = tick, cursor = cursor_row, covered = covered,
        tables = {}, sigs = {}, fills = {}, unpadded = {}, pad_width = pad_width, topline = last and last.topline,
        code = {}, clips = {},
    }
    if last and last.buf == buf and last.cursor == cursor_row then
        render.clips[cursor_row - 1] = last.clips[cursor_row - 1] -- keeps its scroll position
    end
    rendered[win] = render
    typing[win] = nil
    for _, seg in ipairs(segs) do
        render_range(win, view, render, seg[1], seg[2], full, cursor_row, images_active)
    end
    draw_tables(win, buf, segs)
    show_first_border(win, info)
    render.topline = info.topline
    sync_concealcursor(win)
    sync_scrolloff(win, buf, info, images_active)
    refresh_siblings(win, buf)
    win_settled[win] = true
    if images_active then require('nvim_config.rendermark.image').schedule_image_sync() end
end

local function layout_sig(buf, ranges)
    local parts = {}
    for _, r in ipairs(ranges) do
        local marks = vim.api.nvim_buf_get_extmarks(buf, -1, { r[1], 0 }, { r[2] - 1, -1 },
            { details = true, type = 'virt_lines' })
        for _, m in ipairs(marks) do
            parts[#parts + 1] = m[2] .. '=' .. #(m[4].virt_lines or {})
        end
        for row = r[1], r[2] - 1 do
            for _, img in ipairs(M.table_row(buf, row) or {}) do
                local l = img.table_layout
                parts[#parts + 1] = table.concat({ row, l.row, l.col, l.width, l.height }, ',')
            end
        end
    end
    return table.concat(parts, '|')
end

-- Cursor-only refresh: re-render the old and new cursor rows (and rows that came
-- into view), else fall back to a full refresh when anything else changed.
local function refresh_cursor(win)
    if not vim.api.nvim_win_is_valid(win) or diff.active(win) then
        return
    end
    local buf = vim.api.nvim_win_get_buf(win)
    local last = rendered[win]
    if not last or last.buf ~= buf or not buffer_enabled(buf) then
        return M.refresh(win)
    end
    local view, changed = views.get(win)
    if changed then return M.refresh(win) end
    if is_markdown_buffer(buf) then deco.visible_fences(buf, true) end
    local cursor_row = vim.w[win].read_mode_active and -1
        or vim.api.nvim_win_get_cursor(win)[1]
    local info = vim.fn.getwininfo(win)[1]
    local images_active = require('nvim_config.rendermark.image').is_active()
    local key = view_key(win, buf, info, images_active)
    if key ~= last.key then
        -- Typing on the cursor row: the debounced refresh renders it.
        if typing[win] and cursor_row == last.cursor then
            return
        end
        return M.refresh(win, true)
    end
    local segs = visible_segments(win, math.max(1, info.topline - 1), info.botline)
    local next_row = math.max(0, info.topline - 2)
    for _, seg in ipairs(segs) do
        for row = next_row, seg[1] - 1 do
            if last.covered[row] then return M.refresh(win) end
        end
        next_row = seg[2]
    end
    for row = next_row, info.botline - 1 do
        if last.covered[row] then return M.refresh(win) end
    end
    if foreign_sig(buf, segs) ~= last.foreign then
        return M.refresh(win)
    end

    local rows = {}
    if cursor_row ~= last.cursor then
        if last.cursor > 0 then rows[#rows + 1] = { last.cursor - 1, last.cursor } end
        if cursor_row > 0 then rows[#rows + 1] = { cursor_row - 1, cursor_row } end
    elseif cursor_row > 0 and outside_clip(last, vim.api.nvim_win_get_cursor(win)) then
        rows[#rows + 1] = { cursor_row - 1, cursor_row }
    end
    -- A height change on the last render can pull undecorated rows into view.
    for _, seg in ipairs(segs) do
        for row = seg[1], seg[2] - 1 do
            if not last.covered[row] then
                local t = table_at(last, row)
                -- An opened fold: its table and images were laid out without it.
                if images_active or t and t.folded[row] then return M.refresh(win) end
                rows[#rows + 1] = { row, row + 1 }
            end
        end
    end
    local ranges = {}
    table.sort(rows, function(a, b) return a[1] < b[1] end)
    for _, r in ipairs(rows) do
        local prev = ranges[#ranges]
        if prev and r[1] <= prev[2] then
            prev[2] = math.max(prev[2], r[2])
        else
            ranges[#ranges + 1] = { r[1], r[2] }
        end
    end

    local before = images_active and layout_sig(buf, ranges)
    local full = vim.api.nvim_win_get_width(win) - info.textoff
    if #ranges > 0 then html.refresh(buf, cursor_row - 1, segs, full, view.html) end
    for _, r in ipairs(ranges) do
        for row = r[1], r[2] - 1 do
            -- Table rows are redrawn below, when their state changed.
            if not table_at(last, row) then vim.api.nvim_buf_clear_namespace(buf, view.wrap, row, row + 1) end
        end
        deco.clear(buf, r[1], r[2], view.deco)
        deco.render_range(buf, r[1], r[2], full, cursor_row, view.deco, last.pad_width)
    end
    for _, r in ipairs(ranges) do
        render_range(win, view, last, r[1], r[2], full, cursor_row, images_active)
        for row = r[1], r[2] - 1 do last.covered[row] = true end
    end
    last.cursor = cursor_row
    local drawn = draw_tables(win, buf, segs)
    sync_concealcursor(win)
    if #ranges == 0 and not drawn then return end
    win_settled[win] = true
    if images_active and layout_sig(buf, ranges) ~= before then
        require('nvim_config.rendermark.image').schedule_image_sync()
    end
end

local pending = {} -- win -> 'full' | 'edit' | 'cursor'
function schedule_refresh(win, cursor_only, after_edit)
    if not win or win == 0 then
        win = vim.api.nvim_get_current_win()
    end
    local mode = cursor_only and 'cursor' or (after_edit and 'edit' or 'full')
    if pending[win] then
        if pending[win] == 'cursor' or mode == 'full' then pending[win] = mode end
        return
    end
    pending[win] = mode
    -- Double-deferred to run after foreign decorators' own scheduled callbacks.
    vim.schedule(function()
        vim.schedule(function()
            local mode = pending[win]
            pending[win] = nil
            if mode == 'cursor' then
                refresh_cursor(win)
            else
                M.refresh(win, mode == 'edit')
            end
        end)
    end)
end

-- Typing on the cursor row changes nothing else on screen until it pauses.
local function schedule_typing_refresh(win)
    local gen = (typing[win] or 0) + 1
    typing[win] = gen
    vim.defer_fn(function()
        if typing[win] == gen then
            typing[win] = nil
            schedule_refresh(win, false, true)
        end
    end, TYPING_DEBOUNCE_MS)
end

-- Crossing a code fence row repaints synchronously; the deferred refresh would flicker.
local last_cursor_row = {}

local function looks_like_fence(buf, lnum)
    local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1]
    return line ~= nil and line:match('^%s*[`~][`~][`~]') ~= nil
end

-- Only the two rows change: the fence bar yields to the source under the cursor.
local function repaint_deco_now(win, buf, rows)
    local info = vim.fn.getwininfo(win)[1]
    if not info then
        return
    end
    local cursor_row = vim.w[win].read_mode_active and -1
        or vim.api.nvim_win_get_cursor(win)[1]
    local rule_width = vim.api.nvim_win_get_width(win) - info.textoff
    local view = views.get(win)
    for _, row in ipairs(rows) do
        deco.clear(buf, row - 1, row, view.deco)
        deco.render_range(buf, row - 1, row, rule_width, cursor_row, view.deco,
            rendered[win] and rendered[win].pad_width)
    end
end

-- 'statuscolumn': signs + numbers (real lines only) + reading margin.
local function build_statuscolumn(pad)
    local num = "%{(&nu||&rnu) ? (v:virtnum!=0 ? '' : (v:relnum==0 ? (&nu ? v:lnum : v:relnum) : (&rnu ? v:relnum : v:lnum))) : ''}"
    return '%s%=' .. num .. string.rep(' ', pad)
end

-- Mouse targets that are not source text: a details marker, and wrapped rows of a
-- table cell. Everything else is placed by the native click before the release.
local function on_click()
    local mouse = vim.fn.getmousepos()
    local win = mouse.winid
    if not rendered[win] or mouse.line == 0 or html.click(mouse) then return end
    local row = mouse.line - 1
    local t = table_at(rendered[win], row)
    local block = t and t.hits[row]
    if not block or win ~= vim.api.nvim_get_current_win() then return end
    local screen_row = mouse.screenrow - vim.fn.screenpos(win, mouse.line, 1).row + 1
    local info = vim.fn.getwininfo(win)[1]
    local byte = screen_row > 1
        and table_render.byte_at(block, screen_row, mouse.screencol - info.wincol - info.textoff)
    if byte then vim.api.nvim_win_set_cursor(win, { mouse.line, byte }) end
end

local function map_mouse(buf)
    vim.keymap.set('n', '<LeftRelease>', on_click, { buffer = buf, desc = 'Toggle details or enter a table cell' })
    -- The second press of a double click must not select the marker just toggled.
    vim.keymap.set('n', '<2-LeftMouse>', function()
        return html.on_marker(vim.fn.getmousepos()) and '' or '<2-LeftMouse>'
    end, { buffer = buf, expr = true, desc = 'Select a word' })
end

local saved_options = { 'wrap', 'linebreak', 'showbreak', 'smoothscroll', 'breakindent', 'breakindentopt',
    'statuscolumn', 'conceallevel', 'concealcursor', 'scrolloff' }

function M.apply(win)
    win = win or 0
    local w = win == 0 and vim.api.nvim_get_current_win() or win
    if diff.active(w) then return end
    local buf = vim.api.nvim_win_get_buf(w)

    if saved_state[w] == nil then
        -- A split copies the options this module set in its source window.
        local source = saved_state[vim.fn.win_getid(vim.fn.winnr('#'))]
        local inherited = source and source.buf == buf and vim.wo[w].breakindentopt == 'list:-1'
        saved_state[w] = { buf = buf }
        for _, name in ipairs(saved_options) do
            if inherited then saved_state[w][name] = source[name] else saved_state[w][name] = vim.wo[w][name] end
        end
    end

    vim.b[buf].markdown_visual_wrap = true
    vim.wo[w].wrap = true
    vim.wo[w].showbreak = 'NONE'
    vim.wo[w].smoothscroll = true
    vim.wo[w].breakindent = true
    vim.wo[w].breakindentopt = 'list:-1' -- hang under the 'formatlistpat' match
    list_patterns[buf] = list_patterns[buf] or vim.bo[buf].formatlistpat
    vim.bo[buf].formatlistpat = deco.list_pattern()
    if is_markdown_buffer(buf) then map_mouse(buf) end
    if config.left_pad > 0 then
        vim.wo[w].statuscolumn = build_statuscolumn(config.left_pad)
    end
    if vim.wo[w].conceallevel < 2 then
        vim.wo[w].conceallevel = 2
    end
    if is_markdown_buffer(buf) then
        deco.visible_fences(buf, true)
    elseif not vim.treesitter.highlighter.active[buf] then
        pcall(vim.treesitter.start, buf)
    end

    schedule_refresh(w)
end

local function restore_window(w)
    drop_window(w)
    local saved = saved_state[w]
    if saved then
        for _, name in ipairs(saved_options) do vim.wo[w][name] = saved[name] end
        saved_state[w] = nil
    end
end

local function disable_buffer(buf)
    clear_render(buf)
    vim.b[buf].markdown_visual_wrap = false
    deco.visible_fences(buf, false)
    -- A filetype change has already reset the option.
    if vim.bo[buf].formatlistpat == deco.list_pattern() then vim.bo[buf].formatlistpat = list_patterns[buf] end
    list_patterns[buf] = nil
    for _, w in ipairs(vim.fn.win_findbuf(buf)) do
        restore_window(w)
    end
    if require('nvim_config.rendermark.image').is_active() then
        require('nvim_config.rendermark.image').schedule_image_sync()
    end
end

function M.disable(win)
    disable_buffer(vim.api.nvim_win_get_buf(win or 0))
end

function M.toggle()
    if diff.active(vim.api.nvim_get_current_win()) then return end
    if vim.b.markdown_visual_wrap then
        M.disable(0)
    else
        M.apply(0)
    end
end

local function apply_window(win)
    local buf = vim.api.nvim_win_get_buf(win)
    if diff.active(win) then
        if not diff_options[win] then
            restore_window(win)
            diff_options[win] = { wrap = vim.wo[win].wrap, conceallevel = vim.wo[win].conceallevel }
            for _, other in ipairs(vim.fn.win_findbuf(buf)) do
                if not diff.active(other) then schedule_refresh(other) end
            end
        end
        if vim.wo[win].wrap then vim.wo[win].wrap = false end
        if vim.wo[win].conceallevel ~= 0 then vim.wo[win].conceallevel = 0 end
        return
    end
    if diff_options[win] then
        if diff_options[win].wrap then vim.wo[win].wrap = true end
        vim.wo[win].conceallevel = diff_options[win].conceallevel
        diff_options[win] = nil
    end
    if saved_state[win] and saved_state[win].buf ~= buf then restore_window(win) end
    if vim.g.markdown_visual_wrap_enabled == false then return end
    -- Skip floating previews (LSP hover etc.); nvim styles those itself.
    if vim.api.nvim_win_get_config(win).relative ~= '' then return end
    if is_markdown_buffer(buf) then
        M.apply(win)
    elseif vim.b[buf].markdown_visual_wrap then
        disable_buffer(buf)
    end
end

local function sync_diff()
    diff.scope(render_namespaces)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if diff.active(win) or diff_options[win] then apply_window(win) end
    end
end

local function normalize_markdown_undo(buf)
    local undo = vim.b[buf].undo_ftplugin
    if not undo then return end
    -- Some runtimes install the same normal-mode maps in markdown.vim and
    -- markdown.lua. The second unmap reports E31 when changing filetype.
    local duplicate = 'sil! exe "nunmap <buffer> ]]" | sil! exe "nunmap <buffer> [["'
    local start, finish = undo:find(duplicate, 1, true)
    if start and undo:find('sil! nunmap <buffer> [[|sil! nunmap <buffer> ]]', 1, true) then
        vim.b[buf].undo_ftplugin = undo:sub(1, start - 1) .. undo:sub(finish + 1)
    end
end

local function blend(fg, bg, t)
    local function ch(shift)
        local a, b = bit.band(bit.rshift(fg, shift), 255), bit.band(bit.rshift(bg, shift), 255)
        return math.floor(a + (b - a) * t + 0.5)
    end
    return ch(16) * 65536 + ch(8) * 256 + ch(0)
end

local function define_border_hl()
    local normal = vim.api.nvim_get_hl(0, { name = 'Normal', link = false })
    local fade = math.max(0, math.min(1, tonumber(config.table_border_fade) or defaults.table_border_fade))
    if not normal.fg or not normal.bg then
        vim.api.nvim_set_hl(0, 'RendermarkTableBorder', { link = 'Comment', default = true })
        return
    end
    vim.api.nvim_set_hl(0, 'RendermarkTableBorder', { fg = blend(normal.fg, normal.bg, fade) })
end

function M.setup(opts)
    config = vim.tbl_deep_extend('force', vim.deepcopy(defaults), opts or {})
    define_border_hl()
    table_state.set_enabled(config.table)
    vim.g.markdown_visual_wrap_enabled = config.markdown

    group = vim.api.nvim_create_augroup('markdown_visual_wrap', { clear = true })
    vim.api.nvim_create_autocmd('ColorScheme', { group = group, callback = define_border_hl })
    vim.api.nvim_create_autocmd('User', {
        group = group,
        pattern = 'ReadModeChanged',
        callback = function(event)
            local data = event.data
            if data and vim.api.nvim_win_is_valid(data.win)
                and vim.api.nvim_win_get_buf(data.win) == data.buf then
                pcall(M.refresh, data.win)
            end
        end,
    })
    vim.api.nvim_create_autocmd('User', {
        group = group,
        pattern = 'MarkdownDetailsChanged',
        callback = function(event)
            local data = event.data
            if data and vim.api.nvim_win_is_valid(data.win)
                and vim.api.nvim_win_get_buf(data.win) == data.buf then
                M.refresh(data.win)
                for _, other in ipairs(vim.fn.win_findbuf(data.buf)) do
                    if other ~= data.win and rendered[other] then schedule_refresh(other) end
                end
            end
        end,
    })
    vim.api.nvim_create_autocmd('BufWipeout', {
        group = group,
        callback = function(a) table_rows[a.buf], table_ticks[a.buf], list_patterns[a.buf] = nil, nil, nil end,
    })

    vim.api.nvim_create_user_command('MarkdownWrapToggle', function()
        if vim.g.markdown_visual_wrap_enabled == false then
            vim.g.markdown_visual_wrap_enabled = true
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                if vim.api.nvim_win_get_config(win).relative == ''
                    and is_markdown_buffer(vim.api.nvim_win_get_buf(win)) then
                    M.apply(win)
                end
            end
        else
            vim.g.markdown_visual_wrap_enabled = false
            for _, buf in ipairs(vim.api.nvim_list_bufs()) do
                if vim.api.nvim_buf_is_loaded(buf) and vim.b[buf].markdown_visual_wrap then
                    disable_buffer(buf)
                end
            end
        end
    end, {})

    vim.api.nvim_create_autocmd('OptionSet', {
        group = group,
        pattern = { 'diff', 'wrap', 'conceallevel' },
        callback = function(a)
            local win = vim.api.nvim_get_current_win()
            if a.match == 'diff' then
                -- :diffoff restores native window options after toggling 'diff'.
                vim.schedule(sync_diff)
            elseif diff.active(win) then
                if vim.wo[win].wrap then vim.wo[win].wrap = false end
                if vim.wo[win].conceallevel ~= 0 then vim.wo[win].conceallevel = 0 end
            elseif a.match == 'wrap' and saved_state[win] and not vim.wo.wrap then
                vim.wo.wrap = true -- the layout relies on it
                schedule_refresh(win)
            end
        end,
    })

    vim.api.nvim_create_autocmd('FileType', {
        group = group,
        callback = function(a)
            if config.markdown and is_markdown_buffer(a.buf) then normalize_markdown_undo(a.buf) end
            sync_diff()
            apply_window(vim.api.nvim_get_current_win())
        end,
    })

    vim.api.nvim_create_autocmd({ 'BufWinEnter', 'WinEnter', 'VimEnter' }, {
        group = group,
        callback = function()
            sync_diff()
            apply_window(vim.api.nvim_get_current_win())
        end,
    })

    vim.api.nvim_create_autocmd('WinClosed', {
        group = group,
        callback = function(a)
            diff_options[tonumber(a.match)] = nil
            vim.schedule(function()
                sync_diff()
                -- A buffer left with one window goes back to the shared namespaces.
                for win in pairs(saved_state) do
                    if vim.api.nvim_win_is_valid(win) and not diff.active(win) then
                        local _, changed = views.get(win)
                        if changed then schedule_refresh(win) end
                    end
                end
            end)
        end,
    })

    if not config.markdown then
        return
    end

    -- Table dimensions depend on image availability and the GUI's cell metrics.
    vim.api.nvim_create_autocmd('User', {
        group = group,
        pattern = { 'NeoppReady', 'NeoppMetrics' },
        callback = function()
            for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
                if buffer_enabled(vim.api.nvim_win_get_buf(win)) then schedule_refresh(win) end
            end
        end,
    })

    -- Folds fire no autocmd, so detect them here: botline changed, topline didn't.
    vim.api.nvim_set_decoration_provider(
        vim.api.nvim_create_namespace('markdown_visual_wrap_watch'), {
            on_win = function(_, win, buf, top, bot)
                if diff.active(win) or not buffer_enabled(buf) then
                    return
                end
                local seen = win_seen[win]
                local search = vim.v.hlsearch .. vim.fn.getreg('/')
                if seen and seen[3] ~= search and rendered[win] and #rendered[win].tables > 0 then
                    schedule_refresh(win, true)
                end
                win_seen[win] = { top, bot, search }
                -- Only record the first draw after a refresh, or they re-trigger.
                if win_settled[win] then
                    win_settled[win] = nil
                    return
                end
                if seen and seen[1] == top and seen[2] ~= bot then
                    schedule_refresh(win, true)
                end
            end,
        })

    vim.api.nvim_create_autocmd('WinClosed', {
        group = group,
        callback = function(a)
            local win = tonumber(a.match)
            win_seen[win], win_settled[win] = nil, nil
            last_cursor_row[win] = nil
            drop_window(win)
            typing[win] = nil
            saved_state[win] = nil
        end,
    })

    vim.api.nvim_create_autocmd({
        'WinScrolled', 'WinResized', 'VimResized',
        'TextChanged', 'TextChangedI',
        'CursorMoved', 'CursorMovedI',
        'InsertEnter', 'InsertLeave', 'ModeChanged',
    }, {
        group = group,
        callback = function(a)
            if a.event == 'WinResized' or a.event == 'VimResized' then
                -- Resized windows need not be the focused one (e.g. :vsplit).
                for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
                    if buffer_enabled(vim.api.nvim_win_get_buf(w)) then schedule_refresh(w) end
                end
                return
            end
            local buf = vim.api.nvim_get_current_buf()
            if not buffer_enabled(buf) then
                return
            end
            local win = vim.api.nvim_get_current_win()
            if diff.active(win) then return end
            if a.event == 'CursorMoved' or a.event == 'CursorMovedI' then
                local row = vim.api.nvim_win_get_cursor(win)[1]
                local prev = last_cursor_row[win]
                if html.skip_hidden(win, prev) then
                    row = vim.api.nvim_win_get_cursor(win)[1]
                end
                last_cursor_row[win] = row
                if prev ~= row
                    and (looks_like_fence(buf, row) or (prev and looks_like_fence(buf, prev))) then
                    repaint_deco_now(win, buf, { row, prev })
                end
                sync_concealcursor(win)
                local last = rendered[win]
                if last and prev ~= row and (last.fills[row - 1] or prev and last.fills[prev - 1]) then
                    refresh_cursor(win) -- the padding differs under the cursor
                elseif last and not vim.w[win].read_mode_active
                    and outside_clip(last, vim.api.nvim_win_get_cursor(win)) then
                    refresh_cursor(win) -- the cursor is on concealed code
                end
                schedule_refresh(win, true)
            elseif a.event == 'ModeChanged' then
                if a.match:find('[vV\22]') then schedule_refresh(win, true) end
            elseif a.event == 'InsertEnter' then
                -- A table row turns into its source; other cursor rows already are.
                if rendered[win] and table_at(rendered[win], vim.api.nvim_win_get_cursor(win)[1] - 1) then
                    refresh_cursor(win)
                end
                schedule_refresh(win, true)
            elseif a.event == 'TextChangedI' and rendered[win]
                and rendered[win].cursor == vim.api.nvim_win_get_cursor(win)[1] then
                local last, row = rendered[win], vim.api.nvim_win_get_cursor(win)[1]
                if last.pad_width and not last.unpadded[row - 1] then
                    -- Stale padding would tear the row being typed.
                    local info = vim.fn.getwininfo(win)[1]
                    local view = views.get(win)
                    local text = vim.api.nvim_get_current_line()
                    vim.api.nvim_buf_clear_namespace(buf, view.wrap, row - 1, row)
                    pad_row(view, last, row - 1, text, info.width - info.textoff, nil, nil, html.line_breaks(text))
                elseif last.code[row - 1] then
                    -- Stale clipping would wrap the row or hide the typed text.
                    local info = vim.fn.getwininfo(win)[1]
                    local view = views.get(win)
                    vim.api.nvim_buf_clear_namespace(buf, view.wrap, row - 1, row)
                    local _, inserts = inline_style.collect_deco(buf, row - 1, row, view.wrap, -1,
                        function(ns_id) return views.visible(view, ns_id) end)
                    clip_row(view, last, row - 1, vim.api.nvim_get_current_line(), info.width - info.textoff,
                        inserts[row - 1], vim.api.nvim_win_get_cursor(win)[2])
                    sync_concealcursor(win)
                end
                schedule_typing_refresh(win)
            else
                local edited = a.event == 'TextChanged' or a.event == 'TextChangedI' or a.event == 'InsertLeave'
                schedule_refresh(win, false, edited)
            end
        end,
    })
end

return M
