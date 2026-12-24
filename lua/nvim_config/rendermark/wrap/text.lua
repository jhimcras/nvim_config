local M = {}

local list_pat = [[^\s*\%(\d\+[.)]\|[-*+]\)\s\+\%(\[.\]\s\+\)\?]]

function M.dw(s)
    return vim.fn.strdisplaywidth(s)
end

-- Hanging indent (display columns) for continuation rows.
-- `render` (optional) gives deco's drawn widths: { checkbox, heading }.
function M.compute_indent(text, render)
    local quote = text:match('^%s*>[%s>]*') or ''
    local marker = vim.fn.matchstr(text:sub(#quote + 1), list_pat)
    if marker ~= '' then
        if render and render.checkbox and marker:match('%[.%]%s*$') then
            local kept = marker:match('^(%s*%d+[.)]%s+)') or marker:match('^%s*')
            return M.dw(quote .. kept) + render.checkbox
        end
        return M.dw(quote .. marker)
    end
    local hashes = text:match('^%s*(#+)%s+')
    if hashes then
        if render and render.heading then
            return M.dw(text:match('^%s*')) + (#hashes - 1) * render.heading
        end
        return M.dw(text:match('^%s*#+%s+'))
    end
    if quote ~= '' then
        return M.dw(quote)
    end
    return M.dw(text:match('^%s*') or '')
end

function M.slice_concat(t, a, b)
    local r = {}
    for k = a, b do
        r[#r + 1] = t[k]
    end
    return table.concat(r)
end

function M.flatten_runs(intervals, line_len)
    if not intervals or #intervals == 0 then
        return nil
    end
    local points, seen = {}, {}
    local function add_point(p)
        p = math.max(0, math.min(p, line_len))
        if not seen[p] then
            seen[p] = true
            points[#points + 1] = p
        end
    end
    for _, iv in ipairs(intervals) do
        add_point(iv.s)
        add_point(iv.e)
    end
    table.sort(points)

    local runs = {}
    for k = 1, #points - 1 do
        local s, e = points[k], points[k + 1]
        local active = {}
        for _, iv in ipairs(intervals) do
            if iv.s < e and iv.e > s then
                active[#active + 1] = iv
            end
        end
        if #active > 0 then
            table.sort(active, function(a, b)
                if (a.priority or 100) ~= (b.priority or 100) then
                    return (a.priority or 100) < (b.priority or 100)
                end
                return (a.seq or 0) < (b.seq or 0)
            end)
            local hl, conceal, anchor = {}, nil, nil
            for _, iv in ipairs(active) do
                if iv.hl then
                    hl[#hl + 1] = iv.hl
                end
                if iv.conceal ~= nil then
                    conceal, anchor = iv.conceal, iv.s
                end
            end
            runs[#runs + 1] = {
                s = s,
                e = e,
                hl = #hl > 0 and hl or nil,
                conceal = conceal,
                conceal_anchor = anchor,
            }
        end
    end
    return runs
end

function M.with_base(base_hl, hl)
    if not base_hl then
        return hl
    end
    local stack = { base_hl }
    if hl then
        if type(hl) == 'table' then
            vim.list_extend(stack, hl)
        else
            stack[#stack + 1] = hl
        end
    end
    return stack
end

function M.push_chunk(out, text, hl)
    if text == '' then
        return
    end
    local prev = out[#out]
    if prev and vim.deep_equal(prev[2], hl) then
        prev[1] = prev[1] .. text
    else
        out[#out + 1] = hl ~= nil and { text, hl } or { text }
    end
end

function M.slice_chunks(out, line, runs, sb, eb, base_hl)
    if not runs then
        M.push_chunk(out, line:sub(sb + 1, eb), M.with_base(base_hl, nil))
        return
    end
    local pos = sb
    for _, r in ipairs(runs) do
        if pos >= eb then
            break
        end
        if r.e > pos and r.s < eb then
            if r.s > pos then
                M.push_chunk(out, line:sub(pos + 1, math.min(r.s, eb)), M.with_base(base_hl, nil))
                pos = math.min(r.s, eb)
            end
            local s, e = math.max(r.s, pos), math.min(r.e, eb)
            if r.conceal == '' then
            elseif r.conceal then
                if r.conceal_anchor >= s and r.conceal_anchor < e then
                    M.push_chunk(out, r.conceal, M.with_base(base_hl, r.hl))
                end
            else
                M.push_chunk(out, line:sub(s + 1, e), M.with_base(base_hl, r.hl))
            end
            pos = e
        end
    end
    if pos < eb then
        M.push_chunk(out, line:sub(pos + 1, eb), M.with_base(base_hl, nil))
    end
end

function M.wrap_indices(items, width1, widthN, indent)
    local ranges = {}
    local line_start = 1
    local cur_w = 0
    local last_space = nil
    local budget = width1
    local start_col = 0

    local function push(stop_exclusive)
        local e = stop_exclusive - 1
        while e >= line_start and items[e].sp do
            e = e - 1
        end
        ranges[#ranges + 1] = { line_start, e }
    end

    local i = 1
    while i <= #items do
        local it = items[i]
        if it.sp then
            last_space = i
        end
        local width = it.tab and it.w + vim.fn.strdisplaywidth('\t', start_col + cur_w + it.w) or it.w
        if cur_w + width > budget and i > line_start then
            local stop, next_start
            if last_space and last_space >= line_start then
                stop = last_space
                next_start = last_space + 1
                while next_start <= #items and items[next_start].sp do
                    next_start = next_start + 1
                end
            else
                stop = i
                next_start = i
            end
            push(stop)
            budget = widthN
            start_col = indent or 0
            line_start = next_start
            last_space = nil
            cur_w = 0
            i = next_start
        else
            cur_w = cur_w + width
            i = i + 1
        end
    end

    if line_start <= #items then
        push(#items + 1)
    end
    return ranges
end

function M.char_items(chars)
    local items = {}
    for i, c in ipairs(chars) do
        items[i] = { w = M.dw(c), sp = c:match('%s') ~= nil }
    end
    return items
end

-- char_items aware of conceal `runs` and virt_text `inserts` ({ b, w }).
-- Every char is kept, so indices still align with byte_at.
function M.conceal_items(chars, byte_at, runs, inserts)
    local insert_at = {}
    if inserts then
        for _, ins in ipairs(inserts) do
            insert_at[ins.b] = (insert_at[ins.b] or 0) + ins.w
        end
    end
    local items = {}
    local ri = 1
    local emitted = {}
    for i, c in ipairs(chars) do
        local b = byte_at[i]
        local tab = c == '\t'
        local w = tab and 0 or M.dw(c)
        if runs then
            while ri <= #runs and runs[ri].e <= b do
                ri = ri + 1
            end
            local r = runs[ri]
            if r and b >= r.s then
                if r.conceal ~= nil then tab = false end
                if r.conceal == '' then
                    w = 0
                elseif r.conceal then
                    if emitted[r.conceal_anchor] then
                        w = 0
                    else
                        emitted[r.conceal_anchor] = true
                        w = M.dw(r.conceal)
                    end
                end
            end
        end
        items[i] = { w = w + (insert_at[b] or 0), sp = c:match('%s') ~= nil, tab = tab or nil }
    end
    return items
end

function M.wrap_line(text, width1, widthN, indent, runs, inserts)
    local chars = vim.fn.split(text, '\\zs')
    if #chars == 0 then
        return { first_end_byte = nil, lines = {}, spans = {} }
    end

    local byte_at = {}
    local acc = 0
    for i, c in ipairs(chars) do
        byte_at[i] = acc
        acc = acc + #c
    end
    byte_at[#chars + 1] = acc

    local ranges = M.wrap_indices(M.conceal_items(chars, byte_at, runs, inserts), width1, widthN, indent)
    if #ranges < 2 then
        return { first_end_byte = nil, lines = {}, spans = {} }
    end

    local indent_str = string.rep(' ', indent)
    local lines, spans = {}, {}
    for k = 2, #ranges do
        local s, e = ranges[k][1], ranges[k][2]
        lines[#lines + 1] = indent_str .. M.slice_concat(chars, s, e)
        spans[#spans + 1] = { byte_at[s], byte_at[e + 1] }
    end
    return { first_end_byte = byte_at[ranges[1][2] + 1], lines = lines, spans = spans }
end

-- Bytes [from, stop) of an overlong code line to show in `width` columns, one of them
-- kept for each '…'. The body starts at byte `start`, drawn at column `col`. Shows the
-- head, else the part around byte `cursor`: from `prev` while that still has it.
-- Tabs of a part without the head count one column.
function M.clip(line, start, col, width, cursor, prev)
    local function forward(from, room, tab_col)
        local b, used = from, 0
        while b < #line do
            local e = b + 1 + vim.str_utf_end(line, b + 1)
            local c = line:sub(b + 1, e)
            local w = c == '\t' and not tab_col and 1 or vim.fn.strdisplaywidth(c, (tab_col or 0) + used)
            if used + w > room then break end
            b, used = e, used + w
        end
        return b, used
    end
    local stop = forward(start, width - 1, col)
    if not cursor or cursor < stop then return start, stop end
    if prev and prev > start and prev < #line then
        prev = prev + vim.str_utf_start(line, prev + 1)
        stop = forward(prev, width - 2)
        if cursor >= prev and (cursor < stop or stop == #line) then return prev, stop end
    end
    local _, ahead = forward(cursor, math.floor(width / 2))
    local from, room = math.min(cursor, #line), width - 2 - ahead
    while from > start do
        local b = from - 1 + vim.str_utf_start(line, from)
        local c = line:sub(b + 1, from)
        room = room - (c == '\t' and 1 or M.dw(c))
        if room < 0 or b <= start then break end
        from = b
    end
    return from, (forward(from, width - 2))
end

-- Paddings that end screen rows of a window `full` columns wide, under native 'wrap'
-- without 'linebreak': after each <br> and at every word wrap within `width`, which
-- is below `full` so the space after the last word still fits its row.
-- `breaks` are { first, last } 1-based byte ranges. Returns { { byte, columns } }.
function M.fills(text, full, width, indent, runs, inserts, breaks)
    local chars = vim.fn.split(text, '\\zs')
    local byte_at, acc = {}, 0
    for i, c in ipairs(chars) do
        byte_at[i], acc = acc, acc + #c
    end
    byte_at[#chars + 1] = acc
    local items = M.conceal_items(chars, byte_at, runs, inserts)
    local out, first = {}, 1
    local function segment(last, broken)
        local part = {}
        for i = first, last do part[#part + 1] = items[i] end
        local lead = first == 1 and 0 or indent
        local ranges = M.wrap_indices(part, width - lead, width - indent, indent)
        if #ranges == 0 then ranges[1] = { 1, 0 } end
        for k, range in ipairs(ranges) do
            local stop = ranges[k + 1] and ranges[k + 1][1] - 1 or #part
            local col = k == 1 and lead or indent
            for i = range[1], stop do
                col = col + part[i].w + (part[i].tab and vim.fn.strdisplaywidth('\t', col) or 0)
            end
            if (ranges[k + 1] or broken) and col < full then
                out[#out + 1] = { byte_at[first + stop], full - col }
            end
        end
        first = last + 1
    end
    for i in ipairs(chars) do
        for _, token in ipairs(breaks or {}) do
            if byte_at[i + 1] == token.last then segment(i, true) end
        end
    end
    if first <= #chars then segment(#chars, false) end
    return out
end

return M
