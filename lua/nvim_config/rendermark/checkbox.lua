-- Toggle `[ ]`/`[x]` on the cursor line or Visual selection (Obsidian syntax).
-- A list item without a checkbox gets `[ ]`; non-list lines are untouched.

local html_tokens = require('nvim_config.rendermark.html_tokens')
local ut = require('nvim_config.util.map')

local M = {}

-- Rows (0-based) of an html_block that begin inside an HTML comment.
local function comment_rows(buf, node)
    local first, _, last = node:range()
    local rows, in_comment = {}, false
    for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, first, last + 1, false)) do
        rows[first + i - 1] = in_comment
        in_comment = select(2, html_tokens.scan(line, in_comment))
    end
    return rows
end

-- `comments` caches comment_rows per html_block for one toggle.
local function toggled(buf, line, row, root, comments, columns)
    local start = 1
    local quote_end = line:match('^%s*>%s*()', start)
    while quote_end do
        start = quote_end
        quote_end = line:match('^>%s*()', start)
    end
    local marker, text = line:match('^%s*()[-*+]%s+()', start)
    if not marker then marker, text = line:match('^%s*()%d+[.)]%s+()', start) end
    if not marker then return line end

    local node = root and root:named_descendant_for_range(row, marker - 1, row, marker)
    while node do
        local kind = node:type()
        if kind == 'fenced_code_block' or kind == 'indented_code_block'
            or kind == 'thematic_break' or kind == 'minus_metadata' or kind == 'plus_metadata' then
            return line
        end
        if kind == 'html_block' then
            local id = node:id()
            comments[id] = comments[id] or comment_rows(buf, node)
            if comments[id][row] then return line end
        end
        node = node:parent()
    end

    local prefix, rest = line:sub(1, text - 1), line:sub(text)
    local box, tail = rest:match('^%[([^%[%]]+)%](.*)$')
    local has_box = box and (tail == '' or tail:match('^%s')) and vim.fn.strchars(box) == 1
    if columns then
        local left = columns[1]
        local last = has_box and text + #box + 1 or text - 1
        if left[3] > last or (has_box and left[3] == last and left[4] > 0) then
            return line
        end
    end
    if has_box then
        if box ~= ' ' and box ~= 'x' and box ~= 'X' then return line end
        local new_box = box == ' ' and 'x' or ' '
        return prefix .. '[' .. new_box .. ']' .. tail
    end
    return prefix .. '[ ] ' .. rest
end

-- Rows [first, last] (0-based) are replaced in one call; only changed lines are written back.
local function toggle_rows(buf, first, last, block)
    if not vim.bo[buf].modifiable then
        vim.api.nvim_echo({ { 'Buffer is not modifiable', 'WarningMsg' } }, true, {})
        return
    end
    local ok, parser = pcall(vim.treesitter.get_parser, buf, 'markdown')
    local tree = ok and parser and parser:parse()[1]
    local root = tree and tree:root()
    local lines = vim.api.nvim_buf_get_lines(buf, first, last + 1, false)
    local out, changed, comments = {}, false, {}
    for i, line in ipairs(lines) do
        out[i] = toggled(buf, line, first + i - 1, root, comments, block and block[i])
        changed = changed or out[i] ~= line
    end
    if changed then vim.api.nvim_buf_set_lines(buf, first, first + #lines, false, out) end
end

function M.toggle_visual()
    local buf = vim.api.nvim_get_current_buf()
    local first, last = vim.fn.getpos("'<"), vim.fn.getpos("'>")
    local block
    if vim.fn.visualmode() == '\22' then
        block = vim.fn.getregionpos(first, last, { type = '\22', eol = true })
        if #block == 0 then return end
    end
    toggle_rows(buf, first[2] - 1, last[2] - 1, block)
end

function M.setup(_)
    local group = vim.api.nvim_create_augroup('rendermark_checkbox', { clear = true })
    vim.api.nvim_create_autocmd('FileType', {
        group = group,
        pattern = { 'markdown', 'markdown.mdx' },
        callback = function(args)
            local buf = args.buf
            ut.nnoremap('<C-Space>', function()
                local row = vim.api.nvim_win_get_cursor(0)[1] - 1
                toggle_rows(buf, row, row)
            end, { buffer = buf })
            ut.xnoremap('<C-Space>', ':<C-u>lua require("nvim_config.rendermark.checkbox").toggle_visual()<CR>',
                { buffer = buf })
        end,
    })
end

return M
