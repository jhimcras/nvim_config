local M = {}
local scoped_without_windows = {}

function M.is_markdown(buf)
    local ft = vim.bo[buf].filetype
    return ft == 'markdown' or ft == 'markdown.mdx'
end

function M.active(win)
    return vim.wo[win].diff and M.is_markdown(vim.api.nvim_win_get_buf(win))
end

-- Marks are buffer-wide, even when a buffer is also open outside the diff.
function M.scope(namespaces)
    local visible, has_diff = {}, false
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if M.active(win) then
            has_diff = true
        else
            visible[#visible + 1] = win
        end
    end
    for _, ns in ipairs(namespaces) do
        local current = vim.api.nvim__ns_get(ns).wins
        if has_diff and #visible == 0 then
            if not scoped_without_windows[ns] then
                -- An empty wins list makes the namespace global. Scope it again
                -- without adding any windows to hide the marks everywhere.
                vim.api.nvim__ns_set(ns, { wins = {} })
                vim.api.nvim__ns_set(ns, {})
                scoped_without_windows[ns] = true
            end
        elseif has_diff then
            if not vim.deep_equal(current, visible) then
                vim.api.nvim__ns_set(ns, { wins = visible })
            end
            scoped_without_windows[ns] = nil
        elseif #current > 0 or scoped_without_windows[ns] then
            vim.api.nvim__ns_set(ns, { wins = {} })
            scoped_without_windows[ns] = nil
        end
    end
end

return M
