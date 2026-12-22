-- Reopen the last closed window or tab with its layout (<leader>u).
-- Captured on WinClosed; a tab is snapshotted on its first WinClosed, since
-- winlayout() degrades as the burst proceeds. Reconciled in vim.schedule.

local api = vim.api

local M = {}

local MAX_DEPTH = 10
-- Larger bursts are programmatic teardown (%bwipeout!, tabonly!) and are dropped.
local BURST_LIMIT = 8

local stack = {}      -- oldest .. newest
local pending = {}    -- [tabpage handle] = snapshot taken at first WinClosed
local burst_base = nil -- #stack when the current burst began
local scheduled = false
local discarding = false -- closing a half-built restore; not a user close

-- Window-local options, which a split copies from the anchor instead of the closed window.
-- 'diff' and 'winfixbuf' are restored on their own; 'scroll' follows the height,
-- so a custom value goes on once the sizes settle (restore_scroll).
local WIN_OPTIONS = {}
for name, info in pairs(api.nvim_get_all_options_info()) do
    if info.scope == 'win' and not ({ diff = true, winfixbuf = true, scroll = true })[name] then
        WIN_OPTIONS[#WIN_OPTIONS + 1] = name
    end
end
-- The size locks go on after the sizes are restored.
local SIZE_LOCKS = { winfixheight = true, winfixwidth = true }

----------------------------------------------------------------------------------------------------
-- capture

local function is_floating(win)
    return api.nvim_win_get_config(win).relative ~= ''
end

local function skippable(win)
    if not api.nvim_win_is_valid(win) then return true end
    if is_floating(win) then return true end
    return vim.bo[api.nvim_win_get_buf(win)].buftype == 'terminal'
end

-- A shared buffer cannot supply the closed window's own manual folds on re-entry.
-- Extract only the fold commands from Neovim's view; the rest would change buffers
-- or overwrite unrelated window state. This preserves nested and open folds.
local function capture_manual_folds()
    local path = vim.fn.tempname()
    local viewoptions = vim.o.viewoptions
    vim.o.viewoptions = 'folds'
    local saved = pcall(vim.cmd.mkview, { bang = true, args = { path }, mods = { noautocmd = true } })
    vim.o.viewoptions = viewoptions
    local read, lines = pcall(vim.fn.readfile, path)
    vim.fn.delete(path)
    if not saved or not read then return nil end

    local folds = {}
    local in_folds = false
    for _, line in ipairs(lines) do
        if line == 'silent! normal! zE' then
            in_folds = true
        elseif in_folds then
            if line:match('^sil! %d+,%d+fold$') or line == 'let &fdl = &fdl'
                or line:match('^%d+$') or line:match('^sil! normal! z[oc]$') then
                folds[#folds + 1] = line
            else
                break
            end
        end
    end
    return in_folds and table.concat(folds, '\n') or nil
end

local function win_state(win)
    local buf = api.nvim_win_get_buf(win)
    local state = {
        win     = win,
        buf     = buf,
        name    = api.nvim_buf_get_name(buf),
        buftype = vim.bo[buf].buftype,
        cursor  = api.nvim_win_get_cursor(win),
        -- Cheaper than nvim_win_call(winsaveview).
        topline = vim.fn.line('w0', win),
        -- Virtual columns past the line end ('virtualedit') live only in coladd.
        coladd  = vim.fn.getcurpos(win)[4],
        width   = api.nvim_win_get_width(win),
        height  = api.nvim_win_get_height(win),
    }
    -- leftcol is 0 under 'wrap', and only 'smoothscroll' keeps a skipcol of its own;
    -- only those windows need the view call.
    if not vim.wo[win].wrap then
        state.leftcol = api.nvim_win_call(win, function() return vim.fn.winsaveview().leftcol end)
    elseif vim.wo[win].smoothscroll then
        state.skipcol = api.nvim_win_call(win, function() return vim.fn.winsaveview().skipcol end)
    end
    state.matches = vim.fn.getmatches(win)
    api.nvim_win_call(win, function()
        -- Window-local directory (:lcd) decides how relative paths resolve.
        state.lcd = vim.fn.haslocaldir() == 1 and vim.fn.getcwd() or nil
        state.altbuf = vim.fn.bufnr('#')
        -- Column j/k aim for. getcurpos(win) is stale if the API moved another window's cursor.
        state.curswant = vim.fn.winsaveview().curswant
        state.jumps, state.jumpidx = unpack(vim.fn.getjumplist())
        if vim.wo.foldmethod == 'manual' and state.buftype == '' and state.name ~= ''
            and #vim.fn.win_findbuf(buf) > 1 then
            state.manual_folds = capture_manual_folds()
        end
        state.arglist = vim.fn.arglistid()
        if state.arglist ~= 0 then
            state.args = vim.fn.argv()
            state.argidx = vim.fn.argidx()
        end
    end)
    state.diff = vim.wo[win].diff or nil
    state.winfixbuf = vim.wo[win].winfixbuf or nil
    state.options = {}
    for _, name in ipairs(WIN_OPTIONS) do
        state.options[name] = api.nvim_get_option_value(name, { win = win, scope = 'local' })
    end
    local scroll = vim.wo[win].scroll
    -- Half the height is the default, which Neovim sets on every height change.
    if scroll ~= math.max(math.floor(vim.fn.getwininfo(win)[1].height / 2), 1) then
        state.scroll = scroll
    end
    if state.buftype == 'quickfix' then
        local info = vim.fn.getloclist(win, { filewinid = 0 })
        -- filewinid ~= 0 marks a location list, owned by an origin window.
        if info.filewinid and info.filewinid ~= 0 then state.filewinid = info.filewinid end
    end
    return state
end

-- Filter leaves by `keep`, collapsing single-child containers. nil if none.
local function filter_tree(node, keep)
    if node[1] == 'leaf' then
        return keep(node[2]) and node or nil
    end
    local kids = {}
    for _, child in ipairs(node[2]) do
        local kept = filter_tree(child, keep)
        if kept then kids[#kids + 1] = kept end
    end
    if #kids == 0 then return nil end
    if #kids == 1 then return kids[1] end
    return { node[1], kids }
end

local function collect_leaves(node, acc)
    if node[1] == 'leaf' then
        acc[#acc + 1] = node[2]
    else
        for _, child in ipairs(node[2]) do collect_leaves(child, acc) end
    end
    return acc
end

local function snapshot(tab)
    local tree = vim.fn.winlayout(api.nvim_tabpage_get_number(tab))
    tree = filter_tree(tree, function(win) return not skippable(win) end)
    if not tree then return nil end
    local states = {}
    for _, win in ipairs(collect_leaves(tree, {})) do
        states[win] = win_state(win)
    end
    local nr = api.nvim_tabpage_get_number(tab)
    return {
        tree   = tree,
        states = states,
        index  = nr,
        cur    = api.nvim_tabpage_get_win(tab),
        -- Tab-local directory (:tcd); a window-local :lcd is kept per window.
        tcd    = vim.fn.haslocaldir(-1, nr) == 1 and vim.fn.getcwd(-1, nr) or nil,
    }
end

-- Strip quickfix/loclist windows from a tab snapshot; they'd come back stale.
local function without_lists(snap)
    local tree = filter_tree(snap.tree, function(win)
        local state = snap.states[win]
        return state ~= nil and state.buftype ~= 'quickfix'
    end)
    if not tree then return nil end

    local leaves = collect_leaves(tree, {})
    local states = {}
    for _, win in ipairs(leaves) do states[win] = snap.states[win] end
    return {
        tree   = tree,
        states = states,
        index  = snap.index,
        tcd    = snap.tcd,
        cur    = states[snap.cur] and snap.cur or leaves[1],
    }
end

-- `target`'s container: kind, index, siblings, and whether it's the root.
local function find_container(node, target, is_root)
    if node[1] == 'leaf' then return nil end
    local kids = node[2]
    for i, child in ipairs(kids) do
        if child[1] == 'leaf' and child[2] == target then
            return node[1], i, kids, is_root
        end
    end
    for _, child in ipairs(kids) do
        local kind, idx, siblings, root = find_container(child, target, false)
        if kind then return kind, idx, siblings, root end
    end
    return nil
end

-- Where to re-create `target` relative to whatever survives around it.
local function placement(tree, target)
    local kind, idx, siblings, is_root = find_container(tree, target, true)
    if not kind then return nil end

    -- Splitting a leaf sibling inserts into this container; splitting inside a
    -- container sibling would nest the window in it, so prefer a leaf neighbour.
    local prev_sib, next_sib = siblings[idx - 1], siblings[idx + 1]
    local sib_idx
    if prev_sib and prev_sib[1] == 'leaf' then
        sib_idx = idx - 1
    elseif next_sib and next_sib[1] == 'leaf' then
        sib_idx = idx + 1
    else
        sib_idx = prev_sib and idx - 1 or idx + 1
    end
    local sibling = siblings[sib_idx]
    if not sibling then return nil end

    local before = idx < sib_idx
    -- Anchor on the nearest sibling leaf so nested containers split on the right side.
    local leaves = collect_leaves(sibling, {})
    if not before then
        local reversed = {}
        for i = #leaves, 1, -1 do reversed[#reversed + 1] = leaves[i] end
        leaves = reversed
    end
    -- At either end of the root container the tab edge is the right place, unless a
    -- leaf neighbour already anchors the split.
    local spans_tab = is_root and sibling[1] ~= 'leaf' and (idx == 1 or idx == #siblings)
    return { dir = kind, before = before, root = spans_tab, anchors = leaves }
end

local function push(entry)
    if burst_base == nil then burst_base = #stack end
    stack[#stack + 1] = entry
end

local function truncate()
    while #stack > MAX_DEPTH do table.remove(stack, 1) end
end

-- Runs once per close burst, after every WinClosed/TabClosed has fired.
local function reconcile()
    scheduled = false
    local base = burst_base or #stack
    burst_base = nil

    local dead = {}
    local dead_count = 0
    for tab in pairs(pending) do
        if not api.nvim_tabpage_is_valid(tab) then
            dead[tab] = true
            dead_count = dead_count + 1
        end
    end

    -- A tab close is one WinClosed per window, not a runaway burst.
    local added = #stack - base
    local single_tab_close = dead_count == 1
    if single_tab_close then
        for i = base + 1, #stack do
            if not dead[stack[i].tab] then single_tab_close = false break end
        end
    end

    if added > BURST_LIMIT and not single_tab_close then
        for i = #stack, base + 1, -1 do table.remove(stack, i) end
        pending = {}
        return
    end

    for tab, snap in pairs(pending) do
        if dead[tab] then
            local kept = {}
            for _, entry in ipairs(stack) do
                if entry.tab ~= tab then kept[#kept + 1] = entry end
            end
            -- Only quickfix/loclist windows: nothing to restore.
            local restorable = without_lists(snap)
            if restorable then
                kept[#kept + 1] = { kind = 'tab', tab = tab, snap = restorable }
            end
            stack = kept
        end
    end

    pending = {}
    truncate()
end

local function on_win_closed(ev)
    -- Set by mksession files while rebuilding; not a user close.
    if vim.g.SessionLoad == 1 or discarding then return end

    local win = tonumber(ev.match)
    if not win or skippable(win) then return end

    local tab = api.nvim_win_get_tabpage(win)
    if not api.nvim_tabpage_is_valid(tab) then return end

    if pending[tab] == nil then
        pending[tab] = snapshot(tab) or false
    end
    local snap = pending[tab]
    if not snap then return end

    local state = snap.states[win] or win_state(win)
    -- The window's location lists are freed with it; keep a copy for the restore.
    if state.buftype ~= 'quickfix' then
        state.loclists = {}
        for nr = 1, vim.fn.getloclist(win, { nr = '$' }).nr do
            state.loclists[nr] = vim.fn.getloclist(win, { nr = nr, items = 0, title = 0, idx = 0 })
        end
        state.loclist_nr = vim.fn.getloclist(win, { nr = 0 }).nr
    end
    state.diff_peers = {}
    for w, st in pairs(snap.states) do
        if st.diff and w ~= win then state.diff_peers[#state.diff_peers + 1] = w end
    end
    push({
        kind  = 'win',
        tab   = tab,
        state = state,
        place = placement(snap.tree, win),
    })

    if not scheduled then
        scheduled = true
        vim.schedule(reconcile)
    end
end

----------------------------------------------------------------------------------------------------
-- restore

local function fill_buffer(win, state)
    if state.buf and api.nvim_buf_is_valid(state.buf) then
        if pcall(api.nvim_win_set_buf, win, state.buf) then return true end
    end
    -- Buffer gone (:bd): fall back to the path for real files.
    if state.buftype == '' and state.name ~= '' and vim.fn.filereadable(state.name) == 1 then
        local ok = pcall(api.nvim_win_call, win, function()
            vim.cmd('edit ' .. vim.fn.fnameescape(state.name))
        end)
        if ok then return true end
    end
    return false
end

-- True when `win` has a neighbour on that axis.
local function has_neighbour(win, a, b)
    local ok, res = pcall(api.nvim_win_call, win, function()
        local self = vim.fn.winnr()
        return vim.fn.winnr(a) ~= self or vim.fn.winnr(b) ~= self
    end)
    return ok and res
end

local function restore_args(state)
    if state.arglist == 0 then
        if vim.fn.arglistid() ~= 0 then vim.cmd.argglobal() end
        return
    end
    -- Keep a shared local list if the split already inherited it at this index.
    if vim.fn.arglistid() == state.arglist and vim.fn.argidx() == state.argidx then return end
    vim.cmd.arglocal()
    if vim.fn.argc() > 0 then vim.cmd('%argdelete') end
    if #state.args == 0 then return end

    -- Prepending shifts the index without editing the selected argument.
    local args = vim.tbl_map(vim.fn.fnameescape, state.args)
    vim.cmd.argadd({ range = { 0 }, args = vim.list_slice(args, state.argidx + 1) })
    if state.argidx > 0 then
        vim.cmd.argadd({ range = { 0 }, args = vim.list_slice(args, 1, state.argidx) })
    end
end

-- A split copies the anchor's jumplist; rebuild the closed window's own with m'.
-- Only loaded buffers are revisited, silently and keeping '#'; leaving the restored
-- buffer must not unload or wipe it.
local function restore_jumps(state)
    local cur = api.nvim_get_current_buf()
    local cursor = api.nvim_win_get_cursor(0)
    local can_leave = vim.bo[cur].buftype == '' and vim.bo[cur].bufhidden == ''
    local function enter(buf)
        if api.nvim_get_current_buf() ~= buf then
            vim.cmd('noautocmd keepjumps keepalt hide buffer ' .. buf)
        end
    end
    vim.cmd('clearjumps')
    local count, pos = 0, nil
    for i, jump in ipairs(state.jumps) do
        local buf = jump.bufnr
        if buf == cur or (can_leave and api.nvim_buf_is_loaded(buf) and vim.bo[buf].bufhidden == '') then
            enter(buf)
            if pcall(api.nvim_win_set_cursor, 0, { jump.lnum, jump.col }) then
                vim.cmd("normal! m'")
                count = count + 1
                if i == state.jumpidx + 1 then pos = count end
            end
        end
    end
    if pos and pos < count then
        -- Back inside the list (after <C-o>). The cursor is on the last entry, which
        -- <C-o> (\15) re-records before stepping back, so the list itself is unchanged.
        vim.cmd('noautocmd normal! ' .. (count - pos) .. '\15')
    end
    enter(cur)
    api.nvim_win_set_cursor(0, cursor)
end

local function apply_view(win, state)
    api.nvim_win_call(win, function()
        if state.lcd and vim.fn.isdirectory(state.lcd) == 1 then
            pcall(vim.cmd, 'lcd ' .. vim.fn.fnameescape(state.lcd))
        elseif vim.fn.haslocaldir() == 1 then
            -- Clear the anchor's inherited :lcd at the existing wider scope.
            local cmd = vim.fn.haslocaldir(-1) == 1 and 'tcd ' or 'cd '
            pcall(vim.cmd, cmd .. vim.fn.fnameescape(vim.fn.getcwd(-1)))
        end
        pcall(restore_args, state)
        pcall(restore_jumps, state)
        if api.nvim_buf_is_valid(state.altbuf) then
            vim.fn.setreg('#', state.altbuf)
        end
        pcall(vim.fn.setmatches, state.matches)
    end)
    -- After restore_jumps: entering a buffer loads that buffer's last options for the window.
    local function set_options(locks)
        for name, value in pairs(state.options) do
            if (SIZE_LOCKS[name] or false) == locks
                and api.nvim_get_option_value(name, { win = win, scope = 'local' }) ~= value then
                pcall(api.nvim_set_option_value, name, value, { win = win, scope = 'local' })
            end
        end
    end
    set_options(false)
    if state.manual_folds then
        api.nvim_win_call(win, function()
            vim.wo.foldenable = true
            vim.cmd('silent! normal! zE')
            pcall(api.nvim_exec2, state.manual_folds, {})
            vim.wo.foldenable = state.options.foldenable
        end)
    end
    -- Without a neighbour, leftover rows would go into cmdheight.
    if has_neighbour(win, 'h', 'l') then
        pcall(api.nvim_win_set_width, win, state.width)
    end
    if has_neighbour(win, 'j', 'k') then
        pcall(api.nvim_win_set_height, win, state.height)
    end
    local lines = api.nvim_buf_line_count(api.nvim_win_get_buf(win))
    local row = math.min(state.cursor[1], math.max(lines, 1))
    pcall(api.nvim_win_set_cursor, win, { row, state.cursor[2] })
    pcall(api.nvim_win_call, win, function()
        vim.fn.winrestview { topline = state.topline, lnum = row, col = state.cursor[2],
            coladd = state.coladd, curswant = state.curswant, leftcol = state.leftcol, skipcol = state.skipcol }
    end)
    set_options(true)
    -- A split never inherits 'winfixbuf'; set it last so restore_jumps can switch buffers.
    if state.winfixbuf then
        api.nvim_set_option_value('winfixbuf', true, { win = win, scope = 'local' })
    end
end

-- Any height change resets 'scroll', so call this after every window has its size.
local function restore_scroll(win, state)
    if state.scroll then
        -- E49 when the restored window is shorter than the value: keep the default.
        pcall(api.nvim_set_option_value, 'scroll', state.scroll, { win = win, scope = 'local' })
    end
end

-- A restored loclist loses filewinid (used by grep.lua); :lopen from the origin rebuilds it.
local function restore_loclist(state, prev)
    if not api.nvim_win_is_valid(state.filewinid) then return false end
    api.nvim_set_current_win(state.filewinid)
    local ok, err = pcall(vim.cmd, 'lopen')
    if not ok then
        if api.nvim_win_is_valid(prev) then api.nvim_set_current_win(prev) end
        -- E36: Not enough room. Keep the record so a retry after resizing works.
        if tostring(err):find('E36') then return false, 'no_room' end
        return false
    end
    local win = api.nvim_get_current_win()
    apply_view(win, state)
    restore_scroll(win, state)
    return true
end

-- A split inherits the origin's location lists; give `win` its own (or none).
local function restore_own_loclists(win, state)
    vim.fn.setloclist(win, {}, 'f')
    if not state.loclists then return end
    -- The inherited 'lhistory' may be too small. Raise the window's global value too:
    -- Neovim crashes on :new from a window holding more lists than that.
    if state.options.lhistory and #state.loclists > vim.wo[win].lhistory then
        vim.wo[win].lhistory = state.options.lhistory
    end
    for _, list in ipairs(state.loclists) do
        vim.fn.setloclist(win, {}, ' ', { items = list.items, title = list.title })
        vim.fn.setloclist(win, {}, 'a', { idx = list.idx })
    end
    if state.loclist_nr < #state.loclists then
        api.nvim_win_call(win, function() vim.cmd('silent ' .. state.loclist_nr .. 'lhistory') end)
    end
end

local function diffthis(win)
    if api.nvim_win_is_valid(win) then
        pcall(api.nvim_win_call, win, function() vim.cmd('diffthis') end)
    end
end

local function pick_anchor(place, tab)
    if place then
        for _, win in ipairs(place.anchors) do
            if api.nvim_win_is_valid(win) and api.nvim_win_get_tabpage(win) == tab then
                return win
            end
        end
    end
    local cur = api.nvim_tabpage_get_win(tab)
    return api.nvim_win_is_valid(cur) and cur or nil
end

local function restore_win(entry)
    -- No original tab, no layout to restore into.
    if not api.nvim_tabpage_is_valid(entry.tab) then return false end
    local prev = api.nvim_get_current_win()
    api.nvim_set_current_tabpage(entry.tab)

    local state = entry.state
    if state.buftype == 'quickfix' and state.filewinid then
        return restore_loclist(state, prev)
    end

    local anchor = pick_anchor(entry.place, entry.tab)
    if not anchor then return false end

    local place = entry.place
    local split = (place and place.dir == 'col') and 'split' or 'vsplit'
    local modifier
    if place and place.root then
        -- The sibling spans the rest of the tab: split against the tab edge.
        modifier = place.before and 'topleft' or 'botright'
    else
        modifier = (place and place.before) and 'aboveleft' or 'belowright'
    end

    api.nvim_set_current_win(anchor)
    local ok, err = pcall(vim.cmd, modifier .. ' ' .. split)
    if not ok and tostring(err):find('E36') then
        -- With 'noequalalways' a shrunken anchor stays small after the screen grows:
        -- borrow room from its neighbours for the closed window and retry.
        local sizes = vim.fn.winrestcmd()
        if split == 'split' then
            pcall(api.nvim_win_set_height, anchor, api.nvim_win_get_height(anchor) + state.height + 1)
        else
            pcall(api.nvim_win_set_width, anchor, api.nvim_win_get_width(anchor) + state.width + 1)
        end
        ok, err = pcall(vim.cmd, modifier .. ' ' .. split)
        if not ok then vim.cmd(sizes) end
    end
    if not ok then
        -- E36: Not enough room. Leave the user where they were and keep the record.
        if tostring(err):find('E36') then
            if api.nvim_win_is_valid(prev) then api.nvim_set_current_win(prev) end
            return false, 'no_room'
        end
        return false
    end

    local win = api.nvim_get_current_win()
    if not fill_buffer(win, state) then
        pcall(vim.cmd, 'close')
        return false
    end
    restore_own_loclists(win, state)
    if state.diff then
        -- Closing one side switched diff off in the survivors too.
        for _, peer in ipairs(state.diff_peers or {}) do diffthis(peer) end
        diffthis(win)
    end
    apply_view(win, state)
    api.nvim_set_current_win(win)
    restore_scroll(win, state)
    return true
end

-- Rebuild a layout tree under `win`, mapping original winids to the new windows.
local function build(node, win, mapping)
    if node[1] == 'leaf' then
        mapping[node[2]] = win
        return
    end
    local kids = node[2]
    local split = (node[1] == 'row') and 'vsplit' or 'split'
    local wins = { win }
    api.nvim_set_current_win(win)
    for i = 2, #kids do
        vim.cmd('belowright ' .. split)
        wins[i] = api.nvim_get_current_win()
    end
    for i, child in ipairs(kids) do build(child, wins[i], mapping) end
end

local function restore_tab(entry)
    local snap = entry.snap
    local prev = api.nvim_get_current_tabpage()
    vim.cmd('$tabnew')
    local tab = api.nvim_get_current_tabpage()

    local target = math.max(1, math.min(snap.index, vim.fn.tabpagenr('$')))
    pcall(vim.cmd, 'tabmove ' .. (target - 1))

    if snap.tcd and vim.fn.isdirectory(snap.tcd) == 1 then
        pcall(vim.cmd, 'tcd ' .. vim.fn.fnameescape(snap.tcd))
    end

    local mapping = {}
    local ok, err = pcall(build, snap.tree, api.nvim_get_current_win(), mapping)
    if not ok then
        -- Undo the half-built tab so the user is left where they were.
        local scratch = api.nvim_get_current_buf()
        discarding = true
        pcall(vim.cmd, 'tabclose! ' .. api.nvim_tabpage_get_number(tab))
        discarding = false
        if api.nvim_tabpage_is_valid(prev) then api.nvim_set_current_tabpage(prev) end
        if api.nvim_buf_is_valid(scratch) and vim.fn.bufwinid(scratch) == -1 then
            pcall(api.nvim_buf_delete, scratch, {})
        end
        -- E36: Not enough room. Keep the record so a retry after resizing works.
        if tostring(err):find('E36') then return false, 'no_room' end
        return false
    end

    local restored = 0
    for old, win in pairs(mapping) do
        local state = snap.states[old]
        if state and fill_buffer(win, state) then
            restored = restored + 1
            restore_own_loclists(win, state)
        end
    end
    for old, win in pairs(mapping) do
        local state = snap.states[old]
        if state and state.diff then diffthis(win) end
    end
    if restored == 0 then
        pcall(vim.cmd, 'tabclose')
        return false
    end

    -- Sizes settle only once every window exists.
    for old, win in pairs(mapping) do
        local state = snap.states[old]
        if state then apply_view(win, state) end
    end

    local focus = mapping[snap.cur]
    if focus and api.nvim_win_is_valid(focus) then api.nvim_set_current_win(focus) end
    if api.nvim_tabpage_is_valid(tab) then api.nvim_set_current_tabpage(tab) end
    for old, win in pairs(mapping) do
        local state = snap.states[old]
        if state then restore_scroll(win, state) end
    end
    return true
end

function M.restore()
    while #stack > 0 do
        local entry = table.remove(stack)
        local ok, done, why = pcall(entry.kind == 'tab' and restore_tab or restore_win, entry)
        if ok and done then return true end
        if ok and why == 'no_room' then
            stack[#stack + 1] = entry
            vim.notify(('Not enough room to reopen the closed %s; enlarge the screen and retry')
                :format(entry.kind == 'tab' and 'tab' or 'window'), vim.log.levels.WARN)
            return false
        end
    end
    vim.notify('No recently closed window or tab', vim.log.levels.INFO)
    return false
end

----------------------------------------------------------------------------------------------------

function M.depth()
    return #stack
end

function M.peek()
    return stack[#stack]
end

function M.clear()
    stack, pending, burst_base = {}, {}, nil
end

function M.setup()
    local group = api.nvim_create_augroup('reopen', { clear = true })
    api.nvim_create_autocmd('WinClosed', { group = group, callback = on_win_closed })
    api.nvim_create_user_command('Reopen', function() M.restore() end,
        { desc = 'Reopen the most recently closed window or tab' })
end

return M
