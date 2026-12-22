local wrap_text = require('nvim_config.rendermark.wrap.text')
local table_state = require('nvim_config.rendermark.table_state')
local deco = require('nvim_config.rendermark.deco')
local html = require('nvim_config.rendermark.html')
local M = {}
local table_rows = table_state.rows
local dw = wrap_text.dw
local slice_concat = wrap_text.slice_concat
local wrap_indices = wrap_text.wrap_indices
local char_items = wrap_text.char_items
local push_chunk = wrap_text.push_chunk

-- Split a table row into trimmed cells, unescaping "\|". Each char keeps its
-- source byte offset: { text, chars = { { c, b }, ... } }.
local function split_cells_pos(line)
    local chars = vim.fn.split(line, '\\zs')
    local pos = {}
    local acc = 0
    for i, c in ipairs(chars) do
        pos[i] = acc
        acc = acc + #c
    end

    local a, b = 1, #chars
    while a <= b and chars[a]:match('%s') do a = a + 1 end
    while b >= a and chars[b]:match('%s') do b = b - 1 end
    local lead = a <= b and chars[a] == '|'
    local trail = false

    local cells, cur = {}, {}
    local i = a
    while i <= b do
        local c = chars[i]
        if c == '\\' and i + 1 <= b and chars[i + 1] == '|' then
            cur[#cur + 1] = { c = '|', b = pos[i + 1] }
            i = i + 2
        elseif c == '|' then
            trail = i == b
            cells[#cells + 1] = cur
            cur = {}
            i = i + 1
        else
            cur[#cur + 1] = { c = c, b = pos[i] }
            i = i + 1
        end
    end
    cells[#cells + 1] = cur
    if trail then table.remove(cells) end
    if lead then table.remove(cells, 1) end

    local out = {}
    for _, cell in ipairs(cells) do
        local s, e = 1, #cell
        while s <= e and cell[s].c:match('%s') do s = s + 1 end
        while e >= s and cell[e].c:match('%s') do e = e - 1 end
        local chs, txt = {}, {}
        for k = s, e do
            chs[#chs + 1] = cell[k]
            txt[#txt + 1] = cell[k].c
        end
        out[#out + 1] = { text = table.concat(txt), chars = chs }
    end
    return out
end

-- Rows are re-split on every render, but typing changes one line of a large
-- table; results are read-only, so memoize by line text.
local split_cache, split_cache_n = {}, 0
function M.split_cells_pos(line)
    local cells = split_cache[line]
    if not cells then
        if split_cache_n >= 20000 then split_cache, split_cache_n = {}, 0 end
        cells = split_cells_pos(line)
        split_cache[line], split_cache_n = cells, split_cache_n + 1
    end
    return cells
end

-- Plain-string variant of split_cells_pos.
function M.split_cells(line)
    local out = {}
    for i, cell in ipairs(M.split_cells_pos(line)) do
        out[i] = cell.text
    end
    return out
end

-- Column alignments from the delimiter row.
function M.parse_aligns(delim_line)
    local aligns = {}
    for i, c in ipairs(M.split_cells(delim_line)) do
        local l = c:sub(1, 1) == ':'
        local r = c:sub(-1) == ':'
        if l and r then
            aligns[i] = 'center'
        elseif r then
            aligns[i] = 'right'
        else
            aligns[i] = 'left'
        end
    end
    return aligns
end

-- Wrap a cell to `width` columns; always >= 1 row.
function M.wrap_cell(text, width)
    if width < 1 then width = 1 end
    local chars = vim.fn.split(text, '\\zs')
    if #chars == 0 then
        return { '' }
    end
    local lines = {}
    for _, r in ipairs(wrap_indices(char_items(chars), width, width)) do
        lines[#lines + 1] = slice_concat(chars, r[1], r[2])
    end
    return lines
end

-- Column widths capped at `cap`; leftover budget goes back to capped columns, and
-- overflow shrinks proportionally down to `min`.
function M.compute_table_layout(rows, avail, cap, min)
    local N = 0
    for _, r in ipairs(rows) do
        if #r > N then N = #r end
    end
    if N == 0 then
        return {}
    end

    local natural, capped, sum_capped = {}, {}, 0
    for c = 1, N do
        local w = 1
        for _, r in ipairs(rows) do
            local cw = dw(r[c] or '')
            if cw > w then w = cw end
        end
        natural[c] = w
        capped[c] = math.min(w, cap)
        sum_capped = sum_capped + capped[c]
    end

    local budget = avail - (3 * N + 1) -- 2 padding/col + (N+1) vertical bars
    if budget < N * min then
        -- Too narrow for the floor: shrink further, since a row must not wrap.
        min = math.max(1, math.floor(budget / N))
        budget = math.max(budget, N)
    end

    local widths = {}
    for c = 1, N do
        widths[c] = capped[c]
    end

    if sum_capped <= budget then
        local leftover = budget - sum_capped
        local deficit, total_deficit = {}, 0
        for c = 1, N do
            deficit[c] = natural[c] - capped[c]
            total_deficit = total_deficit + deficit[c]
        end
        local give = math.min(leftover, total_deficit)
        if give > 0 then
            local alloc, frac, used = {}, {}, 0
            for c = 1, N do
                local exact = give * deficit[c] / total_deficit
                alloc[c] = math.floor(exact)
                frac[c] = exact - alloc[c]
                used = used + alloc[c]
            end
            local order = {}
            for c = 1, N do order[c] = c end
            table.sort(order, function(a, b) return frac[a] > frac[b] end)
            for k = 1, give - used do
                alloc[order[k]] = alloc[order[k]] + 1
            end
            for c = 1, N do
                widths[c] = capped[c] + math.min(alloc[c], deficit[c])
            end
        end
    else
        local function total()
            local s = 0
            for c = 1, N do s = s + widths[c] end
            return s
        end
        while total() > budget do
            local idx, mx = nil, min
            for c = 1, N do
                if widths[c] > mx then mx, idx = widths[c], c end
            end
            if not idx then break end
            widths[idx] = widths[idx] - 1
        end
    end
    return widths
end

-- Map a cell's chars through inline runs into display items { c, w, hl, sp, b },
-- dropping concealed chars. `real` items show their source char unchanged.
local plain_items = setmetatable({}, { __mode = 'k' }) -- chars -> items without inline markup
local function styled_cell(chars, runs, breaks)
    local plain = not runs and not breaks
    if plain and plain_items[chars] then return plain_items[chars] end
    local items = {}
    local function add(c, hl, b, replaced)
        local tab = c == '\t' -- a tab stop means nothing inside a cell
        items[#items + 1] = { c = tab and ' ' or c, w = tab and 1 or dw(c), hl = hl,
            sp = c:match('%s') ~= nil, b = b, real = not tab and not replaced }
    end
    if not runs then
        for _, ch in ipairs(chars) do
            if breaks and breaks[ch.b] then
                items[#items + 1] = { c = '', w = 0, br = true }
            end
            if ch.image then
                items[#items + 1] = ch.image
            elseif ch.error then
                add(ch.c, 'WarningMsg', ch.b, true)
            else
                add(ch.c, nil, ch.b)
            end
        end
        if plain then plain_items[chars] = items end
        return items
    end
    local ri = 1
    local emitted = {} -- conceal anchors already replaced
    for _, ch in ipairs(chars) do
        if breaks and breaks[ch.b] then
            items[#items + 1] = { c = '', w = 0, br = true }
        end
        while ri <= #runs and runs[ri].e <= ch.b do
            ri = ri + 1
        end
        local r = runs[ri]
        if ch.image then
            items[#items + 1] = ch.image
        elseif ch.error then
            add(ch.c, 'WarningMsg', ch.b, true)
        elseif not (r and ch.b >= r.s) then
            add(ch.c, nil, ch.b)
        elseif r.conceal == '' then
        elseif r.conceal then
            if not emitted[r.conceal_anchor] then
                emitted[r.conceal_anchor] = true
                add(r.conceal, r.hl, ch.b, true)
            end
        else
            add(ch.c, r.hl, ch.b)
        end
    end
    return items
end

-- Wrap display items to `width` columns.
local function wrap_items(items, width)
    if width < 1 then width = 1 end
    if #items == 0 then
        return { {} }
    end
    local rows = {}
    local segment = {}
    local function append_segment()
        if #segment == 0 then
            rows[#rows + 1] = {}
        else
            for _, r in ipairs(wrap_indices(segment, width, width)) do
                local row = {}
                for k = r[1], r[2] do
                    row[#row + 1] = segment[k]
                end
                rows[#rows + 1] = row
            end
        end
    end
    for _, item in ipairs(items) do
        if item.br then
            append_segment()
            segment = {}
        else
            segment[#segment + 1] = item
        end
    end
    append_segment()
    return rows
end

local function table_border(left, mid, right, widths)
    local parts = {}
    for c = 1, #widths do
        parts[c] = string.rep('─', widths[c] + 2)
    end
    return left .. table.concat(parts, mid) .. right
end

-- Lay out a pipe table as a boxed grid. Returns { first, last, draw }, or nil when
-- the grid cannot fit; draw(lnum0, state) paints one source row. Its first screen
-- row is the source text itself, with markers concealed and borders and padding
-- inserted, so the cursor, search, selection and mouse work natively. Borders and
-- wrapped cell rows are virt_lines. `state`:
--   raw       - show the source (insert mode)
--   cursor    - cursor byte, marked when it is in a wrapped cell row
--   highlight - function(byte) -> extra highlight for wrapped cell rows
function M.layout_table(buf, t_start, t_end, avail, inline, config, ns, starts, folded, layouts)
    folded = folded or {}
    local lines = vim.api.nvim_buf_get_lines(buf, t_start, t_end + 1, false)
    if #lines < 2 then
        return
    end

    local prefix = lines[1]:sub(1, starts[t_start] or 0)
    local prefix_width = dw(prefix)
    avail = math.max(1, avail - prefix_width)
    local aligns = M.parse_aligns(lines[2]:sub((starts[t_start + 1] or 0) + 1))
    local image = require('nvim_config.rendermark.image')
    local cell_w = tonumber(vim.g.neopp_cell_width_px) or 10
    local cell_h = tonumber(vim.g.neopp_cell_height_px) or 18
    local max_rows = tonumber(vim.g.neopp_image_max_height_rows) or 30
    local zoom = tonumber(vim.g.neopp_font_zoom_scale) or 1
    local active = image.is_active()

    local function image_chars(cell, row)
        if not active or not cell.text:find('[!<]') then return cell.chars end
        local images = {}
        image.scan_markdown_image_text(buf, row, cell.text, images)
        local chars, offset, index = {}, 0, 1
        for _, ch in ipairs(cell.chars) do
            local img = images[index]
            if img and offset >= img.byte_end_col then
                index = index + 1
                img = images[index]
            end
            if img and not img.error and offset >= img.byte_col and offset < img.byte_end_col then
                if offset == img.byte_col then
                    local placed = vim.deepcopy(img)
                    placed.col, placed.byte_col = ch.b, ch.b
                    local w, h = image.compute_image_display_size(placed, avail * cell_w, max_rows, cell_h, zoom)
                    chars[#chars + 1] = { b = ch.b, image = {
                        c = string.rep(' ', math.ceil(w / cell_w)), w = math.ceil(w / cell_w),
                        image = placed, display_w = w, display_h = h,
                    } }
                end
            else
                chars[#chars + 1] = ch
            end
            if img and img.error and offset < img.byte_end_col
                and offset + #ch.c >= img.byte_end_col then
                for _, c in ipairs(vim.fn.split(image.image_error_text(img) or '', '\\zs')) do
                    chars[#chars + 1] = { c = c, b = ch.b, error = true }
                end
            end
            offset = offset + #ch.c
        end
        return chars
    end

    local function styled_row(lnum0)
        local row = {}
        local start = starts[lnum0] or 0
        local cells = M.split_cells_pos(lines[lnum0 - t_start + 1]:sub(start + 1))
        for c = 1, #aligns do
            local cell = cells[c]
            if cell and start > 0 then
                local chars = {}
                for i, ch in ipairs(cell.chars) do
                    chars[i] = { c = ch.c, b = ch.b + start }
                end
                cell = { text = cell.text, chars = chars }
            end
            row[c] = cell and styled_cell(image_chars(cell, lnum0), inline[lnum0],
                html.table_breaks(buf, lnum0)) or {}
        end
        return row
    end
    local header = styled_row(t_start)
    local data = {}
    for lnum0 = t_start + 2, t_end do
        data[#data + 1] = styled_row(lnum0)
    end

    -- Layout from the conceal-stripped text.
    local function disp_rows(cells)
        local rows = { {} }
        for c, items in ipairs(cells) do
            local part = 1
            for _, it in ipairs(items) do
                if it.br then
                    part = part + 1
                    rows[part] = rows[part] or {}
                else
                    rows[part][c] = (rows[part][c] or '') .. it.c
                end
            end
        end
        for _, row in ipairs(rows) do
            for c = 1, #cells do row[c] = row[c] or '' end
        end
        return rows
    end
    local all_rows = disp_rows(header)
    for _, d in ipairs(data) do
        vim.list_extend(all_rows, disp_rows(d))
    end
    local widths = M.compute_table_layout(all_rows, avail,
        config.table_max_col_width, config.table_min_col_width)
    local N = #widths
    local grid = N + 1
    for c = 1, N do grid = grid + widths[c] + 2 end
    if N == 0 or grid > avail then
        return
    end
    for c = 1, N do
        aligns[c] = aligns[c] or 'left'
    end

    local top = table_border('┌', '┬', '┐', widths)
    local sep = table_border('├', '┼', '┤', widths)
    local bot = table_border('└', '┴', '┘', widths)

    -- Screen rows of one source row, each a list of pieces { text, hl, b, real, w }.
    local function row_block(cells, lnum0)
        local images = {}
        local cols, height = {}, 1
        for c = 1, N do
            local items = cells[c] or {}
            for _, it in ipairs(items) do
                if it.image then
                    it.display_w, it.display_h = image.compute_image_display_size(
                        it.image, widths[c] * cell_w, max_rows, cell_h, zoom)
                    it.w = math.ceil(it.display_w / cell_w)
                    it.c = string.rep(' ', it.w)
                end
            end
            cols[c] = {}
            for _, row in ipairs(wrap_items(items, widths[c])) do
                local h = 1
                for _, it in ipairs(row) do
                    if it.image then h = math.max(h, math.ceil(it.display_h / cell_h)) end
                end
                cols[c][#cols[c] + 1] = row
                for _ = 2, h do
                    local blank = {}
                    for _, it in ipairs(row) do
                        blank[#blank + 1] = { c = string.rep(' ', it.w), w = it.w }
                    end
                    cols[c][#cols[c] + 1] = blank
                end
            end
            if #cols[c] > height then height = #cols[c] end
        end
        local out = {}
        for k = 1, height do
            local pieces = { { '│', 'RendermarkTableBorder' } }
            for c = 1, N do
                local row = cols[c][k] or {}
                local used = 0
                for _, it in ipairs(row) do
                    used = used + it.w
                end
                local extra = math.max(widths[c] - used, 0)
                local lpad, rpad = 0, extra
                if aligns[c] == 'right' then
                    lpad, rpad = extra, 0
                elseif aligns[c] == 'center' then
                    lpad = math.floor(extra / 2)
                    rpad = extra - lpad
                end
                pieces[#pieces + 1] = { string.rep(' ', lpad + 1), config.hl }
                local col = prefix_width + 2 + lpad
                for prev = 1, c - 1 do col = col + widths[prev] + 3 end
                for _, it in ipairs(row) do
                    if it.image then
                        local img = vim.deepcopy(it.image)
                        img.table_layout = { row = k - 1, col = col,
                            width = it.display_w, height = it.display_h }
                        images[#images + 1] = img
                        local label = image._stub_active and ('[img: ' .. vim.fn.fnamemodify(img.path, ':t') .. ']') or ''
                        label = vim.fn.strcharpart(label, 0, it.w)
                        pieces[#pieces + 1] = { label .. string.rep(' ', math.max(0, it.w - dw(label))), config.hl }
                    else
                        pieces[#pieces + 1] = { it.c, wrap_text.with_base(config.hl, it.hl),
                            b = it.b, real = it.real, col = col, w = it.w, cell = c }
                    end
                    col = col + it.w
                end
                pieces[#pieces + 1] = { string.rep(' ', rpad + 1), config.hl }
                pieces[#pieces + 1] = { '│', 'RendermarkTableBorder' }
            end
            out[k] = pieces
        end
        return out, images
    end

    local function set(lnum0, col, opts)
        vim.api.nvim_buf_set_extmark(buf, ns, lnum0, col, opts)
    end
    -- Show `pieces` in place of the source: conceal what is not a real piece and
    -- insert the rest as inline text.
    local function inplace(lnum0, pieces)
        local raw = lines[lnum0 - t_start + 1] or ''
        local at, pending = starts[lnum0] or 0, {}
        local function flush(b)
            if b > at then set(lnum0, at, { end_col = b, conceal = '' }) end
            if #pending > 0 then
                set(lnum0, b, { virt_text = pending, virt_text_pos = 'inline', hl_mode = 'combine' })
                pending = {}
            end
        end
        for _, piece in ipairs(pieces) do
            if piece.real then
                if piece.b > at or #pending > 0 then flush(piece.b) end
                at = piece.b + #piece[1]
            else
                push_chunk(pending, piece[1], piece[2])
            end
        end
        flush(#raw)
    end
    local function chunks_of(pieces, highlight)
        local chunks = {}
        for _, piece in ipairs(pieces) do
            local extra = piece.b and highlight and highlight(piece.b)
            local hl = piece[2]
            if extra then
                hl = type(hl) == 'table' and vim.list_extend({}, hl) or { hl }
                hl[#hl + 1] = extra
            end
            push_chunk(chunks, piece[1], hl)
        end
        return chunks
    end
    local function vlines(lnum0, rows, above)
        if #rows == 0 then
            return
        end
        if prefix_width > 0 then
            local lead = deco.prefix_chunks(prefix, prefix_width) or { { string.rep(' ', prefix_width) } }
            for i, row in ipairs(rows) do
                rows[i] = vim.list_extend(vim.deepcopy(lead), row)
            end
        end
        set(lnum0, 0, { virt_lines = rows, virt_lines_above = above or nil })
    end
    local function border(text)
        return { { text, 'RendermarkTableBorder' } }
    end

    local grid_table = { first = t_start, last = t_end, folded = folded, hits = {}, tall = {} }
    function grid_table.draw(lnum0, state)
        vim.api.nvim_buf_clear_namespace(buf, ns, lnum0, lnum0 + 1)
        table_rows[buf][lnum0], layouts[lnum0] = {}, {}
        grid_table.hits[lnum0], grid_table.tall[lnum0] = nil, nil
        if folded[lnum0] then return end
        if lnum0 == t_start then vlines(lnum0, { border(top) }, true) end
        if lnum0 == t_start + 1 then
            if not state.raw then inplace(lnum0, border(#data > 0 and sep or bot)) end
            return
        end
        local below = {}
        if lnum0 > t_start then below[1] = border(lnum0 == t_end and bot or sep) end
        if state.raw then return vlines(lnum0, below) end

        local block, images = row_block(lnum0 == t_start and header or data[lnum0 - t_start - 1], lnum0)
        table_rows[buf][lnum0] = images
        for _, img in ipairs(images) do layouts[lnum0][img.byte_col] = img.table_layout end
        inplace(lnum0, block[1])
        local cursor
        for k = 2, state.cursor and #block or 0 do
            for _, piece in ipairs(block[k]) do
                if piece.b and piece.b <= state.cursor and state.cursor < piece.b + #piece[1] then
                    cursor = piece.b
                end
            end
        end
        local rows = {}
        for k = 2, #block do
            rows[#rows + 1] = chunks_of(block[k], function(b)
                return b == cursor and 'Cursor' or state.highlight and state.highlight(b)
            end)
        end
        vlines(lnum0, vim.list_extend(rows, below))
        grid_table.hits[lnum0], grid_table.tall[lnum0] = block, #block > 1
    end
    return grid_table
end

-- Source byte shown at display column `col` of screen row `k` of a drawn row.
function M.byte_at(block, k, col)
    local best
    for _, piece in ipairs(block[k] or {}) do
        if piece.b and (not best or piece.col <= col) then best = piece end
    end
    return best and best.b
end

return M
