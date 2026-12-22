-- What the current window shows, read from the drawn screen.
local M = {}

local function row_text(row, first, last)
    local cells = {}
    for col = first, last do cells[#cells + 1] = vim.fn.screenstring(row, col) end
    return (table.concat(cells):gsub('%s+$', ''))
end

-- Screen rows of a 1-based buffer line with the virtual lines below it.
function M.line(lnum)
    vim.cmd('redraw')
    local win = vim.api.nvim_get_current_win()
    local info = vim.fn.getwininfo(win)[1]
    local first = vim.fn.screenpos(win, lnum, 1).row
    assert(first > 0, 'line ' .. lnum .. ' is off screen')
    local stop = info.winrow + info.height
    if lnum < vim.fn.line('$') then
        local following = vim.fn.screenpos(win, lnum + 1, 1).row
        if following > 0 then stop = following end
    end
    local rows = {}
    for row = first, stop - 1 do
        rows[#rows + 1] = row_text(row, info.wincol + info.textoff, info.wincol + info.width - 1)
    end
    if lnum == vim.fn.line('$') then
        while rows[#rows]:match('^~?$') and #rows > 1 do rows[#rows] = nil end
    end
    return rows
end

-- All text rows of the window.
function M.window()
    vim.cmd('redraw')
    local info = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1]
    local rows = {}
    for row = info.winrow, info.winrow + info.height - 1 do
        rows[#rows + 1] = row_text(row, info.wincol + info.textoff, info.wincol + info.width - 1)
    end
    return rows
end

-- Highlight attribute of the first screen cell of `text`.
function M.attr(text)
    vim.cmd('redraw')
    for row = 1, vim.o.lines do
        local line, at = '', {}
        for col = 1, vim.o.columns do
            local cell = vim.fn.screenstring(row, col)
            at[#line + 1] = col
            line = line .. cell
        end
        local found = line:find(text, 1, true)
        if found then return vim.fn.screenattr(row, at[found]) end
    end
end

return M
