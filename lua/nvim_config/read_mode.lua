-- READ mode: per-window reading view. Cursor hidden, editing blocked, scroll-only
-- navigation. <leader>r enters, <Esc> leaves.
-- rendermark checks M.is_active(win) to skip its cursor-line reveals.

local ut = require('nvim_config.util.map')
local M = {}

local win_state = {}     -- win -> { buf, saved_* options }
local locked_bufs = {}   -- buf -> { modifiable = original, wins = { [win] = true } }
local mapped_bufs = {}   -- buf -> true once keymaps are installed
local saved_guicursor = nil
local global_applied = false -- guicursor suppression active

local search_state = {} -- win -> { anchor = {line, col}, hl_id }
local search_ns = vim.api.nvim_create_namespace('read_mode_search')
-- True while a search parks the cursor at the match column; pin_current_view skips.
local resolving_search = false

local function wrap_refresh(win)
    if not vim.api.nvim_win_is_valid(win) then return end
    vim.api.nvim_exec_autocmds('User', {
        pattern = 'ReadModeChanged', modeline = false,
        data = { win = win, buf = vim.api.nvim_win_get_buf(win),
            active = vim.w[win].read_mode_active == true },
    })
end

-- 0/nil mean the current window.
local function resolve_win(win)
    if not win or win == 0 then
        return vim.api.nvim_get_current_win()
    end
    return win
end

function M.is_active(win)
    return win_state[resolve_win(win)] ~= nil
end

-- Fully blended cursor: hidden without covering the character.
local function hide_cursor()
    if saved_guicursor == nil then
        saved_guicursor = vim.o.guicursor
    end
    local normal = vim.api.nvim_get_hl(0, { name = 'Normal' })
    vim.api.nvim_set_hl(0, 'ReadModeHiddenCursor', {
        bg = normal.bg or 0,
        blend = 100,
    })
    vim.o.guicursor = 'a:block-blinkon0-ReadModeHiddenCursor'
end

local function restore_cursor()
    if saved_guicursor ~= nil then
        vim.o.guicursor = saved_guicursor
        saved_guicursor = nil
    end
end

-- guicursor is global, so gate on the focused window.
local function sync_global(win)
    win = resolve_win(win)
    local should = M.is_active(win)
    if should == global_applied then
        return
    end
    global_applied = should
    if should then
        hide_cursor()
    else
        restore_cursor()
    end
end

local function feed(keys)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), 'n', false)
end

-- Pin leftcol (and the cursor column, which drives it) to 0; wrap bails otherwise.
local function pin_current_view()
    if resolving_search then
        return
    end
    local win = vim.api.nvim_get_current_win()
    if not M.is_active(win) then
        return
    end
    local view = vim.fn.winsaveview()
    if view.leftcol ~= 0 then
        view.leftcol = 0
        view.col = 0
        vim.fn.winrestview(view)
    end
end

local function clear_search_highlight(win)
    local st = search_state[win]
    if st and st.hl_id and st.buf and vim.api.nvim_buf_is_valid(st.buf) then
        pcall(vim.api.nvim_buf_del_extmark, st.buf, search_ns, st.hl_id)
    end
end

-- Shared endpoint for /, n, N at `pos` {line, col0}: store the match as the n/N
-- anchor, clamp the cursor column to 0, then center and highlight the match.
local function resolve_match(win, pos)
    if not vim.api.nvim_win_is_valid(win) then
        return
    end
    local buf = vim.api.nvim_win_get_buf(win)
    clear_search_highlight(win)
    search_state[win] = { anchor = { pos[1], pos[2] }, buf = buf }

    vim.api.nvim_win_set_cursor(win, { pos[1], 0 }) -- leftcol never needs to move again
    vim.api.nvim_win_call(win, function() vim.cmd('normal! zz') end)

    local pattern = vim.fn.getreg('/')
    if pattern ~= '' then
        local line = vim.api.nvim_buf_get_lines(buf, pos[1] - 1, pos[1], false)[1]
        if line then
            -- matchstrpos gives 0-based end-exclusive cols, usable for extmarks.
            local ok, m = pcall(vim.fn.matchstrpos, line, pattern, pos[2])
            if ok and m[2] ~= -1 then
                local hl_id = vim.api.nvim_buf_set_extmark(buf, search_ns, pos[1] - 1, m[2], {
                    end_col = m[3],
                    hl_group = 'IncSearch',
                })
                search_state[win].hl_id = hl_id
            end
        end
    end
    wrap_refresh(win)
end

-- Buffer-local maps that check the window and fall through outside READ mode.
local function ensure_keymaps(buf)
    if mapped_bufs[buf] then
        return
    end
    mapped_bufs[buf] = true
    -- Outside READ, run the mapping that j/k had before this buffer-local one
    -- (feeding a bare key would skip it, e.g. the display-line gj/gk remap).
    local function fall_through(key, prev)
        local rhs = prev.rhs
        if prev.callback then
            rhs = prev.callback()
        elseif prev.expr == 1 then
            rhs = vim.api.nvim_eval(rhs)
        end
        if not rhs or rhs == '' then
            rhs = key
        end
        local count = vim.v.count
        local keys = (count > 0 and count or '') .. rhs
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), 'n', false)
    end
    local prev_j = vim.fn.maparg('j', 'n', false, true)
    local prev_k = vim.fn.maparg('k', 'n', false, true)
    ut.nnoremap('j', function()
        local win = vim.api.nvim_get_current_win()
        local image = package.loaded['nvim_config.rendermark.image']
        if image and image.scroll_image(1, vim.v.count1) then return end
        if M.is_active(win) then
            feed(vim.v.count1 .. '<C-e>')
        else
            fall_through('j', prev_j)
        end
    end, { buffer = buf })
    ut.nnoremap('k', function()
        local win = vim.api.nvim_get_current_win()
        local image = package.loaded['nvim_config.rendermark.image']
        if image and image.scroll_image(-1, vim.v.count1) then return end
        if M.is_active(win) then
            feed(vim.v.count1 .. '<C-y>')
        else
            fall_through('k', prev_k)
        end
    end, { buffer = buf })
    -- Capture the existing <Esc> mapping to call it directly when falling through.
    local prev_esc = vim.fn.maparg('<esc>', 'n', false, true)
    ut.nnoremap('<esc>', function()
        local win = vim.api.nvim_get_current_win()
        if M.is_active(win) then
            M.exit(win)
        elseif prev_esc.callback then
            prev_esc.callback()
        elseif prev_esc.rhs and prev_esc.rhs ~= '' then
            feed(prev_esc.rhs)
        else
            feed('<esc>')
        end
    end, { buffer = buf })

    local function search_repeat(cmd)
        return function()
            local win = vim.api.nvim_get_current_win()
            if not M.is_active(win) then
                feed(vim.v.count1 .. cmd)
                return
            end
            local st = search_state[win]
            local before = vim.fn.winsaveview()
            resolving_search = true
            local cur = vim.api.nvim_win_get_cursor(win)
            if st and st.anchor and st.anchor[1] == cur[1] then
                -- Cursor still on the match line: restore the true column so native
                -- n/N continues from it. After moving elsewhere, search from there.
                -- (guarded: this fires CursorMoved)
                pcall(vim.api.nvim_win_set_cursor, win, st.anchor)
            end
            local ok, err = pcall(vim.cmd, 'normal! ' .. vim.v.count1 .. cmd)
            local pos = vim.api.nvim_win_get_cursor(win)
            if not ok then
                -- Keep the READ view; report the boundary like native search.
                pcall(vim.fn.winrestview, before)
                vim.api.nvim_echo({ { tostring(err):match('E%d+:.*') or tostring(err) } }, true, { err = true })
            end
            resolving_search = false
            if ok then
                -- Deferred so other CursorMoved handlers place highlights first.
                vim.schedule(function()
                    resolve_match(win, pos)
                end)
            end
        end
    end
    ut.nnoremap('n', search_repeat('n'), { buffer = buf })
    ut.nnoremap('N', search_repeat('N'), { buffer = buf })
end

-- 'modifiable' is buffer-local, so the original value is kept per buffer and
-- restored only once no READ window shows it.
local function release_buffer(win, buf)
    local lock = buf and locked_bufs[buf]
    if not lock then
        return
    end
    lock.wins[win] = nil
    if next(lock.wins) then
        return
    end
    locked_bufs[buf] = nil
    if vim.api.nvim_buf_is_valid(buf) then
        vim.bo[buf].modifiable = lock.modifiable
    end
end

-- Save and clear 'modifiable'; release the buffer the window showed before.
local function apply_buffer(win, buf)
    local st = win_state[win]
    if st.buf ~= buf then
        release_buffer(win, st.buf)
    end
    st.buf = buf
    local lock = locked_bufs[buf]
    if not lock then
        lock = { modifiable = vim.bo[buf].modifiable, wins = {} }
        locked_bufs[buf] = lock
    end
    lock.wins[win] = true
    vim.bo[buf].modifiable = false
    ensure_keymaps(buf)
end

function M.enter(win)
    win = resolve_win(win)
    if M.is_active(win) or not vim.api.nvim_win_is_valid(win) then
        return
    end
    local buf = vim.api.nvim_win_get_buf(win)
    win_state[win] = {
        saved_cursorline = vim.wo[win].cursorline,
        saved_relativenumber = vim.wo[win].relativenumber,
        saved_scrolloff = vim.wo[win].scrolloff,
        saved_concealcursor = vim.wo[win].concealcursor,
    }
    -- Window flag readable without requiring this module.
    vim.w[win].read_mode_active = true
    apply_buffer(win, buf)
    vim.wo[win].cursorline = false
    vim.wo[win].relativenumber = false
    vim.wo[win].scrolloff = 0
    -- Conceal the cursor line too; the cursor is hidden.
    vim.wo[win].concealcursor = 'nvic'

    vim.api.nvim_win_call(win, function()
        local view = vim.fn.winsaveview()
        view.col = 0
        view.leftcol = 0
        vim.fn.winrestview(view)
    end)

    sync_global(win)
    wrap_refresh(win)
end

function M.exit(win)
    win = resolve_win(win)
    local st = win_state[win]
    if not st then
        return
    end
    win_state[win] = nil

    if vim.api.nvim_win_is_valid(win) then
        vim.wo[win].cursorline = st.saved_cursorline
        vim.wo[win].relativenumber = st.saved_relativenumber
        vim.wo[win].scrolloff = st.saved_scrolloff
        vim.wo[win].concealcursor = st.saved_concealcursor or ''
        vim.w[win].read_mode_active = nil
    end
    release_buffer(win, st.buf)
    clear_search_highlight(win)
    search_state[win] = nil

    sync_global(win)
    wrap_refresh(win)
end

function M.toggle(win)
    win = resolve_win(win)
    if M.is_active(win) then
        M.exit(win)
    else
        M.enter(win)
    end
end

function M.setup()
    local group = vim.api.nvim_create_augroup('read_mode', { clear = true })

    vim.api.nvim_create_autocmd('WinEnter', {
        group = group,
        callback = function() sync_global() end,
    })

    vim.api.nvim_create_autocmd('CursorMoved', {
        group = group,
        callback = pin_current_view,
    })

    -- :nohlsearch fires no autocmd but redraws; drop the match highlight then.
    -- The anchor stays so n/N still continue from it.
    vim.api.nvim_set_decoration_provider(search_ns, {
        on_start = function()
            if vim.v.hlsearch ~= 0 then
                return
            end
            for win, st in pairs(search_state) do
                if st.hl_id then
                    vim.schedule(function()
                        if vim.v.hlsearch == 0 and search_state[win] == st then
                            clear_search_highlight(win)
                            st.hl_id = nil
                        end
                    end)
                end
            end
        end,
    })

    -- The jump lands after the cmdline closes; read the cursor a tick later.
    vim.api.nvim_create_autocmd('CmdlineLeave', {
        group = group,
        pattern = { '/', '?' },
        callback = function()
            if vim.v.event.abort then
                return
            end
            local win = vim.api.nvim_get_current_win()
            if not M.is_active(win) then
                return
            end
            -- A successful search can wrap to the same position. Check for
            -- a new native error instead of comparing cursor positions.
            local previous_error = vim.v.errmsg
            vim.v.errmsg = ''
            resolving_search = true
            vim.schedule(function()
                resolving_search = false
                if vim.v.errmsg ~= '' then
                    return
                end
                vim.v.errmsg = previous_error
                if M.is_active(win) and vim.api.nvim_win_is_valid(win) then
                    resolve_match(win, vim.api.nvim_win_get_cursor(win))
                end
            end)
        end,
    })

    -- A split copies window options from the READ window; undo them in a new
    -- window that is not itself in READ mode.
    vim.api.nvim_create_autocmd('WinNew', {
        group = group,
        callback = function()
            local win = vim.api.nvim_get_current_win()
            if M.is_active(win) then
                return
            end
            local src = vim.fn.win_getid(vim.fn.winnr('#'))
            local st = win_state[src]
            if not st then
                return
            end
            vim.wo[win].cursorline = st.saved_cursorline
            vim.wo[win].relativenumber = st.saved_relativenumber
            vim.wo[win].scrolloff = st.saved_scrolloff
            vim.wo[win].concealcursor = st.saved_concealcursor or ''
        end,
    })

    vim.api.nvim_create_autocmd('WinClosed', {
        group = group,
        callback = function(args)
            local win = tonumber(args.match)
            local st = win_state[win]
            if st then
                release_buffer(win, st.buf)
            end
            -- The extmark is buffer-scoped; other windows on the buffer still show it.
            clear_search_highlight(win)
            win_state[win] = nil
            search_state[win] = nil
        end,
    })

    vim.api.nvim_create_autocmd({ 'BufDelete', 'BufWipeout' }, {
        group = group,
        callback = function(args)
            mapped_bufs[args.buf] = nil
            -- :bdelete keeps the buffer and its options; release restores it later.
            if args.event == 'BufWipeout' then
                locked_bufs[args.buf] = nil
            end
        end,
    })

    -- READ mode survives buffer switches: re-apply buffer-side state.
    vim.api.nvim_create_autocmd('BufWinEnter', {
        group = group,
        callback = function(args)
            local win = vim.api.nvim_get_current_win()
            if M.is_active(win) then
                -- Anchor/highlight belonged to the previous buffer.
                clear_search_highlight(win)
                search_state[win] = nil
                apply_buffer(win, args.buf)
                wrap_refresh(win)
            end
        end,
    })
end

return M
