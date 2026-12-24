local M = {}

function M.setup_loupe()
    vim.g.LoupeCenterResults = 0
end

function M.setup_vsnip()
    vim.g.vsnip_snippet_dir = vim.fn.stdpath('config') .. '/vsnip'
end

function M.setup_fugitive()
    -- 'winfixheight' stays with the window when its buffer changes, so release it
    -- while another buffer is shown. w:fugitive_pinned is true while our pin is on
    -- and false while released; windows pinned by others never get it.
    local function pin()
        if vim.wo.winfixheight then return end
        vim.opt_local.winfixheight = true
        vim.w.fugitive_pinned = true
    end
    vim.api.nvim_create_autocmd('FileType', { pattern = 'fugitive', callback = pin })
    vim.api.nvim_create_autocmd('BufEnter', {
        callback = function()
            local is_status = vim.bo.filetype == 'fugitive'
            if vim.w.fugitive_pinned == false and is_status then
                pin()
            elseif vim.w.fugitive_pinned and not is_status then
                vim.opt_local.winfixheight = false
                vim.w.fugitive_pinned = false
            end
        end,
    })
    -- In a commit object `o` on a file opens another diff pair; without closing
    -- the previous pair all four windows diff against each other.
    vim.api.nvim_create_autocmd('User', {
        pattern = 'FugitiveCommit',
        callback = function()
            local buf = vim.api.nvim_get_current_buf()
            local rhs = vim.fn.maparg('o', 'n')
            if not rhs:find('GF%(') then return end
            local cmd = rhs:gsub('^:<C%-U>', ''):gsub('<CR>$', '')
            vim.keymap.set('n', 'o', function()
                -- Pick first: fugitive turns diff off in a pair's survivor.
                -- Other tabs showing this commit keep their own pairs.
                local stale = vim.tbl_filter(function(win)
                    return vim.w[win].fugitive_o_buf == buf and vim.wo[win].diff
                end, vim.api.nvim_tabpage_list_wins(0))
                for _, win in ipairs(stale) do
                    if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, false) end
                end
                local before = {}
                for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do before[win] = true end
                vim.cmd(cmd)
                for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
                    if not before[win] then vim.w[win].fugitive_o_buf = buf end
                end
            end, { buffer = buf, silent = true })
        end,
    })
end

return M
