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

-- Delimiter of the last typed / or ? search; the history entry omits it.
local last_search_delim = nil

-- Index just past the ']' closing a '[' collection that starts at s[i], or nil.
local function skip_collection(s, i)
    local j = i + 1
    if s:sub(j, j) == '^' then j = j + 1 end
    if s:sub(j, j) == ']' or s:sub(j, j) == '-' then j = j + 1 end
    while j <= #s do
        local c = s:sub(j, j)
        if c == ']' then
            return j + 1
        elseif c == '\\' then
            j = j + 2
        elseif c == '[' and s:sub(j + 1, j + 1) == ':' then
            local close = s:find(':]', j + 2, true)
            j = close and close + 2 or j + 1
        else
            j = j + 1
        end
    end
    return nil
end

-- Offset of the last search, parsed from its history entry the way Vim's
-- do_search() does: {kind = 'line'|'end'|'start', off = n}. With ';' the last
-- search command's offset is the one n/N reuse.
local function last_search_offset()
    local s = vim.fn.histget('/', -1)
    local delim = last_search_delim or (vim.v.searchforward == 1 and '/' or '?')
    local i = 1
    while true do
        while i <= #s and s:sub(i, i) ~= delim do
            local c = s:sub(i, i)
            if c == '\\' then
                i = i + 2
            elseif c == '[' then
                i = skip_collection(s, i) or i + 1
            else
                i = i + 1
            end
        end
        if i > #s then
            return { kind = 'start', off = 0 }
        end
        i = i + 1
        local res = { kind = 'start', off = 0 }
        local c = s:sub(i, i)
        if c:match('[%d+-]') then
            res.kind = 'line'
        elseif c == 'e' or c == 's' or c == 'b' then
            res.kind = c == 'e' and 'end' or 'start'
            i = i + 1
        end
        local num = s:match('^[+-]?%d+', i)
        if num then
            res.off = tonumber(num)
            i = i + #num
        elseif s:sub(i, i) == '+' or s:sub(i, i) == '-' then
            res.off = s:sub(i, i) == '-' and -1 or 1
            i = i + 1
        end
        local nxt = s:sub(i + 1, i + 1)
        if s:sub(i, i) ~= ';' or (nxt ~= '/' and nxt ~= '?') then
            return res
        end
        delim = nxt
        i = i + 2
    end
end

-- A line offset lands at column 0, so the landing line can't tell which match
-- on the matched line was used, nor (clamped at the buffer edge) which line.
-- Replay the search from where it started (`search` = {from, backward, count})
-- and keep the match only if its offset line is where the search landed.
local function replay_line_search(win, pattern, search, off, lnum)
    local p = vim.api.nvim_win_call(win, function()
        local view = vim.fn.winsaveview()
        vim.api.nvim_win_set_cursor(win, search.from)
        local found
        for _ = 1, search.count do
            local ok, sp = pcall(vim.fn.searchpos, pattern, search.backward and 'b' or '')
            found = ok and sp[1] > 0 and sp or nil
            if not found then break end
        end
        vim.fn.winrestview(view)
        return found
    end)
    local last = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(win))
    if not p or math.min(math.max(p[1] + off, 1), last) ~= lnum then
        return nil
    end
    local buf = vim.api.nvim_win_get_buf(win)
    local ok, ms = pcall(vim.fn.matchbufline, buf, pattern, p[1], p[1])
    for _, m in ipairs(ok and ms or {}) do
        if m.byteidx == p[2] - 1 then
            return { p[1] - 1, m.byteidx, m.byteidx + #m.text }
        end
    end
    return nil
end

-- 0-based end-exclusive {line, start, end} of the match that a search landing
-- at `pos` {line, col0} came from, undoing the search offset (/e, /s+1, /b-1,
-- line offsets). Falls back to the first match at or after `pos`.
local function find_match(win, pos, pattern, search)
    local buf = vim.api.nvim_win_get_buf(win)
    local off = last_search_offset()
    local lnum, col = pos[1], pos[2]
    local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1]
    if not line then
        return nil
    end
    local target -- byte col the matched start (or last char) should sit at
    local end_from, end_to -- match ends in [from, to) have their last char at `target`
    if off.kind == 'line' then
        local m = search and replay_line_search(win, pattern, search, off.off, lnum)
        if m then
            return m
        end
        local mline = lnum - off.off
        local ok, ms = pcall(vim.fn.matchbufline, buf, pattern, mline, mline)
        if ok and ms[1] then
            return { mline - 1, ms[1].byteidx, ms[1].byteidx + #ms[1].text }
        end
    elseif off.off ~= 0 or off.kind == 'end' then
        local ci = vim.fn.charidx(line, col) - off.off
        if ci >= 0 and ci < vim.fn.strchars(line) then
            target = vim.fn.byteidx(line, ci)
            end_from, end_to = vim.fn.byteidx(line, ci + 1), vim.fn.byteidx(line, ci + 2)
        end
    end
    if target then
        local ok, ms = pcall(vim.fn.matchbufline, buf, pattern, lnum, lnum)
        local within
        for _, m in ipairs(ok and ms or {}) do
            local s, e = m.byteidx, m.byteidx + #m.text
            local hit = s == target
            if off.kind == 'end' and e > s then
                -- No charidx() per match: each call rescans the whole line.
                hit = end_from ~= -1 and e >= end_from and (end_to == -1 or e < end_to)
            end
            if hit then
                return { lnum - 1, s, e }
            end
            if not within and s <= target and target < e then
                within = { lnum - 1, s, e }
            end
        end
        if within then
            return within
        end
        col = target
    end
    -- matchstrpos gives 0-based end-exclusive cols, usable for extmarks.
    local ok, m = pcall(vim.fn.matchstrpos, line, pattern, col)
    if ok and m[2] ~= -1 then
        return { lnum - 1, m[2], m[3] }
    end
    return nil
end

-- Shared endpoint for /, n, N at `pos` {line, col0}: store the match as the n/N
-- anchor, clamp the cursor column to 0, then center and highlight the match.
-- `search` {from, backward, count} describes the search that landed there.
local function resolve_match(win, pos, search)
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
        local m = find_match(win, pos, pattern, search)
        if m then
            local hl_id = vim.api.nvim_buf_set_extmark(buf, search_ns, m[1], m[2], {
                end_col = m[3],
                hl_group = 'IncSearch',
            })
            search_state[win].hl_id = hl_id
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
            -- A non-expr callback already did its motion (e.g. rendermark's
            -- markdown image-scroll j/k); feeding the key again moves twice.
            if prev.expr ~= 1 then
                return
            end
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
            local search = {
                from = vim.api.nvim_win_get_cursor(win),
                backward = (vim.v.searchforward == 1) == (cmd == 'N'),
                count = vim.v.count1,
            }
            -- 'lazyredraw' drops the native "/pat [i/n]" echo of n/N run from a mapping.
            local lazyredraw = vim.o.lazyredraw
            vim.o.lazyredraw = false
            local ok, err = pcall(vim.cmd, 'normal! ' .. vim.v.count1 .. cmd)
            vim.o.lazyredraw = lazyredraw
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
                    resolve_match(win, pos, search)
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

    -- Where a typed search starts, before 'incsearch' moves the cursor.
    local typed_search = nil
    vim.api.nvim_create_autocmd('CmdlineEnter', {
        group = group,
        pattern = { '/', '\\?' }, -- a bare '?' is a glob that also matches ':'
        callback = function()
            typed_search = { from = vim.api.nvim_win_get_cursor(0), count = vim.v.count1 }
        end,
    })

    -- The jump lands after the cmdline closes; read the cursor a tick later.
    vim.api.nvim_create_autocmd('CmdlineLeave', {
        group = group,
        pattern = { '/', '\\?' },
        callback = function()
            if vim.v.event.abort then
                return
            end
            last_search_delim = vim.v.event.cmdtype
            local search = typed_search
            if search then
                search.backward = last_search_delim == '?'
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
                    resolve_match(win, vim.api.nvim_win_get_cursor(win), search)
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
