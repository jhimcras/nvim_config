local read_mode

describe('read_mode', function()
    before_each(function()
        pcall(vim.api.nvim_del_augroup_by_name, 'read_mode')
        package.loaded['nvim_config.read_mode'] = nil
        read_mode = require('nvim_config.read_mode')
        vim.cmd('enew')
        vim.bo.filetype = ''
        vim.bo.modifiable = true
        vim.wo.cursorline = true
    end)

    it('defaults to inactive for a window that never entered READ mode', function()
        read_mode.setup()
        assert.is_false(read_mode.is_active(vim.api.nvim_get_current_win()))
    end)

    it('toggles READ mode on and off', function()
        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        local buf = vim.api.nvim_get_current_buf()

        read_mode.toggle(win)
        assert.is_true(read_mode.is_active(win))
        assert.is_false(vim.bo[buf].modifiable)
        assert.is_false(vim.wo[win].cursorline)

        read_mode.toggle(win)
        assert.is_false(read_mode.is_active(win))
        assert.is_true(vim.bo[buf].modifiable)
        assert.is_true(vim.wo[win].cursorline)
    end)

    it('hides the cursor without overriding the character colors underneath it', function()
        read_mode.setup()

        read_mode.enter(vim.api.nvim_get_current_win())

        local cursor_hl = vim.api.nvim_get_hl(0, { name = 'ReadModeHiddenCursor' })
        assert.are.equal(100, cursor_hl.blend)
        assert.is_nil(cursor_hl.fg)
    end)

    it('works on a non-markdown buffer', function()
        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        local buf = vim.api.nvim_get_current_buf()
        vim.bo[buf].filetype = 'lua'

        read_mode.enter(win)

        assert.is_true(read_mode.is_active(win))
        assert.is_false(vim.bo[buf].modifiable)
    end)

    it('tracks state independently per window for the same buffer', function()
        read_mode.setup()
        local win_a = vim.api.nvim_get_current_win()
        vim.cmd('vsplit')
        local win_b = vim.api.nvim_get_current_win()
        assert.are.equal(vim.api.nvim_win_get_buf(win_a), vim.api.nvim_win_get_buf(win_b))

        read_mode.enter(win_a)

        assert.is_true(read_mode.is_active(win_a))
        assert.is_false(read_mode.is_active(win_b))

        vim.api.nvim_win_close(win_b, true)
    end)

    it('cleans up state when the window closes', function()
        read_mode.setup()
        vim.cmd('vsplit')
        local win = vim.api.nvim_get_current_win()
        read_mode.enter(win)
        assert.is_true(read_mode.is_active(win))

        vim.api.nvim_win_close(win, true)

        assert.is_false(read_mode.is_active(win))
    end)

    it('does not auto-enter on opening a markdown buffer', function()
        read_mode.setup()
        local buf = vim.api.nvim_get_current_buf()
        local win = vim.api.nvim_get_current_win()
        vim.bo[buf].filetype = 'markdown'

        vim.api.nvim_exec_autocmds('FileType', { buffer = buf })
        vim.api.nvim_exec_autocmds('BufEnter', { buffer = buf })

        assert.is_false(read_mode.is_active(win))
        assert.is_true(vim.bo[buf].modifiable)
    end)

    it('resolves a real / search: cursor clamps to column 0, n advances via the stored anchor', function()
        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        local buf = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
            'start',
            'xxxx foo yyyy',
            'zzzz foo wwww',
        })

        read_mode.enter(win)
        vim.api.nvim_win_set_cursor(win, { 1, 0 })

        vim.cmd('normal /foo\r')
        vim.wait(200, function()
            local pos = vim.api.nvim_win_get_cursor(win)
            return pos[1] == 2 and pos[2] == 0
        end)

        local after_search = vim.api.nvim_win_get_cursor(win)
        assert.are.same({ 2, 0 }, after_search) -- clamped, not the true match column (5)

        vim.cmd('normal n')
        vim.wait(200, function()
            local pos = vim.api.nvim_win_get_cursor(win)
            return pos[1] == 3 and pos[2] == 0
        end)

        local after_next = vim.api.nvim_win_get_cursor(win)
        assert.are.same({ 3, 0 }, after_next) -- advanced via the stored anchor, not stuck on line 2
    end)

    it('never lets leftcol move, even when the match column is far past the window width', function()
        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        local buf = vim.api.nvim_get_current_buf()
        local width = vim.api.nvim_win_get_width(win)
        local long = string.rep('word ', width) .. 'target'
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { long, 'short' })
        vim.wo[win].wrap = false

        read_mode.enter(win)
        vim.api.nvim_win_set_cursor(win, { 1, 0 })

        vim.cmd('normal /target\r')
        vim.wait(200, function()
            return vim.api.nvim_win_get_cursor(win)[2] == 0
        end)

        local view = vim.fn.winsaveview()
        assert.are.equal(0, view.leftcol)
        assert.are.equal(0, view.col)

        vim.cmd('normal n') -- wraps back to the only match; must still not scroll
        vim.wait(200, function()
            return vim.fn.winsaveview().leftcol == 0
        end)

        view = vim.fn.winsaveview()
        assert.are.equal(0, view.leftcol)
        assert.are.equal(0, view.col)
    end)

    it('places an IncSearch highlight on the match and clears it on exit', function()
        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        local buf = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'xxxx target yyyy' })

        read_mode.enter(win)
        vim.api.nvim_win_set_cursor(win, { 1, 0 })

        vim.cmd('normal /target\r')
        vim.wait(200, function()
            return vim.api.nvim_win_get_cursor(win)[2] == 0
        end)

        local ns = vim.api.nvim_create_namespace('read_mode_search')
        local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
        assert.are.equal(1, #marks)
        assert.are.equal('IncSearch', marks[1][4].hl_group)

        read_mode.exit(win)
        marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
        assert.are.equal(0, #marks)
    end)

    it('n includes a foreign hl_group extmark scheduled around the same time as the jump, on the wrapped rows', function()
        -- Regression: n's wrap refresh must run after a foreign decorator's own
        -- vim.schedule, or it snapshots extmarks before the highlight exists.
        local wrap = require('nvim_config.rendermark.wrap')
        pcall(vim.api.nvim_del_augroup_by_name, 'markdown_visual_wrap')
        wrap.setup({ left_pad = 0, right_pad = 0 })

        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        local buf = vim.api.nvim_get_current_buf()

        local width = vim.api.nvim_win_get_width(win)
        -- MARK lies in a continuation row, clear of the match's IncSearch span.
        local filler = string.rep('word ', width)
        local long = filler .. 'MARK ' .. filler .. 'target'
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { long })
        vim.bo[buf].filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })

        local foreign_ns = vim.api.nvim_create_namespace('test_foreign_checkbox_deco')
        local mark_col = #filler
        local mark_end = mark_col + #'MARK'

        read_mode.enter(win)
        vim.api.nvim_win_set_cursor(win, { 1, 0 })

        vim.cmd('normal /target\r')
        vim.wait(200, function()
            return vim.api.nvim_win_get_cursor(win)[2] == 0
        end)

        vim.schedule(function()
            pcall(vim.api.nvim_buf_set_extmark, buf, foreign_ns, 0, mark_col, {
                end_col = mark_end,
                hl_group = 'Comment',
            })
        end)
        vim.cmd('normal n')

        local wrap_ns = vim.api.nvim_create_namespace('markdown_visual_wrap')
        local function has_comment_chunk()
            local marks = vim.api.nvim_buf_get_extmarks(buf, wrap_ns, { 0, 0 }, { 0, -1 }, { details = true })
            for _, m in ipairs(marks) do
                for _, row in ipairs(m[4].virt_lines or {}) do
                    for _, chunk in ipairs(row) do
                        if chunk[2] == 'Comment' then
                            return true
                        end
                    end
                end
            end
            return false
        end
        vim.wait(200, has_comment_chunk)

        assert.is_true(has_comment_chunk())
    end)

    it('finds the end-offset match across multibyte and combining characters', function()
        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        local buf = vim.api.nvim_get_current_buf()
        -- Three matches of 한 + e with a combining accent, 6 bytes each.
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'x', ('한e\204\129 '):rep(3) })
        read_mode.enter(win)
        local ns = vim.api.nvim_get_namespaces().read_mode_search
        local function mark()
            local m = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })[1]
            return m and { m[2], m[3], m[4].end_col }
        end

        vim.api.nvim_feedkeys('/한e\204\129/e\r', 'nx', false)
        vim.wait(200, function() return mark() ~= nil end)
        assert.are.same({ 1, 0, 6 }, mark())
        vim.api.nvim_feedkeys('n', 'mx', false)
        vim.wait(200, function() return mark()[2] == 7 end)
        assert.are.same({ 1, 7, 13 }, mark())
        read_mode.exit(win)
    end)

    it('falls through to a pre-existing global <Esc> mapping once READ mode is inactive again', function()
        -- Regression: read_mode's permanent buffer-local <Esc> must delegate to
        -- the previous <Esc> mapping when inactive.
        local fired = false
        vim.keymap.set('n', '<esc>', function() fired = true end)

        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        read_mode.enter(win)
        read_mode.exit(win)

        vim.cmd('normal ' .. vim.api.nvim_replace_termcodes('<esc>', true, false, true))

        assert.is_true(fired)

        pcall(vim.keymap.del, 'n', '<esc>')
    end)

    it('persists across an in-window buffer switch', function()
        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        read_mode.enter(win)
        assert.is_true(read_mode.is_active(win))

        vim.cmd('enew')
        local new_buf = vim.api.nvim_get_current_buf()
        vim.api.nvim_exec_autocmds('BufWinEnter', { buffer = new_buf })

        assert.is_true(read_mode.is_active(win))
        assert.is_false(vim.bo[new_buf].modifiable)
    end)

    it('restores every buffer it locked across an in-window switch once READ ends', function()
        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        local buf_a = vim.api.nvim_get_current_buf()
        -- Non-empty, or :enew reuses the empty unnamed buffer.
        vim.api.nvim_buf_set_lines(buf_a, 0, -1, false, { 'a' })
        read_mode.enter(win)

        vim.cmd('enew')
        local buf_b = vim.api.nvim_get_current_buf()
        assert.is_true(read_mode.is_active(win))
        assert.is_false(vim.bo[buf_b].modifiable)
        -- A is no longer shown in a READ window, so it is editable again.
        assert.is_true(vim.bo[buf_a].modifiable)

        read_mode.exit(win)
        assert.is_true(vim.bo[buf_a].modifiable)
        assert.is_true(vim.bo[buf_b].modifiable)
    end)

    it('keeps an originally nomodifiable buffer protected across a switch', function()
        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        local buf_a = vim.api.nvim_get_current_buf()
        -- Non-empty, or :enew reuses the empty unnamed buffer.
        vim.api.nvim_buf_set_lines(buf_a, 0, -1, false, { 'a' })
        vim.bo[buf_a].modifiable = false
        read_mode.enter(win)

        vim.cmd('enew')
        local buf_b = vim.api.nvim_get_current_buf()
        vim.api.nvim_win_set_buf(win, buf_a)
        assert.is_false(vim.bo[buf_a].modifiable)
        assert.is_true(vim.bo[buf_b].modifiable)

        read_mode.exit(win)
        assert.is_false(vim.bo[buf_a].modifiable)
        assert.is_true(vim.bo[buf_b].modifiable)
    end)

    it('keeps a buffer locked while another READ window still shows it', function()
        read_mode.setup()
        local win_a = vim.api.nvim_get_current_win()
        local buf = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'a' })
        vim.cmd('vsplit')
        local win_b = vim.api.nvim_get_current_win()

        read_mode.enter(win_a)
        read_mode.enter(win_b)
        read_mode.exit(win_a)
        assert.is_false(vim.bo[buf].modifiable)

        read_mode.exit(win_b)
        assert.is_true(vim.bo[buf].modifiable)

        read_mode.enter(win_a)
        read_mode.enter(win_b)
        vim.api.nvim_set_current_win(win_b)
        vim.cmd('enew')
        assert.is_false(vim.bo[buf].modifiable) -- still READ in win_a
        read_mode.exit(win_a)
        assert.is_true(vim.bo[buf].modifiable)

        read_mode.exit(win_b)
        vim.api.nvim_win_close(win_b, true)
    end)

    it('restores the buffer when a READ window closes', function()
        read_mode.setup()
        local buf = vim.api.nvim_get_current_buf()
        vim.cmd('vsplit')
        local win = vim.api.nvim_get_current_win()
        read_mode.enter(win)

        vim.api.nvim_win_close(win, true)

        assert.is_true(vim.bo[buf].modifiable)
    end)

    it('clears only the closed READ window\'s search highlight from a shared buffer', function()
        read_mode.setup()
        local ns = vim.api.nvim_create_namespace('read_mode_search')
        local buf = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'heading', 'one prefix NEEDLE suffix', 'ending' })
        local win_keep = vim.api.nvim_get_current_win()
        vim.cmd('vsplit')
        local win_a = vim.api.nvim_get_current_win()
        vim.cmd('vsplit')
        local win_b = vim.api.nvim_get_current_win()

        local function search_in(win, expected)
            vim.api.nvim_set_current_win(win)
            read_mode.enter(win)
            vim.api.nvim_win_set_cursor(win, { 1, 0 })
            vim.cmd('normal /NEEDLE\r')
            vim.wait(200, function()
                return #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}) == expected
            end)
        end
        search_in(win_a, 1)
        local mark_a = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})[1][1]
        search_in(win_b, 2)
        assert.are.equal(2, #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}))

        -- Closing one READ window leaves the other READ window's highlight alone.
        vim.api.nvim_win_close(win_a, true)
        local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
        assert.are.equal(1, #marks)
        assert.are_not.equal(mark_a, marks[1][1])

        -- Closing the last READ window leaves nothing for the normal window.
        vim.api.nvim_win_close(win_b, true)
        assert.are.equal(0, #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}))
        assert.is_false(read_mode.is_active(win_keep))
    end)

    it('does not error when a buffer switched away from was wiped', function()
        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        local buf_a = vim.api.nvim_get_current_buf()
        -- Non-empty, or :enew reuses the empty unnamed buffer.
        vim.api.nvim_buf_set_lines(buf_a, 0, -1, false, { 'a' })
        read_mode.enter(win)

        vim.cmd('enew')
        local buf_b = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_delete(buf_a, { force = true })

        assert.has_no.errors(function() read_mode.exit(win) end)
        assert.is_true(vim.bo[buf_b].modifiable)
    end)

    it('moves one line when the previous j/k mapping is a callback that feeds its own motion', function()
        -- Regression: rendermark's markdown image-scroll j/k is a non-expr
        -- callback that feeds the motion itself; falling through must not feed
        -- the bare key a second time.
        read_mode.setup()
        local win = vim.api.nvim_get_current_win()
        local buf = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '1', '2', '3', '4', '5' })
        for _, key in ipairs({ 'j', 'k' }) do
            vim.keymap.set('n', key, function()
                vim.api.nvim_feedkeys(key, 'n', false)
            end, { buffer = buf })
        end
        read_mode.enter(win)
        read_mode.exit(win)

        vim.api.nvim_win_set_cursor(win, { 3, 0 })
        vim.api.nvim_feedkeys('j', 'mx', false)
        assert.are.equal(4, vim.api.nvim_win_get_cursor(win)[1])
        vim.api.nvim_feedkeys('k', 'mx', false)
        assert.are.equal(3, vim.api.nvim_win_get_cursor(win)[1])
    end)
end)
