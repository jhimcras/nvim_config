-- HTML subset in Markdown. <details> state lives in extmarks so it survives edits above.
local M = {}
local html_tokens = require('nvim_config.rendermark.html_tokens')
local wrap_text = require('nvim_config.rendermark.wrap.text')

local ns = vim.api.nvim_create_namespace('rendermark_html')
local state_ns = vim.api.nvim_create_namespace('rendermark_html_state')
local buffers = {}
local searching = {}
local mapped = {} -- buffers whose j/k are set up
local paint -- { ns, ids } while a view is being painted
local code_span_query, inline_query
local styles = {
    mark = 'RendermarkHtmlMark',
    u = 'RendermarkHtmlUnderline',
    s = 'RendermarkHtmlStrike',
    del = 'RendermarkHtmlStrike',
}

local function put(buf, row, col, opts)
    paint.ids[#paint.ids + 1] = vim.api.nvim_buf_set_extmark(buf, paint.ns, row, col, opts)
end

-- Last row of a literal block.
function M.block_end(buf, node)
    local _, _, last, col = node:range()
    if col == 0 then return last - 1 end
    -- Inside a quote the node also covers the next row's '> '.
    local tail = vim.api.nvim_buf_get_text(buf, last, 0, last, col, {})[1]
    return tail:match('^[%s>]*$') and last - 1 or last
end

local function source_rows(buf, lines, has_backticks)
    local skip, tables, inline_code = {}, {}, {}
    local ok, parser = pcall(vim.treesitter.get_parser, buf, 'markdown')
    if ok and parser then
        local ok_query, query = pcall(vim.treesitter.query.parse, 'markdown',
            '[(fenced_code_block) (indented_code_block) (minus_metadata)] @literal (pipe_table) @table')
        local trees = parser:parse()
        if ok_query and trees and trees[1] then
            for id, node in query:iter_captures(trees[1]:root(), buf) do
                local first, _, last, col = node:range()
                if col == 0 then last = last - 1 end
                if query.captures[id] == 'literal' then
                    for row = first, M.block_end(buf, node) do skip[row] = true end
                else
                    local finish = first + 1
                    for i = first + 3, last + 1 do
                        if not lines[i]:find('|', 1, true) then break end
                        finish = i - 1
                    end
                    for row = first, finish do tables[row] = true end
                end
            end
        end
        if has_backticks and trees and trees[1] and pcall(vim.treesitter.language.add, 'markdown_inline') then
            code_span_query = code_span_query or vim.treesitter.query.parse('markdown_inline', '(code_span) @code')
            inline_query = inline_query or vim.treesitter.query.parse('markdown', '(inline) @inline')
            -- Only code spans across rows matter here; injecting the whole buffer to find them is slow.
            for _, inline in inline_query:iter_captures(trees[1]:root(), buf) do
                local top, left, bottom = inline:range()
                local text = top < bottom and vim.treesitter.get_node_text(inline, buf) or ''
                if text:find('`', 1, true) then
                    local tree = vim.treesitter.get_string_parser(text, 'markdown_inline'):parse()[1]
                    for _, node in code_span_query:iter_captures(tree:root(), text) do
                        local first, col, last, finish = node:range()
                        if first < last then
                            if first == 0 then col = col + left end
                            for row = first, last do
                                local code = inline_code[top + row] or {}
                                inline_code[top + row] = code
                                code[row == first and col + 1 or 1] = row == last and finish or #lines[top + row + 1]
                            end
                        end
                    end
                end
            end
        end
    end
    -- Fences inside <details> parse as raw HTML; detect them from source lines.
    local fence
    for i, line in ipairs(lines) do
        local run = line:match('^%s*([`~]+)')
        if fence then
            skip[i - 1] = true
            if run and run:sub(1, 1) == fence.char and #run >= fence.len
                and run:match('^' .. fence.char .. '+$')
                and line:match('^%s*' .. fence.char .. '+%s*$') then
                fence = nil
            end
        elseif run and #run >= 3 and run:match('^' .. run:sub(1, 1) .. '+$') then
            fence = { char = run:sub(1, 1), len = #run }
            skip[i - 1] = true
        end
    end
    return skip, tables, inline_code
end

-- Append to the list of blocks at a row.
local function add_at(rows, row, block)
    rows[row] = rows[row] or {}
    table.insert(rows[row], block)
end

-- `line` with the closing tags of `blocks` blanked, byte offsets unchanged.
local function without_closers(line, blocks)
    for _, block in ipairs(blocks or {}) do
        local closer = block.closer
        line = line:sub(1, closer.first - 1) .. (' '):rep(closer.last - closer.first + 1) .. line:sub(closer.last + 1)
    end
    return line
end

-- Last row a collapsed block hides whole; text after its closing tag keeps that row.
local function fold_end(result, block)
    if block.first == block.last then return block.last end
    -- Closing tags of enclosing blocks draw nothing.
    local line = without_closers(result.lines[block.last + 1], result.ends[block.last])
    return line:find('%S', block.closer.last + 1) and block.last - 1 or block.last
end

local function scan(buf, lines, old)
    local has_html, has_backticks
    for _, line in ipairs(lines) do
        has_html = has_html or line:find('<', 1, true)
        has_backticks = has_backticks or line:find('`', 1, true)
        if has_html and has_backticks then break end
    end
    local result = { lines = lines, skip = {}, tables = {}, blocks = {}, rows = {}, starts = {}, ends = {} }
    if not has_html then return result end

    local inline_code
    result.skip, result.tables, inline_code = source_rows(buf, lines, has_backticks)
    local stack, active = {}, {}
    local in_comment = false
    for i, line in ipairs(lines) do
        local row = i - 1
        if not result.skip[row] then
            local tokens, conceal, repaired
            tokens, in_comment, conceal, repaired = html_tokens.scan(line, in_comment, inline_code[row])
            local top = stack[#stack]
            local row_data
            if #tokens > 0 or repaired and next(repaired) then
                row_data = { tokens = tokens, conceal = conceal, repaired = repaired, styles = {} }
                result.rows[row] = row_data
            end
            if top and top.summary_start and not top.summary_end then
                top.summary_parts[#top.summary_parts + 1] = line
            end
            local quote = line:match('^%s*>[%s>]*') or ''
            local content = line:sub(#quote + 1)
            local list = content:match('^%s*[-*+]%s+') or content:match('^%s*%d+[.)]%s+') or ''
            local box = list ~= '' and content:match('^%[[ xX]%]%s+', #list + 1) or ''
            local lead = #quote + #list + #box
            local first_content = lead + (line:sub(lead + 1):find('%S') or 1)
            local closed_at -- last byte of the latest closing tag on this row
            for _, token in ipairs(tokens) do
                top = stack[#stack]
                if styles[token.name] then
                    local openings = active[token.name] or {}
                    active[token.name] = openings
                    if not token.close then
                        openings[#openings + 1] = { row, token.last }
                    elseif #openings > 0 then
                        local start = table.remove(openings)
                        for r = start[1], row do
                            local first = r == start[1] and start[2] or 0
                            local last = r == row and token.first - 1 or #lines[r + 1]
                            if first < last and not result.skip[r] then
                                local data = result.rows[r] or { tokens = {}, conceal = {}, styles = {} }
                                result.rows[r] = data
                                data.styles[#data.styles + 1] = { first, last, styles[token.name] }
                            end
                        end
                    end
                elseif token.name == 'details' and not result.tables[row] then
                    if not token.close and (token.first == first_content or top and top.first == row
                        or closed_at and not line:sub(closed_at + 1, token.first - 1):find('%S')) then
                        local open = html_tokens.has_attribute(token.attrs, 'open')
                        local prior = table.remove(old[row] or {}, 1)
                        local block = {
                            first = row, opener = token, source_open = open, expanded = open,
                            summary_parts = {},
                            -- A label replaces the list marker before it but not a checkbox.
                            col = token.first == first_content and box == '' and 0 or token.first - 1,
                            task = token.first == first_content and box ~= '',
                            -- The enclosing block, when it opens on this row too.
                            parent = top and top.first == row and top or nil,
                        }
                        if prior and prior.source_open == open then block.expanded = prior.expanded end
                        stack[#stack + 1] = block
                        result.blocks[#result.blocks + 1] = block
                    elseif token.close and top then
                        top.last, top.closer = row, token
                        closed_at = token.last
                        table.remove(stack)
                    end
                elseif token.name == 'summary' and top then
                    if not token.close and not top.summary_start then
                        top.summary_start = row
                        top.summary_open = token
                        top.summary_parts[1] = line:sub(token.last + 1)
                    elseif token.close and top.summary_start and not top.summary_end then
                        top.summary_end = row
                        top.summary_close = token
                        local start = 1
                        if row == top.summary_start then
                            start = #line - #top.summary_parts[1] + 1
                        end
                        top.summary_parts[#top.summary_parts] = line:sub(start, token.first - 1)
                    end
                end
            end
        end
    end
    local complete = {}
    for _, block in ipairs(result.blocks) do
        if block.last then
            complete[#complete + 1] = block
            add_at(result.starts, block.first, block)
            add_at(result.ends, block.last, block)
            if block.summary_end then
                block.summary_open.summary_block = block
                block.summary_close.summary_block = block
            end
        end
    end
    for _, block in ipairs(complete) do block.fold_end = fold_end(result, block) end
    result.blocks = complete
    return result
end

-- Previous blocks per row, in document order.
local function prior_state(buf, records)
    local old, by_id = {}, {}
    for _, block in ipairs(records or {}) do by_id[block.id] = block end
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, state_ns, 0, -1, {})) do
        if by_id[mark[1]] then add_at(old, mark[2], by_id[mark[1]]) end
    end
    for _, blocks in pairs(old) do
        table.sort(blocks, function(a, b) return a.id < b.id end)
    end
    return old
end

-- True when byte `col` (1-based) of `row` is hidden before the text after a collapsed block.
local function in_tail(cache, row, col)
    local tail = cache.tails[row]
    return tail ~= nil and col > tail[1] and col <= tail[2]
end

-- False for a block inside a collapsed one that opens or closes on the same row.
local function is_shown(cache, block)
    if in_tail(cache, block.first, block.opener.first) then return false end
    local parent = block.parent
    while parent do
        if parent.last and not parent.expanded then return false end
        parent = parent.parent
    end
    return true
end

-- True when the label of a block is the first thing drawn on its row.
local function leads_row(cache, block)
    if block.col == 0 or block.task then return true end
    local row = block.first
    local tail = cache.tails[row]
    local before = without_closers(cache.lines[row + 1], cache.ends[row]):sub(1, block.col)
    return not before:find('%S', tail and tail[2] + 1 or #before:match('^[%s>]*') + 1)
end

-- The first block drawn on a row.
local function first_shown(cache, row)
    for _, block in ipairs(cache.starts[row] or {}) do
        if is_shown(cache, block) then return block end
    end
end

-- True when byte `col` (1-based) of `row` belongs to a collapsed block opening or
-- closing there.
local function in_collapsed(cache, row, col)
    if in_tail(cache, row, col) then return true end
    for _, block in ipairs(cache.starts[row] or {}) do
        if not block.expanded and col >= block.opener.first
            and (block.last > row or col <= block.closer.last) then return true end
    end
    return false
end

local function conceal_token(buf, row, token)
    put(buf, row, token.first - 1, { end_col = token.last, conceal = '' })
end

local function draw_inline(buf, row, data, cache)
    local in_table = cache.tables[row]
    for first, last in pairs(data.repaired or {}) do
        if not in_collapsed(cache, row, first) then put(buf, row, first - 1, { end_col = last, conceal = '' }) end
    end
    for _, token in ipairs(data.tokens) do
        local tag = token.name
        if in_collapsed(cache, row, token.first) then
            -- The label stands for it.
        elseif token.summary_block then
            if token.summary_block.expanded then conceal_token(buf, row, token) end
        elseif tag == 'br' and not token.close or styles[tag] or in_table and (tag == 'details' or tag == 'summary') then
            conceal_token(buf, row, token)
        end
    end
    for _, span in ipairs(data.styles) do
        if not in_collapsed(cache, row, span[1] + 1) then
            put(buf, row, span[1], {
                end_col = span[2], hl_group = span[3], hl_mode = 'combine', priority = 210,
            })
        end
    end
end

local function summary_text(block)
    if not block.summary_end then return 'Details' end
    local line = table.concat(block.summary_parts, ' ')
    local tokens = html_tokens.scan(line)
    for i = #tokens, 1, -1 do
        local token = tokens[i]
        if styles[token.name] then line = line:sub(1, token.first - 1) .. line:sub(token.last + 1) end
    end
    return vim.trim(line)
end

-- Keep the HTML layout when the sole edit is to an isolated plain paragraph.
-- Neither its source coordinates nor the Markdown block boundaries can move.
function M.reuse_prose(buf, row, tick, segments, target_ns)
    local cache = buffers[buf]
    local view = cache and cache.views[target_ns or ns]
    if not view or cache.tick ~= tick or not cache.painted or view.cursor_row ~= row
        or not vim.deep_equal(view.segments, segments) or next(cache.rows) == nil or cache.rows[row]
        or cache.skip[row] or cache.tables[row] or cache.hidden[row] then return false end
    local lines = cache.lines
    local previous, old, following = lines[row], lines[row + 1], lines[row + 2]
    if not old or not old:match('^%a[%w ]*$')
        or previous and previous ~= '' or following and following ~= '' then return false end
    for _, block in ipairs(cache.blocks) do
        if row >= block.first and row <= block.last then return false end
    end
    local updated = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    if #updated ~= #lines or not updated[row + 1]:match('^%a[%w ]*$') then return false end
    for i, line in ipairs(updated) do
        if i ~= row + 1 and line ~= lines[i] then return false end
    end
    cache.lines = updated
    cache.tick = vim.api.nvim_buf_get_changedtick(buf)
    return true
end

-- Rescan after an edit and conceal the collapsed rows in every window, so
-- scrolling and motions skip the body offscreen too.
local function sync(buf)
    local cache = buffers[buf]
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    if not cache or cache.tick ~= tick then
        local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        local old = prior_state(buf, cache and cache.blocks)
        for view_ns in pairs(cache and cache.views or {}) do
            vim.api.nvim_buf_clear_namespace(buf, view_ns, 0, -1)
        end
        cache = scan(buf, lines, old)
        cache.tick = tick
        cache.views, cache.table_breaks = {}, {}
        vim.api.nvim_buf_clear_namespace(buf, state_ns, 0, -1)
        for _, block in ipairs(cache.blocks) do
            block.id = vim.api.nvim_buf_set_extmark(buf, state_ns, block.first, 0, {})
        end
        buffers[buf] = cache
    end
    if not cache.painted then
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        -- Clearing restarts the ids: the old ones would name the marks set below.
        if cache.views[ns] then cache.views[ns].ids = {} end
        -- tails: hidden bytes { from, to } of a row that keeps the text after a collapsed
        -- block, past the indent and the quote the block is in.
        cache.hidden, cache.tails = {}, {}
        for _, block in ipairs(cache.blocks) do
            if not block.expanded then
                for row = block.first + 1, block.fold_end do
                    cache.hidden[row] = true
                    vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { conceal_lines = '' })
                end
                local tail = cache.tails[block.last]
                if block.fold_end < block.last and (not tail or tail[2] < block.closer.last) then
                    local quoted = cache.lines[block.first + 1]:match('^%s*>')
                    local prefix = cache.lines[block.last + 1]:match(quoted and '^[%s>]*' or '^%s*')
                    cache.tails[block.last] = { #prefix, block.closer.last }
                end
            end
        end
        for _, view in pairs(cache.views) do view.stale = true end
        cache.painted = true
    end
    return cache
end

-- Columns drawn before the label of a block that leads its row.
local function label_indent(line, block)
    if not block.task then return 0 end
    -- Required here because deco requires this module.
    return wrap_text.compute_indent(line, require('nvim_config.rendermark.deco').metrics())
end

-- The collapsed label replaces the part of the block on its first row; the cursor
-- row keeps its source and shows the label after it.
local function draw_label(buf, row, line, block, width, on_cursor, leads)
    local one_row = block.first == block.last
    if on_cursor then
        if not block.expanded then
            put(buf, row, #line, {
                virt_text = { { ' ▶ ' .. summary_text(block), 'RendermarkHtmlDetails' } }, virt_text_pos = 'inline',
            })
        elseif one_row then
            conceal_token(buf, row, block.opener)
        end
        return
    end
    local gap = not leads and line:sub(block.col, block.col):match('%S') and ' ' or ''
    -- Above the default, so a list bullet concealed at the same column stays hidden.
    local priority = 4097
    if block.expanded then
        put(buf, row, one_row and block.opener.first - 1 or block.col, {
            end_col = block.opener.last, conceal = '', priority = priority,
        })
        put(buf, row, block.col, {
            virt_text = { { gap .. (one_row and '▼ ' or '▼'), 'RendermarkHtmlDetails' } }, virt_text_pos = 'inline',
        })
        return
    end
    local label = '▶ ' .. summary_text(block)
    local replaced = one_row and block.closer.last or #line
    -- Virtual rows would separate a wrapped label from other text on its row.
    if (block.col == 0 or block.task) and not line:find('%S', replaced + 1) then
        replaced = #line
        local indent = label_indent(line, block)
        local room = math.max(1, width - indent)
        local layout = wrap_text.wrap_line(label, room, math.max(1, room - 2), indent + 2)
        if layout.first_end_byte then
            label = label:sub(1, layout.first_end_byte)
            local rows = {}
            for _, continuation in ipairs(layout.lines) do
                rows[#rows + 1] = { { continuation, 'RendermarkHtmlDetails' } }
            end
            put(buf, row, 0, { virt_lines = rows })
        end
    end
    put(buf, row, block.col, { end_col = replaced, conceal = '', priority = priority })
    put(buf, row, block.col, { virt_text = { { gap .. label, 'RendermarkHtmlDetails' } }, virt_text_pos = 'inline' })
end

-- Paint rows of `segments` for one window; `target_ns` is its namespace.
function M.refresh(buf, cursor_row, segments, width, target_ns)
    if buf == 0 then buf = vim.api.nvim_get_current_buf() end
    target_ns = target_ns or ns
    local cache = sync(buf)
    if not segments then
        segments = {}
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
            local info = vim.fn.getwininfo(win)[1]
            segments[#segments + 1] = { math.max(0, info.topline - 2), info.botline }
        end
    end
    local win = vim.api.nvim_get_current_win()
    width = width or vim.api.nvim_win_get_width(win) - vim.fn.getwininfo(win)[1].textoff
    local view = cache.views[target_ns]
    if view and not view.stale and width == view.width and vim.deep_equal(segments, view.segments)
        and (cursor_row == view.cursor_row
            or not cache.starts[cursor_row] and not cache.starts[view.cursor_row]) then
        view.cursor_row = cursor_row
        return
    end
    for _, id in ipairs(view and view.ids or {}) do
        vim.api.nvim_buf_del_extmark(buf, target_ns, id)
    end
    paint = { ns = target_ns, ids = {} }
    local visible = {}
    for _, segment in ipairs(segments) do
        for row = segment[1], math.min(segment[2], #cache.lines) - 1 do visible[row] = true end
    end
    for row in pairs(visible) do
        local line = cache.lines[row + 1]
        if not cache.hidden[row] and not cache.skip[row] then
            local tail = cache.tails[row]
            if tail then put(buf, row, tail[1], { end_col = tail[2], conceal = '' }) end
            for _, block in ipairs(cache.starts[row] or {}) do
                if is_shown(cache, block) then
                    draw_label(buf, row, line, block, width, row == cursor_row, leads_row(cache, block))
                end
            end
            for _, block in ipairs(cache.ends[row] or {}) do
                if block.expanded and not in_collapsed(cache, row, block.closer.first) then
                    conceal_token(buf, row, block.closer)
                end
            end
            if cache.rows[row] then draw_inline(buf, row, cache.rows[row], cache) end
        end
    end
    cache.views[target_ns] = {
        ids = paint.ids, segments = vim.deepcopy(segments), width = width, cursor_row = cursor_row,
    }
    paint = nil
end

-- After a block changed state: every painted window shows it.
local function repaint(buf)
    local cache = buffers[buf]
    cache.painted = false
    sync(buf)
    for view_ns, view in pairs(cache.views) do
        M.refresh(buf, view.cursor_row, view.segments, view.width, view_ns)
    end
end

function M.has_breaks(buf)
    local cache = buffers[buf]
    if not cache then return false end
    if cache.has_breaks == nil then
        cache.has_breaks = false
        for row, data in pairs(cache.rows) do
            for _, token in ipairs(data.tokens) do
                if token.name == 'br' and not cache.tables[row] then cache.has_breaks = true end
            end
        end
    end
    return cache.has_breaks
end

local function br_tokens(tokens)
    local out = {}
    for _, token in ipairs(tokens) do
        if token.name == 'br' and not token.close then out[#out + 1] = token end
    end
    return #out > 0 and out or nil
end

-- <br> tokens of a line being typed, without rescanning the document around it.
function M.line_breaks(line)
    return br_tokens((html_tokens.scan(line, false)))
end

-- <br> tokens of a prose row, in order. Rows inside tables use table_breaks.
function M.breaks(buf, row)
    local cache = buffers[buf]
    local data = cache and cache.rows[row]
    if not data or cache.tables[row] or cache.skip[row] or cache.hidden[row] then return nil end
    return br_tokens(vim.tbl_filter(function(token)
        return not in_collapsed(cache, row, token.first)
    end, data.tokens))
end

function M.table_breaks(buf, row)
    if buf == 0 then buf = vim.api.nvim_get_current_buf() end
    local cache = buffers[buf]
    if not cache or not cache.tables[row] or cache.skip[row] or cache.hidden[row] then return nil end
    if cache.table_breaks[row] == nil then
        local cols = {}
        local data = cache.rows[row]
        for _, token in ipairs(data and data.tokens or {}) do
            if token.name == 'br' and not token.close then cols[token.first - 1] = true end
        end
        cache.table_breaks[row] = cols
    end
    return next(cache.table_breaks[row]) and cache.table_breaks[row] or nil
end

function M.is_hidden(buf, row)
    if buf == 0 then buf = vim.api.nvim_get_current_buf() end
    local cache = buffers[buf]
    return cache and cache.hidden and cache.hidden[row] or false
end

-- Whether byte `col` (0-based) is hidden, with its row or before the text after a block.
function M.is_concealed(buf, row, col)
    if buf == 0 then buf = vim.api.nvim_get_current_buf() end
    local cache = buffers[buf]
    return M.is_hidden(buf, row) or cache and cache.tails and in_tail(cache, row, col + 1) or false
end

local function reveal_row(win, row)
    local buf = vim.api.nvim_win_get_buf(win)
    local cache = buffers[buf]
    if not cache or not cache.hidden[row] then return end
    for _, block in ipairs(cache.blocks) do
        if row > block.first and row <= block.fold_end then block.expanded = true end
    end
    repaint(buf)
    vim.api.nvim_exec_autocmds('User', {
        pattern = 'MarkdownDetailsChanged', modeline = false,
        data = { buf = buf, win = win },
    })
end

-- Keys that pass over a collapsed block instead of jumping into it.
local passing_keys = {}
for _, key in ipairs({ '<C-e>', '<C-y>', '<C-d>', '<C-u>', '<C-f>', '<C-b>', '<PageDown>', '<PageUp>',
    '<ScrollWheelDown>', '<ScrollWheelUp>', '<Down>', '<Up>', '<S-Down>', '<S-Up>', '<C-n>', '<C-p>',
    '<Space>', '<BS>', 'j', 'k', '+', '-', 'H', 'M', 'L', 'w', 'W', 'b', 'B', 'e', 'E', '(', ')', '{', '}' }) do
    passing_keys[vim.keycode(key)] = true
end
local last_key

-- True while the latest key scrolls or steps through the text.
function M.passing()
    return last_key ~= nil and passing_keys[last_key] or false
end

-- Motions can enter conceal_lines rows; keep the cursor on visible lines.
function M.skip_hidden(win, previous)
    local buf = vim.api.nvim_win_get_buf(win)
    local cache = buffers[buf]
    if not cache or next(cache.hidden) == nil then return false end
    local row = vim.api.nvim_win_get_cursor(win)[1] - 1
    if cache.tick ~= vim.api.nvim_buf_get_changedtick(buf) then
        -- Extmarks track shifted rows even while the document cache is stale.
        local concealed = false
        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, { row, 0 }, { row, 0 }, { details = true })) do
            if mark[4].conceal_lines ~= nil then concealed = true; break end
        end
        if not concealed then return false end
        cache = sync(buf)
    end
    if not cache.hidden[row] then return false end
    -- A jump (:7, a mark, undo, search) shows its target.
    if searching[win] or last_key and not passing_keys[last_key] then
        reveal_row(win, row)
        return false
    end
    for _, block in ipairs(cache.blocks) do
        if not block.expanded and row > block.first and row <= block.fold_end then
            local target = block.first
            if previous and previous - 1 <= block.first
                and block.fold_end + 1 < #cache.lines then
                target = block.fold_end + 1
            end
            vim.api.nvim_win_call(win, function()
                local want = vim.fn.winsaveview().curswant
                vim.fn.cursor({ target + 1, vim.fn.virtcol2col(0, target + 1, want + 1), 0, want + 1 })
            end)
            return true
        end
    end
    return false
end

function M.clear(buf)
    if buf == 0 then buf = vim.api.nvim_get_current_buf() end
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    if buffers[buf] then
        for view_ns in pairs(buffers[buf].views) do vim.api.nvim_buf_clear_namespace(buf, view_ns, 0, -1) end
        buffers[buf].views, buffers[buf].painted = {}, false
    end
end

-- Forget one window's paint; the collapsed rows stay concealed.
function M.clear_view(buf, view_ns)
    local cache = buffers[buf]
    local view = cache and cache.views[view_ns]
    if not view then return end
    for _, id in ipairs(view.ids) do vim.api.nvim_buf_del_extmark(buf, view_ns, id) end
    cache.views[view_ns] = nil
end

-- Whether a command at `row` and byte `col` (0-based) means this block. Of blocks
-- on one row, the later ones only answer when the cursor is on them.
local function is_target(cache, block, row, col)
    if row < block.first or row > block.last or cache.hidden[block.first]
        or not is_shown(cache, block) then return false end
    return row > block.first or cache.starts[row][1] == block and (block.parent or leads_row(cache, block))
        or col + 1 >= block.opener.first and (block.last > row or col < block.closer.last)
end

-- `at` is a row whose first block is meant; the default is the cursor position.
local function set_details(expanded, all, at)
    if vim.wo.diff then return false end
    local buf = vim.api.nvim_get_current_buf()
    local ft = vim.bo[buf].filetype
    if (ft ~= 'markdown' and ft ~= 'markdown.mdx')
        or vim.b[buf].markdown_visual_wrap == false then return false end
    local row, col = unpack(vim.api.nvim_win_get_cursor(0))
    row = row - 1
    local cache = sync(buf)
    local target = at and first_shown(cache, at)
    local changed = false
    for i = #cache.blocks, 1, -1 do
        local block = cache.blocks[i]
        if all or block == target or not at and is_target(cache, block, row, col) then
            local state = expanded
            if state == nil then state = not block.expanded end
            if block.expanded ~= state then
                block.expanded = state
                changed = true
                for _, win in ipairs(state and {} or vim.fn.win_findbuf(buf)) do
                    local lnum = vim.api.nvim_win_get_cursor(win)[1] - 1
                    if lnum > block.first and lnum <= block.last then
                        vim.api.nvim_win_set_cursor(win, { block.first + 1, 0 })
                    end
                end
            end
            if not all then break end
        end
    end
    if changed then
        repaint(buf)
        vim.api.nvim_exec_autocmds('User', {
            pattern = 'MarkdownDetailsChanged', modeline = false,
            data = { buf = buf, win = vim.api.nvim_get_current_win() },
        })
    end
    return changed
end

-- READ mode hides the cursor, so there a block outside it means the first one in view.
function M.toggle()
    if set_details() then return true end
    if not vim.w.read_mode_active then return false end
    local cache = buffers[vim.api.nvim_get_current_buf()]
    for _, block in ipairs(cache and cache.blocks or {}) do
        if block.first + 1 >= vim.fn.line('w0') and block.first + 1 <= vim.fn.line('w$')
            and not cache.hidden[block.first] and is_shown(cache, block) then
            return set_details(nil, false, block.first)
        end
    end
    return false
end

-- The block whose ▶/▼ marker is under the mouse.
function M.on_marker(mouse)
    if mouse.winid == 0 or mouse.line == 0 then return nil end
    local buf = vim.api.nvim_win_get_buf(mouse.winid)
    local cache = buffers[buf]
    local block = cache and first_shown(cache, mouse.line - 1)
    if not block or cache.hidden[block.first] or not leads_row(cache, block) then return nil end
    -- Past the indent and the quote kept before a label that follows a closing tag.
    local prefix = block.col > 0 and not block.task and cache.lines[mouse.line]:match('^[%s>]*') or ''
    local origin = vim.fn.screenpos(mouse.winid, mouse.line, #prefix + 1)
    -- screenpos() counts the source of a checkbox, not the narrower glyph drawn for it.
    local col = origin.col + label_indent(cache.lines[mouse.line], block)
    if mouse.screenrow ~= origin.row or mouse.screencol < col or mouse.screencol > col + 1 then
        return nil
    end
    return block
end

function M.click(mouse)
    local block = M.on_marker(mouse)
    if not block then return false end
    return vim.api.nvim_win_call(mouse.winid, function() return set_details(nil, false, block.first) end)
end

-- Native line count that covers `count` visible lines from the cursor; closed
-- folds already count as one line natively. nil when nothing hidden is crossed.
local function native_count(cache, direction, count)
    local row, last = vim.fn.line('.'), vim.fn.line('$')
    local steps, seen, best, crossed = 0, 0, 0, false
    while seen < count do
        local edge = direction > 0 and vim.fn.foldclosedend(row) or vim.fn.foldclosed(row)
        row = (edge == -1 and row or edge) + direction
        if row < 1 or row > last then break end
        steps = steps + 1
        if cache.hidden[row - 1] then
            crossed = true
        else
            seen, best = seen + 1, steps
        end
    end
    return crossed and best or nil
end

-- j/k over collapsed blocks. Returns false when native movement is right.
function M.step(direction, count)
    local cache = buffers[vim.api.nvim_get_current_buf()]
    if not cache or vim.wo.diff or next(cache.hidden or {}) == nil then return false end
    cache = sync(vim.api.nvim_get_current_buf())
    local key = direction > 0 and 'j' or 'k'
    if count == 0 then
        local view = vim.fn.winsaveview()
        vim.cmd('normal! g' .. key)
        if not cache.hidden[vim.fn.line('.') - 1] then return true end
        vim.fn.winrestview(view)
    end
    local native = native_count(cache, direction, math.max(1, count))
    if native == nil then return false end
    if native > 0 then vim.cmd('normal! ' .. native .. key) end
    return true
end

-- { and } treat a collapsed block as one piece of text.
local function paragraph(direction)
    local key = direction > 0 and '}' or '{'
    local cache = buffers[vim.api.nvim_get_current_buf()]
    local start = vim.api.nvim_win_get_cursor(0)
    for _ = 1, vim.v.count1 do
        vim.cmd('normal! ' .. key)
        while cache and not vim.wo.diff and cache.hidden[vim.fn.line('.') - 1] do
            local row = vim.fn.line('.') - 1
            local edge = row
            for _, block in ipairs(cache.blocks) do
                if not block.expanded and row > block.first and row <= block.fold_end then
                    edge = direction > 0 and math.max(edge, block.fold_end) or math.min(edge, block.first)
                end
            end
            vim.api.nvim_win_set_cursor(0, { edge + 1, 0 })
            if edge + 1 == (direction > 0 and vim.fn.line('$') or 1) then break end
            vim.cmd('normal! ' .. key)
        end
    end
    -- Like the native motion, an operator includes the last character of the buffer.
    local stop = vim.api.nvim_win_get_cursor(0)
    if direction > 0 and vim.fn.mode(1):match('^no') and stop[1] == vim.fn.line('$')
        and #vim.api.nvim_get_current_line() > 0 then
        vim.api.nvim_win_set_cursor(0, start)
        vim.cmd('normal! v')
        vim.api.nvim_win_set_cursor(0, stop)
    end
end

-- ]] and [[ from the runtime also stop at headings inside collapsed blocks.
local function wrap_heading_maps(buf)
    for _, key in ipairs({ ']]', '[[' }) do
        local previous = vim.api.nvim_buf_call(buf, function() return vim.fn.maparg(key, 'n', false, true) end)
        if previous.buffer == 1 and previous.callback and previous.desc ~= 'Jump to visible heading' then
            vim.keymap.set('n', key, function()
                local view = vim.fn.winsaveview()
                local cache = buffers[vim.api.nvim_get_current_buf()]
                local before
                repeat
                    before = vim.fn.line('.')
                    previous.callback()
                    local hidden = cache and not vim.wo.diff and cache.hidden[vim.fn.line('.') - 1]
                    if hidden and vim.fn.line('.') == before then vim.fn.winrestview(view) end
                until not hidden or vim.fn.line('.') == before or vim.fn.line('.') == view.lnum
            end, { buffer = buf, silent = true, desc = 'Jump to visible heading' })
        end
    end
end

function M.setup()
    local function highlights()
        vim.api.nvim_set_hl(0, 'RendermarkHtmlMark', { link = 'Search' })
        vim.api.nvim_set_hl(0, 'RendermarkHtmlUnderline', { underline = true })
        vim.api.nvim_set_hl(0, 'RendermarkHtmlStrike', { strikethrough = true })
        vim.api.nvim_set_hl(0, 'RendermarkHtmlDetails', { link = 'Special' })
    end
    highlights()
    local group = vim.api.nvim_create_augroup('rendermark_html', { clear = true })
    vim.api.nvim_create_autocmd('ColorScheme', { group = group, callback = highlights })
    vim.api.nvim_create_autocmd('BufWipeout', {
        group = group,
        callback = function(args) buffers[args.buf], mapped[args.buf] = nil, nil end,
    })
    vim.api.nvim_create_user_command('MarkdownDetailsToggle', function() M.toggle() end, {})
    vim.on_key(function(key) if key ~= '' then last_key = key end end, ns)
    vim.api.nvim_create_autocmd('CmdlineLeave', {
        group = group,
        callback = function()
            local kind = vim.fn.getcmdtype()
            if vim.v.event.abort or kind ~= '/' and kind ~= '?' then return end
            local win = vim.api.nvim_get_current_win()
            if vim.wo[win].diff or not buffers[vim.api.nvim_win_get_buf(win)] then return end
            searching[win] = true
            vim.schedule(function()
                searching[win] = nil
                if vim.api.nvim_win_is_valid(win) then
                    reveal_row(win, vim.api.nvim_win_get_cursor(win)[1] - 1)
                end
            end)
        end,
    })
    vim.api.nvim_create_autocmd('FileType', {
        group = group, pattern = { 'markdown', 'markdown.mdx' },
        callback = function(args)
            -- The runtime ftplugin may map its heading motions after this event.
            vim.schedule(function()
                if vim.api.nvim_buf_is_valid(args.buf) then wrap_heading_maps(args.buf) end
            end)
            -- Once per buffer: image scrolling and READ mode wrap these maps.
            for key, direction in pairs(mapped[args.buf] and {} or { j = 1, k = -1 }) do
                for _, lhs in ipairs({ key, 'g' .. key }) do
                    vim.keymap.set({ 'n', 'x' }, lhs, function()
                        local count = vim.v.count
                        if M.step(direction, count) then return end
                        vim.api.nvim_feedkeys(count > 0 and count .. lhs or 'g' .. key, 'ni', false)
                    end, { buffer = args.buf, desc = 'Move over collapsed details' })
                end
            end
            mapped[args.buf] = true
            for key, direction in pairs({ ['}'] = 1, ['{'] = -1 }) do
                vim.keymap.set({ 'n', 'x', 'o' }, key, function() paragraph(direction) end,
                    { buffer = args.buf, desc = 'Move by paragraph over collapsed details' })
            end
            vim.keymap.set('n', 'gi', function()
                if not vim.wo.diff and vim.b.markdown_visual_wrap ~= false then
                    local row = vim.api.nvim_buf_get_mark(args.buf, '.')[1]
                    if row > 0 then reveal_row(vim.api.nvim_get_current_win(), row - 1) end
                end
                vim.api.nvim_feedkeys(vim.v.count1 .. 'gi', 'ni', false)
            end, { buffer = args.buf, desc = 'Insert at the last insertion position' })
            vim.keymap.set('n', 'o', function()
                if not vim.wo.diff and vim.b.markdown_visual_wrap ~= false then
                    local win = vim.api.nvim_get_current_win()
                    reveal_row(win, vim.api.nvim_win_get_cursor(win)[1])
                end
                vim.api.nvim_feedkeys(vim.v.count1 .. 'o', 'ni', false)
            end, { buffer = args.buf, desc = 'Insert below the current line' })
            local function fold(keys)
                local ok, err = pcall(vim.cmd.normal, { vim.v.count1 .. keys, bang = true })
                if not ok then vim.api.nvim_err_writeln(err:match('E%d+:.*') or err) end
            end
            vim.keymap.set('n', 'za', function()
                if vim.fn.foldclosed('.') ~= -1 or not M.toggle() then fold('za') end
            end, { buffer = args.buf, desc = 'Toggle Markdown details or fold' })
            vim.keymap.set('n', 'zo', function()
                if vim.fn.foldclosed('.') ~= -1 or not set_details(true) then fold('zo') end
            end, { buffer = args.buf, desc = 'Open Markdown details or fold' })
            vim.keymap.set('n', 'zc', function()
                if vim.fn.foldclosed('.') ~= -1 or not set_details(false) then fold('zc') end
            end, { buffer = args.buf, desc = 'Close Markdown details or fold' })
            vim.keymap.set('n', 'zR', function()
                fold('zR')
                set_details(true, true)
            end, { buffer = args.buf, desc = 'Open all Markdown details and folds' })
        end,
    })
end

return M
