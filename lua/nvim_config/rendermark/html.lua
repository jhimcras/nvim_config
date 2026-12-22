-- HTML subset in Markdown. <details> state lives in extmarks so it survives edits above.
local M = {}
local html_tokens = require('nvim_config.rendermark.html_tokens')
local wrap_text = require('nvim_config.rendermark.wrap.text')

local ns = vim.api.nvim_create_namespace('rendermark_html')
local state_ns = vim.api.nvim_create_namespace('rendermark_html_state')
local buffers = {}
local searching = {}
local paint_marks
local code_span_query
local styles = {
    mark = 'RendermarkHtmlMark',
    u = 'RendermarkHtmlUnderline',
    s = 'RendermarkHtmlStrike',
    del = 'RendermarkHtmlStrike',
}

local function put(buf, row, col, opts)
    local id = vim.api.nvim_buf_set_extmark(buf, ns, row, col, opts)
    if paint_marks then paint_marks[#paint_marks + 1] = id end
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
                    for row = first, last do skip[row] = true end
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
        if has_backticks and pcall(vim.treesitter.language.add, 'markdown_inline') then
            code_span_query = code_span_query or vim.treesitter.query.parse('markdown_inline', '(code_span) @code')
            parser:parse(true)
            parser:for_each_tree(function(tree, language)
                if language:lang() ~= 'markdown_inline' then return end
                for _, node in code_span_query:iter_captures(tree:root(), buf) do
                    local first, col, last, finish = node:range()
                    if first < last then
                        for row = first, last do
                            inline_code[row] = inline_code[row] or {}
                            local start = row == first and col + 1 or 1
                            inline_code[row][start] = row == last and finish or #lines[row + 1]
                        end
                    end
                end
            end)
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
            local first_content = #quote + #list + (content:sub(#list + 1):find('%S') or 1)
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
                    if not token.close and (token.first == first_content or top and top.first == row) then
                        local open = html_tokens.has_attribute(token.attrs, 'open')
                        local prior = old[row]
                        local block = {
                            first = row, opener = token, source_open = open, expanded = open,
                            summary_parts = {},
                        }
                        if prior and prior.source_open == open then block.expanded = prior.expanded end
                        stack[#stack + 1] = block
                        result.blocks[#result.blocks + 1] = block
                    elseif token.close and top then
                        top.last, top.closer = row, token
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
            result.starts[block.first] = block
            result.ends[block.last] = block
            if block.summary_end then
                block.summary_open.summary_block = block
                block.summary_close.summary_block = block
            end
        end
    end
    result.blocks = complete
    return result
end

local function prior_state(buf, records)
    local old, by_id = {}, {}
    for _, block in ipairs(records or {}) do by_id[block.id] = block end
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, state_ns, 0, -1, {})) do
        old[mark[2]] = by_id[mark[1]]
    end
    return old
end

local function conceal_token(buf, row, token)
    put(buf, row, token.first - 1, { end_col = token.last, conceal = '' })
end

local function draw_inline(buf, row, data, in_table)
    local breaks = {}
    for first, last in pairs(data.repaired or {}) do
        put(buf, row, first - 1, { end_col = last, conceal = '' })
    end
    for _, token in ipairs(data.tokens) do
        local tag = token.name
        if tag == 'br' and not token.close then
            breaks[#breaks + 1] = token
            if in_table then conceal_token(buf, row, token) end
        elseif styles[tag] or in_table and (tag == 'details' or tag == 'summary') then
            conceal_token(buf, row, token)
        end
    end
    for _, span in ipairs(data.styles) do
        put(buf, row, span[1], {
            end_col = span[2], hl_group = span[3], hl_mode = 'combine', priority = 210,
        })
    end
    return breaks
end

local function styled_chunks(line, first, last, data, style_tokens)
    if first > last then return { { '' } } end
    if #data.styles == 0 and #style_tokens == 0 and next(data.conceal) == nil then
        return { { line:sub(first, last) } }
    end
    local changes = { [first] = {}, [last + 1] = {} }
    local function range(a, b, key)
        a, b = math.max(first, a), math.min(last, b)
        if a > b then return end
        changes[a] = changes[a] or {}
        changes[b + 1] = changes[b + 1] or {}
        changes[a][key] = (changes[a][key] or 0) + 1
        changes[b + 1][key] = (changes[b + 1][key] or 0) - 1
    end
    for _, span in ipairs(data.styles) do range(span[1] + 1, span[2], span[3]) end
    for _, token in ipairs(style_tokens) do range(token.first, token.last, 'conceal') end
    for a, b in pairs(data.conceal) do range(a, b, 'conceal') end
    local chunks, active, from = {}, {}, first
    local positions = vim.tbl_keys(changes)
    table.sort(positions)
    for _, pos in ipairs(positions) do
        if pos > from and not active.conceal then
            local groups = vim.tbl_keys(active)
            table.sort(groups)
            local group = #groups > 1 and groups or groups[1]
            chunks[#chunks + 1] = { line:sub(from, pos - 1), group }
        end
        for group, delta in pairs(changes[pos]) do
            local count = (active[group] or 0) + delta
            active[group] = count > 0 and count or nil
        end
        from = pos
    end
    if #chunks == 0 then return { { '' } } end
    return chunks
end

local function draw_br(buf, row, line, breaks, data)
    local rows, style_tokens = {}, {}
    for _, token in ipairs(data.tokens) do
        if styles[token.name] then style_tokens[#style_tokens + 1] = token end
    end
    for i, token in ipairs(breaks) do
        local next_br = breaks[i + 1]
        rows[i] = styled_chunks(line, token.last + 1, next_br and next_br.first - 1 or #line, data, style_tokens)
    end
    put(buf, row, breaks[1].first - 1, { end_col = #line, conceal = '' })
    put(buf, row, 0, { virt_lines = rows })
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
function M.reuse_prose(buf, row, tick, segments)
    local cache = buffers[buf]
    if not cache or cache.tick ~= tick or not cache.painted or cache.cursor_row ~= row
        or not vim.deep_equal(cache.segments, segments) or next(cache.rows) == nil or cache.rows[row]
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

function M.refresh(buf, cursor_row, segments, width)
    if buf == 0 then buf = vim.api.nvim_get_current_buf() end
    local cache = buffers[buf]
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    if not cache or cache.tick ~= tick then
        local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        local old = prior_state(buf, cache and cache.blocks)
        cache = scan(buf, lines, old)
        cache.tick = tick
        vim.api.nvim_buf_clear_namespace(buf, state_ns, 0, -1)
        for _, block in ipairs(cache.blocks) do
            block.id = vim.api.nvim_buf_set_extmark(buf, state_ns, block.first, 0, {})
        end
        buffers[buf] = cache
    end
    if not segments then
        segments = {}
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
            local info = vim.fn.getwininfo(win)[1]
            segments[#segments + 1] = { math.max(0, info.topline - 2), info.botline }
        end
    end
    local win = vim.api.nvim_get_current_win()
    width = width or vim.api.nvim_win_get_width(win) - vim.fn.getwininfo(win)[1].textoff
    local same_view = width == cache.width and vim.deep_equal(segments, cache.segments)
    if cache.painted and same_view and cursor_row ~= cache.cursor_row
        and not cache.br_rows[cursor_row] and not cache.br_rows[cache.cursor_row] then
        cache.cursor_row = cursor_row
        return
    end
    if cache.painted and same_view and cursor_row == cache.cursor_row then return end
    local hidden = cache.hidden or {}
    if not cache.painted then
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        hidden = {}
        -- Keep collapsed rows concealed globally so scrolling and motions skip the body.
        for _, block in ipairs(cache.blocks) do
            if not block.expanded then
                for row = block.first + 1, block.last do
                    hidden[row] = true
                    put(buf, row, 0, { conceal_lines = '' })
                end
            end
        end
    else
        for _, id in ipairs(cache.paint_marks or {}) do
            vim.api.nvim_buf_del_extmark(buf, ns, id)
        end
    end
    local visible = {}
    for _, segment in ipairs(segments) do
        for row = segment[1], math.min(segment[2], #cache.lines) - 1 do visible[row] = true end
    end
    paint_marks = {}
    local br_rows, table_breaks = {}, {}
    for row in pairs(visible) do
        local line = cache.lines[row + 1]
        if not hidden[row] and not cache.skip[row] then
            local block = cache.starts[row]
            if block then
                local label = block.expanded and '▼' or ('▶ ' .. summary_text(block))
                if not block.expanded then
                    local layout = wrap_text.wrap_line(label, width, math.max(1, width - 2), 2)
                    if layout.first_end_byte then
                        label = label:sub(1, layout.first_end_byte)
                        local rows = {}
                        for _, continuation in ipairs(layout.lines) do
                            rows[#rows + 1] = { { continuation, 'RendermarkHtmlDetails' } }
                        end
                        put(buf, row, 0, { virt_lines = rows })
                    end
                end
                if block.first == block.last and block.expanded then
                    conceal_token(buf, row, block.opener)
                    put(buf, row, 0, {
                        virt_text = { { label .. ' ', 'RendermarkHtmlDetails' } }, virt_text_pos = 'inline',
                    })
                else
                    local replaced = block.first == block.last and line or line:sub(1, block.opener.last)
                    local pad = math.max(0, vim.fn.strdisplaywidth(replaced) - vim.fn.strdisplaywidth(label))
                    put(buf, row, 0, {
                        virt_text = { { label .. string.rep(' ', pad), 'RendermarkHtmlDetails' } },
                        virt_text_pos = 'overlay',
                    })
                end
            end
            local closer = cache.ends[row]
            if closer and closer.expanded then conceal_token(buf, row, closer.closer) end
            local data = cache.rows[row]
            if data and not (block and not block.expanded and block.first == block.last) then
                local breaks = draw_inline(buf, row, data, cache.tables[row])
                for _, token in ipairs(data.tokens) do
                    if token.summary_block and token.summary_block.expanded then conceal_token(buf, row, token) end
                end
                if #breaks > 0 then
                    if cache.tables[row] then
                        local cols = {}
                        for _, token in ipairs(breaks) do cols[token.first - 1] = true end
                        table_breaks[row] = cols
                    else
                        br_rows[row] = true
                        if row ~= cursor_row then draw_br(buf, row, line, breaks, data) end
                    end
                end
            end
        end
    end
    cache.paint_marks = paint_marks
    paint_marks = nil
    cache.segments = vim.deepcopy(segments)
    cache.hidden = hidden
    cache.br_rows = br_rows
    cache.table_breaks = table_breaks
    cache.cursor_row = cursor_row
    cache.width = width
    cache.painted = true
end

function M.table_breaks(buf, row)
    if buf == 0 then buf = vim.api.nvim_get_current_buf() end
    local cache = buffers[buf]
    if not cache or not cache.tables[row] or cache.skip[row] or cache.hidden[row] then return nil end
    if cache.table_breaks[row] == nil then
        -- A visible table can include source rows outside the painted range.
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

local function reveal_row(win, row)
    local buf = vim.api.nvim_win_get_buf(win)
    local cache = buffers[buf]
    if not cache or not cache.hidden[row] then return end
    for _, block in ipairs(cache.blocks) do
        if row > block.first and row <= block.last then block.expanded = true end
    end
    cache.painted = false
    M.refresh(buf, row)
    vim.api.nvim_exec_autocmds('User', {
        pattern = 'MarkdownDetailsChanged', modeline = false,
        data = { buf = buf, win = win },
    })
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
        M.refresh(buf, row)
        cache = buffers[buf]
    end
    if not cache.hidden[row] then return false end
    if searching[win] then
        reveal_row(win, row)
        return false
    end
    for _, block in ipairs(cache.blocks) do
        if not block.expanded and row > block.first and row <= block.last then
            local target = block.first
            if previous and previous - 1 <= block.first
                and block.last + 1 < #cache.lines then
                target = block.last + 1
            end
            vim.api.nvim_win_set_cursor(win, { target + 1, 0 })
            return true
        end
    end
    return false
end

function M.clear(buf)
    if buf == 0 then buf = vim.api.nvim_get_current_buf() end
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    if buffers[buf] then buffers[buf].painted = false end
end

local function set_details(expanded, all)
    if vim.wo.diff then return false end
    local buf = vim.api.nvim_get_current_buf()
    local ft = vim.bo[buf].filetype
    if (ft ~= 'markdown' and ft ~= 'markdown.mdx')
        or vim.b[buf].markdown_visual_wrap == false then return false end
    local row = vim.api.nvim_win_get_cursor(0)[1] - 1
    M.refresh(buf, row)
    local cache = buffers[buf]
    local changed = false
    for i = #cache.blocks, 1, -1 do
        local block = cache.blocks[i]
        if all or row >= block.first and row <= block.last then
            local state = expanded
            if state == nil then state = not block.expanded end
            if block.expanded ~= state then
                block.expanded = state
                changed = true
                if not state and row ~= block.first then
                    row = block.first
                    vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
                end
            end
            if not all then break end
        end
    end
    if changed then
        cache.painted = false
        M.refresh(buf, row)
        vim.api.nvim_exec_autocmds('User', {
            pattern = 'MarkdownDetailsChanged', modeline = false,
            data = { buf = buf, win = vim.api.nvim_get_current_win() },
        })
    end
    return changed
end

function M.toggle()
    return set_details()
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
        callback = function(args) buffers[args.buf] = nil end,
    })
    vim.api.nvim_create_user_command('MarkdownDetailsToggle', M.toggle, {})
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
