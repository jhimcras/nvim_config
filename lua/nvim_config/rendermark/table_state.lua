-- rows: buf -> row -> images of the last drawn window.
-- windows: win -> row -> byte column -> image layout, since column widths differ.
local M = { rows = {}, windows = {} }
local table_enabled = true

function M.set_enabled(enabled)
    table_enabled = enabled
end

function M.table_row(buf, row)
    local rows = M.rows[buf]
    return rows and rows[row]
end

function M.window(win)
    M.windows[win] = M.windows[win] or {}
    return M.windows[win]
end

-- Forget what `win` drew, except rows another window still draws.
function M.drop_window(win, buf)
    local drawn = M.windows[win]
    M.windows[win] = nil
    for row in pairs(M.rows[buf] and drawn or {}) do
        local shared = false
        for _, other in ipairs(vim.fn.win_findbuf(buf)) do
            shared = shared or M.windows[other] and M.windows[other][row] ~= nil
        end
        if not shared then M.rows[buf][row] = nil end
    end
end

-- Layout of a table image in `win`; nil where that window does not draw it.
function M.image_layout(win, image)
    local rows = M.windows[win]
    if not rows then return image.table_layout end
    return rows[image.row] and rows[image.row][image.byte_col or image.col]
end

local function buffer_enabled(buf)
    return vim.g.markdown_visual_wrap_enabled ~= false and vim.b[buf].markdown_visual_wrap == true
end

local table_query -- lazy treesitter query: pipe tables
local function get_table_query()
    if table_query == nil then
        local ok, q = pcall(vim.treesitter.query.parse, 'markdown', '[(pipe_table) (paragraph)] @t')
        table_query = ok and q or false
    end
    return table_query or nil
end

-- Pipe tables touching [first, last). Row bounds and prefix columns are 0-based.
function M.find_tables(buf, root, first, last)
    local tables = {}
    local tq = table_enabled and get_table_query() or nil
    if not tq then
        return tables
    end
    for _, node in tq:iter_captures(root, buf, first, last) do
        local r1, c1, r2, c2 = node:range()
        if c2 == 0 then r2 = r2 - 1 end
        if r2 >= first and r1 < last then
            if node:type() == 'pipe_table' then
                local starts = {}
                for child in node:iter_children() do
                    if child:type() ~= 'block_continuation' then
                        local row, col = child:range()
                        starts[row] = col
                    end
                end
                tables[#tables + 1] = { r1, r2, starts }
            elseif r2 > r1 then
                -- The grammar can leave a one-column table without its closing
                -- delimiter pipe as a paragraph.
                local header, delim = unpack(vim.api.nvim_buf_get_lines(buf, r1, r1 + 2, false))
                if header:sub(c1 + 1):match('^|%s*[^|%s][^|]*$')
                    and delim:match('^%s*|%s*:?[%-]+:?%s*$') then
                    tables[#tables + 1] = { r1, r2, {} }
                end
            end
        end
    end
    return tables
end

-- Rows of [first, last) inside tables this module draws, rendered yet or not.
-- Their images belong to the table layout, never to the inline image renderer.
function M.table_source_rows(buf, first, last)
    local rows = {}
    if not table_enabled or not buffer_enabled(buf) then
        return rows
    end
    local ok, parser = pcall(vim.treesitter.get_parser, buf, 'markdown')
    if not ok or not parser then
        return rows
    end
    local ok_tree, trees = pcall(function() return parser:parse({ first, last }) end)
    local tree = ok_tree and trees and trees[1]
    if not tree then
        return rows
    end
    for _, t in ipairs(M.find_tables(buf, tree:root(), first, last)) do
        for l = t[1], t[2] do
            rows[l] = true
        end
    end
    return rows
end

-- Row heights and table image placement, which image positions depend on.
return M
