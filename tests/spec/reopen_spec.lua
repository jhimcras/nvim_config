local reopen

-- Capture defers reconciliation to vim.schedule, so tests must let the event
-- loop turn before inspecting the stack.
local function flush()
    vim.wait(50, function() return false end)
end

local function fresh_file(name)
    local path = vim.fn.tempname() .. '_' .. name
    vim.fn.writefile({ 'alpha', 'bravo', 'charlie', 'delta', 'echo' }, path)
    return path
end

describe('reopen', function()
    before_each(function()
        pcall(vim.api.nvim_del_augroup_by_name, 'reopen')
        package.loaded['nvim_config.reopen'] = nil
        reopen = require('nvim_config.reopen')
        vim.cmd('silent! tabonly!')
        vim.cmd('silent! only!')
        vim.cmd('enew!')
        reopen.setup()
        flush()
        reopen.clear()
    end)

    after_each(function()
        vim.cmd('silent! tabonly!')
        vim.cmd('silent! only!')
        flush()
    end)

    it('restores a vertical split to its original side and buffer', function()
        local path = fresh_file('vsplit.txt')
        vim.cmd('vsplit ' .. vim.fn.fnameescape(path))
        local restored_name = vim.api.nvim_buf_get_name(0)
        assert.are.equal(2, #vim.api.nvim_tabpage_list_wins(0))
        local left = vim.api.nvim_tabpage_list_wins(0)[1]
        local was_leftmost = vim.api.nvim_get_current_win() == left

        vim.cmd('close')
        flush()
        assert.are.equal(1, #vim.api.nvim_tabpage_list_wins(0))
        assert.are.equal(1, reopen.depth())

        assert.is_true(reopen.restore())
        assert.are.equal(2, #vim.api.nvim_tabpage_list_wins(0))
        assert.are.equal(restored_name, vim.api.nvim_buf_get_name(0))

        local now_leftmost = vim.api.nvim_get_current_win() == vim.api.nvim_tabpage_list_wins(0)[1]
        assert.are.equal(was_leftmost, now_leftmost)
    end)

    it('restores a horizontal split above/below as it was', function()
        local path = fresh_file('split.txt')
        vim.cmd('split ' .. vim.fn.fnameescape(path))
        local layout_before = vim.fn.winlayout()
        assert.are.equal('col', layout_before[1])

        vim.cmd('close')
        flush()
        assert.is_true(reopen.restore())

        local layout_after = vim.fn.winlayout()
        assert.are.equal('col', layout_after[1])
        assert.are.equal(2, #layout_after[2])
    end)

    it('puts a middle window back between its neighbours, not at the edge', function()
        local equalalways = vim.o.equalalways
        vim.o.equalalways = false

        local left, mid, right = fresh_file('L.txt'), fresh_file('M.txt'), fresh_file('R.txt')
        vim.cmd('edit ' .. vim.fn.fnameescape(left))
        vim.cmd('rightbelow vsplit ' .. vim.fn.fnameescape(mid))
        vim.cmd('rightbelow vsplit ' .. vim.fn.fnameescape(right))
        vim.cmd('wincmd =')

        local layout = vim.fn.winlayout()
        assert.are.equal('row', layout[1])
        assert.are.equal(3, #layout[2])
        local middle = layout[2][2][2]
        local width = vim.api.nvim_win_get_width(middle)
        vim.api.nvim_set_current_win(middle)

        vim.cmd('close')
        flush()
        assert.is_true(reopen.restore())

        local names = {}
        local widths = {}
        for _, child in ipairs(vim.fn.winlayout()[2]) do
            local win = child[2]
            names[#names + 1] = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)), ':t')
            widths[#widths + 1] = vim.api.nvim_win_get_width(win)
        end
        assert.are.same(
            { vim.fn.fnamemodify(left, ':t'), vim.fn.fnamemodify(mid, ':t'), vim.fn.fnamemodify(right, ':t') },
            names)
        -- The far-edge split used to squeeze a neighbour down to a single column.
        assert.is_true(math.abs(widths[2] - width) <= 2)
        for _, w in ipairs(widths) do assert.is_true(w > 2) end

        vim.o.equalalways = equalalways
    end)

    it('restores the cursor position of the closed window', function()
        local path = fresh_file('cursor.txt')
        vim.cmd('vsplit ' .. vim.fn.fnameescape(path))
        vim.api.nvim_win_set_cursor(0, { 4, 2 })

        vim.cmd('close')
        flush()
        assert.is_true(reopen.restore())

        local cur = vim.api.nvim_win_get_cursor(0)
        assert.are.equal(4, cur[1])
        assert.are.equal(2, cur[2])
    end)

    it('restores the preferred column of every window in a closed tab', function()
        local path = vim.fn.tempname() .. '_curswant.txt'
        local line = string.rep('x', 36)
        vim.fn.writefile({ line, 'x', line }, path)
        vim.cmd('tabnew ' .. vim.fn.fnameescape(path))
        vim.cmd('normal! gg20|j')
        vim.cmd('rightbelow vsplit')
        local right = vim.api.nvim_get_current_win()
        vim.cmd('wincmd h')
        -- Moved from outside, so its preferred column is not recomputed yet.
        vim.api.nvim_win_set_cursor(right, { 1, 33 })

        vim.cmd('tabclose')
        flush()
        assert.is_true(reopen.restore())

        vim.cmd('normal! j')
        assert.are.same({ 3, 20 }, { vim.fn.line('.'), vim.fn.col('.') })
        vim.cmd('wincmd l')
        vim.cmd('normal! jj')
        assert.are.same({ 3, 34 }, { vim.fn.line('.'), vim.fn.col('.') })
    end)

    it('restores the width of a resized window', function()
        local path = fresh_file('size.txt')
        vim.cmd('vsplit ' .. vim.fn.fnameescape(path))
        vim.api.nvim_win_set_width(0, 30)
        local width = vim.api.nvim_win_get_width(0)

        vim.cmd('close')
        flush()
        assert.is_true(reopen.restore())

        assert.is_true(math.abs(vim.api.nvim_win_get_width(0) - width) <= 2)
    end)

    it('collapses a multi-window tab close into a single tab entry', function()
        vim.cmd('tabnew ' .. vim.fn.fnameescape(fresh_file('tab_a.txt')))
        vim.cmd('vsplit ' .. vim.fn.fnameescape(fresh_file('tab_b.txt')))
        vim.cmd('split ' .. vim.fn.fnameescape(fresh_file('tab_c.txt')))
        assert.are.equal(3, #vim.api.nvim_tabpage_list_wins(0))
        local tabs_before = #vim.api.nvim_list_tabpages()

        vim.cmd('tabclose')
        flush()

        assert.are.equal(1, reopen.depth())
        assert.are.equal('tab', reopen.peek().kind)

        assert.is_true(reopen.restore())
        assert.are.equal(tabs_before, #vim.api.nvim_list_tabpages())
        assert.are.equal(3, #vim.api.nvim_tabpage_list_wins(0))
    end)

    it('omits quickfix and location lists when restoring a closed tab', function()
        local path = fresh_file('tab_lists.txt')
        vim.cmd('tabnew ' .. vim.fn.fnameescape(path))
        vim.fn.setloclist(vim.api.nvim_get_current_win(), { { filename = path, lnum = 1, text = 'loc' } })
        vim.cmd('lopen')
        vim.fn.setqflist({ { filename = path, lnum = 1, text = 'qf' } })
        vim.cmd('copen')
        assert.are.equal(3, #vim.api.nvim_tabpage_list_wins(0))

        vim.cmd('tabclose')
        flush()
        assert.are.equal('tab', reopen.peek().kind)
        assert.is_true(reopen.restore())

        -- Only the file window comes back; the two list windows are dropped.
        local wins = vim.api.nvim_tabpage_list_wins(0)
        assert.are.equal(1, #wins)
        for _, win in ipairs(wins) do
            assert.are_not.equal('quickfix', vim.bo[vim.api.nvim_win_get_buf(win)].buftype)
        end
        assert.are.equal(path, vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(wins[1])))
    end)

    it('leaves cmdheight alone when a dropped quickfix leaves one window', function()
        vim.o.cmdheight = 1
        local path = fresh_file('cmdheight.txt')
        vim.cmd('tabnew ' .. vim.fn.fnameescape(path))
        vim.fn.setqflist({ { filename = path, lnum = 1, text = 'qf' } })
        vim.cmd('botright copen')
        assert.are.equal(2, #vim.api.nvim_tabpage_list_wins(0))

        vim.cmd('tabclose')
        flush()
        assert.is_true(reopen.restore())

        -- The quickfix window is gone, so the survivor must keep the full height
        -- rather than handing its rows to the command line.
        assert.are.equal(1, #vim.api.nvim_tabpage_list_wins(0))
        assert.are.equal(1, vim.o.cmdheight)
    end)

    it('leaves cmdheight alone restoring a tab that held a single window', function()
        vim.o.cmdheight = 1
        vim.cmd('tabnew ' .. vim.fn.fnameescape(fresh_file('solo.txt')))
        assert.are.equal(1, #vim.api.nvim_tabpage_list_wins(0))

        vim.cmd('tabclose')
        flush()
        assert.is_true(reopen.restore())

        assert.are.equal(1, vim.o.cmdheight)
    end)

    it('records nothing for a tab holding only list windows', function()
        local path = fresh_file('only_lists.txt')
        vim.fn.setqflist({ { filename = path, lnum = 1, text = 'qf' } })
        vim.cmd('tabnew')
        vim.cmd('copen')
        vim.cmd('only')
        assert.are.equal('quickfix', vim.bo.buftype)
        flush()
        reopen.clear()

        vim.cmd('tabclose')
        flush()

        assert.are.equal(0, reopen.depth())
    end)

    it('still restores a lone quickfix window closed on its own', function()
        local path = fresh_file('lone_qf.txt')
        vim.cmd('edit ' .. vim.fn.fnameescape(path))
        vim.fn.setqflist({ { filename = path, lnum = 1, text = 'qf' } })
        vim.cmd('copen')

        vim.cmd('cclose')
        flush()
        assert.is_true(reopen.restore())

        assert.are.equal('quickfix', vim.bo[vim.api.nvim_win_get_buf(0)].buftype)
    end)

    it('ignores terminal windows', function()
        vim.cmd('vsplit')
        vim.cmd('terminal')
        flush()
        reopen.clear()

        vim.cmd('close!')
        flush()

        assert.are.equal(0, reopen.depth())
    end)

    it('restores a quickfix window with its list intact', function()
        local path = fresh_file('qf.txt')
        vim.fn.setqflist({ { filename = path, lnum = 2, text = 'hit one' } })
        vim.cmd('copen')
        assert.are.equal('quickfix', vim.bo.buftype)

        vim.cmd('cclose')
        flush()
        assert.is_true(reopen.restore())

        assert.are.equal('quickfix', vim.bo[vim.api.nvim_win_get_buf(0)].buftype)
        assert.are.equal(1, vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(0)))
    end)

    it('restores a location list still bound to its origin window', function()
        local path = fresh_file('loc.txt')
        vim.cmd('edit ' .. vim.fn.fnameescape(path))
        local origin = vim.api.nvim_get_current_win()
        vim.fn.setloclist(origin, { { filename = path, lnum = 3, text = 'loc hit' } })
        vim.cmd('lopen')

        vim.cmd('lclose')
        flush()
        assert.is_true(reopen.restore())

        local info = vim.fn.getloclist(vim.api.nvim_get_current_win(), { filewinid = 0, size = 0 })
        assert.are.equal(origin, info.filewinid)
        assert.are.equal(1, info.size)
    end)

    it('restores a custom scroll option in every window of a closed tab', function()
        vim.cmd('tabnew ' .. vim.fn.fnameescape(fresh_file('scroll.txt')))
        vim.cmd('belowright split')
        vim.cmd('belowright split')
        vim.cmd('1resize 4')
        vim.cmd('3resize 6')
        local expected = { 1, 3, 2 }
        for nr, scroll in ipairs(expected) do
            vim.wo[vim.fn.win_getid(nr)].scroll = scroll
        end

        vim.cmd('tabclose')
        flush()
        assert.is_true(reopen.restore())
        local actual = {}
        for nr = 1, 3 do actual[nr] = vim.wo[vim.fn.win_getid(nr)].scroll end
        assert.are.same(expected, actual)
    end)

    it('leaves a default scroll option to follow the restored height', function()
        vim.cmd('belowright split ' .. vim.fn.fnameescape(fresh_file('scroll.txt')))
        vim.cmd('close')
        flush()
        assert.is_nil(reopen.peek().state.scroll)
    end)

    it('keeps the default scroll option when the custom one exceeds the restored height', function()
        vim.cmd('belowright split ' .. vim.fn.fnameescape(fresh_file('scroll.txt')))
        vim.wo.scroll = vim.api.nvim_win_get_height(0)
        vim.cmd('close')
        flush()
        reopen.peek().state.height = 4

        assert.is_true(reopen.restore())
        assert.are.equal(4, vim.api.nvim_win_get_height(0))
        assert.are.equal(2, vim.wo.scroll)
    end)

    it('restores the horizontal scroll of a nowrap window', function()
        local path = vim.fn.tempname() .. '_long.txt'
        vim.fn.writefile({ string.rep('x', 500) }, path)
        vim.cmd('edit ' .. vim.fn.fnameescape(path))
        vim.cmd('setlocal nowrap')
        vim.cmd('vsplit')
        vim.cmd('normal! 100l30zl')
        local before = vim.fn.winsaveview()
        assert.is_true(before.leftcol > 0)

        vim.cmd('close')
        flush()
        assert.is_true(reopen.restore())
        local after = vim.fn.winsaveview()
        assert.are.equal(before.leftcol, after.leftcol)
        assert.are.equal(before.col, after.col)
    end)

    it('restores the closed window\'s own location list', function()
        local a, b = fresh_file('a.txt'), fresh_file('b.txt')
        vim.cmd('edit ' .. vim.fn.fnameescape(a))
        vim.fn.setloclist(0, { { filename = a, lnum = 2, text = 'a target' } })
        vim.cmd('vsplit ' .. vim.fn.fnameescape(b))
        vim.fn.setloclist(0, { { filename = b, lnum = 3, text = 'b target' } })
        local awin = vim.api.nvim_tabpage_list_wins(0)[2]

        vim.cmd('close')
        flush()
        assert.is_true(reopen.restore())
        assert.are.equal('b target', vim.fn.getloclist(0)[1].text)
        assert.are.equal(3, vim.fn.getloclist(0)[1].lnum)
        assert.are.equal('a target', vim.fn.getloclist(awin)[1].text)
    end)

    local function add_loclist(path, title, count, idx)
        local items = {}
        for i = 1, count do items[i] = { filename = path, lnum = i, text = title .. i } end
        vim.fn.setloclist(0, {}, ' ', { nr = '$', title = title, items = items })
        if count > 0 then vim.fn.setloclist(0, {}, 'a', { idx = idx }) end
    end

    local function loclist_history(win)
        local lists = { cur = vim.fn.getloclist(win, { nr = 0 }).nr }
        for nr = 1, vim.fn.getloclist(win, { nr = '$' }).nr do
            local list = vim.fn.getloclist(win, { nr = nr, title = 0, size = 0, idx = 0 })
            lists[nr] = { list.title, list.size, list.idx }
        end
        return lists
    end

    it('restores the location list history with an empty list selected', function()
        local path = fresh_file('history.txt')
        vim.cmd('edit ' .. vim.fn.fnameescape(path))
        vim.cmd('vsplit')
        vim.fn.setloclist(0, {}, 'f')
        add_loclist(path, 'old', 3, 2)
        add_loclist(path, 'empty', 0)
        add_loclist(path, 'new', 2, 2)
        vim.cmd('silent lolder')
        local before = loclist_history(0)
        assert.are.same({ cur = 2, { 'old', 3, 2 }, { 'empty', 0, 0 }, { 'new', 2, 2 } }, before)

        vim.cmd('close')
        flush()
        assert.is_true(reopen.restore())
        assert.are.same(before, loclist_history(0))
    end)

    it('restores the location list history of every window in a closed tab', function()
        local path = fresh_file('history_tab.txt')
        vim.cmd('tabedit ' .. vim.fn.fnameescape(path))
        vim.fn.setloclist(0, {}, 'f')
        add_loclist(path, 'left old', 2, 2)
        add_loclist(path, 'left new', 1, 1)
        vim.cmd('silent lolder')
        local left = loclist_history(0)
        vim.cmd('rightbelow vsplit')
        vim.fn.setloclist(0, {}, 'f')
        add_loclist(path, 'right', 1, 1)
        local right = loclist_history(0)

        vim.cmd('tabclose')
        flush()
        assert.is_true(reopen.restore())
        local wins = vim.api.nvim_tabpage_list_wins(0)
        assert.are.equal(wins[2], vim.api.nvim_get_current_win())
        assert.are.same(left, loclist_history(wins[1]))
        assert.are.same(right, loclist_history(wins[2]))
    end)

    it('restores the location list history beside a window with a smaller lhistory', function()
        if vim.fn.exists('+lhistory') == 0 then return end
        local path = fresh_file('history_limit.txt')
        vim.cmd('edit ' .. vim.fn.fnameescape(path))
        vim.cmd('vsplit')
        vim.fn.setloclist(0, {}, 'f')
        add_loclist(path, 'old', 2, 2)
        add_loclist(path, 'new', 1, 1)
        local before = loclist_history(0)
        vim.wo[vim.fn.win_getid(vim.fn.winnr('#'))].lhistory = 1

        vim.cmd('close')
        flush()
        assert.is_true(reopen.restore())
        assert.are.same(before, loclist_history(0))
        assert.are.equal(10, vim.go.lhistory)
    end)

    it('caps the stack at ten entries', function()
        for i = 1, 14 do
            vim.cmd('vsplit ' .. vim.fn.fnameescape(fresh_file('cap' .. i .. '.txt')))
            vim.cmd('close')
            flush()
        end
        assert.are.equal(10, reopen.depth())
    end)

    it('reports an empty stack without erroring', function()
        assert.are.equal(0, reopen.depth())
        assert.is_false(reopen.restore())
    end)

    it('skips capture while a session is loading', function()
        local path = fresh_file('sessionload.txt')
        vim.cmd('vsplit ' .. vim.fn.fnameescape(path))
        vim.g.SessionLoad = 1
        vim.cmd('close')
        vim.g.SessionLoad = nil
        flush()

        assert.are.equal(0, reopen.depth())
    end)

    it('discards a runaway burst of programmatic closes', function()
        local path = fresh_file('keep.txt')
        vim.cmd('vsplit ' .. vim.fn.fnameescape(path))
        vim.cmd('close')
        flush()
        assert.are.equal(1, reopen.depth())

        -- Twelve windows across two tabs torn down at once: not a user action.
        vim.cmd('tabnew')
        for _ = 1, 5 do vim.cmd('vsplit') end
        vim.cmd('tabnew')
        for _ = 1, 5 do vim.cmd('vsplit') end
        vim.cmd('silent! tabonly!')
        vim.cmd('silent! only!')
        flush()

        -- The pre-existing entry survives; the burst itself is dropped.
        assert.are.equal(1, reopen.depth())
        assert.are.equal('win', reopen.peek().kind)
    end)
end)
