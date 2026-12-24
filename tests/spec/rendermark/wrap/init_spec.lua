local wrap = require('nvim_config.rendermark.wrap')
local wrap_text = require('nvim_config.rendermark.wrap.text')
local own_ns = vim.api.nvim_create_namespace('markdown_visual_wrap')
local screen = dofile('tests/spec/rendermark/helpers.lua')

describe('wrap.compute_indent', function()
    it('returns hanging indent for list/quote/paragraph lines', function()
        assert.are.equal(0, wrap.compute_indent('plain text'))
        assert.are.equal(2, wrap.compute_indent('- item'))
        assert.are.equal(2, wrap.compute_indent('* item'))
        assert.are.equal(2, wrap.compute_indent('+ item'))
        assert.are.equal(3, wrap.compute_indent('1. item'))
        assert.are.equal(4, wrap.compute_indent('12) item'))
        assert.are.equal(4, wrap.compute_indent('  - nested'))
        -- Continuation rows hang under deco's rendered checkbox prefix.
        assert.are.equal(3, wrap.compute_indent('- [ ] task'))
        assert.are.equal(3, wrap.compute_indent('- [x] task'))
        assert.are.equal(2, wrap.compute_indent('> quote'))
        assert.are.equal(2, wrap.compute_indent('  paragraph'))
    end)
end)

describe('wrap_text.compute_indent with rendered widths', function()
    local render = { checkbox = 2, heading = 0 }

    it('hangs a checkbox item under its glyph, not the raw prefix', function()
        assert.are.equal(2, wrap_text.compute_indent('- [ ] task', render))
        assert.are.equal(2, wrap_text.compute_indent('- [x] task', render))
        assert.are.equal(4, wrap_text.compute_indent('  - [x] task', render))
    end)

    it('leaves a plain list item at its raw marker width', function()
        assert.are.equal(2, wrap_text.compute_indent('- item', render))
        assert.are.equal(3, wrap_text.compute_indent('1. item', render))
    end)

    it('flushes headings left when the indent is off', function()
        assert.are.equal(0, wrap_text.compute_indent('# T', render))
        assert.are.equal(0, wrap_text.compute_indent('#### T', render))
    end)

    it('indents headings per level when the indent is on', function()
        local on = { checkbox = 2, heading = 2 }
        assert.are.equal(0, wrap_text.compute_indent('# T', on))
        assert.are.equal(2, wrap_text.compute_indent('## T', on))
        assert.are.equal(6, wrap_text.compute_indent('#### T', on))
    end)

    it('falls back to the raw widths when no render table is given', function()
        assert.are.equal(6, wrap_text.compute_indent('- [ ] task'))
        assert.are.equal(2, wrap_text.compute_indent('# T'))
    end)
end)

describe('wrap.wrap_line', function()
    it('does not wrap a line that fits', function()
        local r = wrap.wrap_line('short line', 80, 80, 0)
        assert.is_nil(r.first_end_byte)
        assert.are.same({}, r.lines)
    end)

    it('word-wraps at spaces and reports the conceal byte', function()
        local r = wrap.wrap_line('aaaa bbbb cccc', 9, 9, 0)
        assert.are.equal(9, r.first_end_byte) -- conceal from the space after "bbbb"
        assert.are.same({ 'cccc' }, r.lines)
    end)

    it('applies a hanging indent to continuation rows', function()
        local r = wrap.wrap_line('- aaaa bbbb cccc', 11, 9, 2)
        assert.are.equal(11, r.first_end_byte)
        assert.are.same({ '  cccc' }, r.lines)
    end)

    it('hard-breaks text without spaces (CJK, double-width)', function()
        local r = wrap.wrap_line(string.rep('가', 10), 4, 4, 0) -- each '가' is 2 cols
        assert.is_truthy(r.first_end_byte)
        assert.are.equal(4, #r.lines) -- 2 chars/row -> 5 rows total -> 4 continuations
    end)

    it('reports raw byte spans for continuation rows', function()
        local text = 'aaaa bbbb cccc'
        local r = wrap.wrap_line(text, 9, 9, 0)
        assert.are.same({ { 10, 14 } }, r.spans)
        assert.are.equal('cccc', text:sub(r.spans[1][1] + 1, r.spans[1][2]))
    end)

    it('reports CJK byte spans matching the continuation rows', function()
        local text = string.rep('가', 10) -- 3 bytes per char, 2 chars per row
        local r = wrap.wrap_line(text, 4, 4, 0)
        assert.are.equal(#r.lines, #r.spans)
        for k, span in ipairs(r.spans) do
            assert.are.equal(r.lines[k], text:sub(span[1] + 1, span[2]))
        end
    end)

    it('excludes trimmed trailing spaces from the span', function()
        local text = 'xxxx yyyy  '
        local r = wrap.wrap_line(text, 4, 4, 0)
        assert.are.same({ 'yyyy' }, r.lines)
        assert.are.same({ { 5, 9 } }, r.spans)
    end)

    it('ignores concealed marker width when runs are supplied', function()
        -- '**' at bytes [3,5) and [6,8) are concealed -> visible width 7.
        local text = 'xx **b** yy'
        local runs = {
            { s = 3, e = 5, conceal = '', conceal_anchor = 3 },
            { s = 6, e = 8, conceal = '', conceal_anchor = 6 },
        }
        assert.is_truthy(wrap.wrap_line(text, 8, 8, 0).first_end_byte) -- raw 11 > 8
        assert.is_nil(wrap.wrap_line(text, 8, 8, 0, runs).first_end_byte) -- visible 7
    end)

    it('breaks later once concealed markers free up width', function()
        -- '**' around 'aa' concealed -> visible 'aa bb cc'.
        local text = '**aa** bb cc'
        local runs = {
            { s = 0, e = 2, conceal = '', conceal_anchor = 0 },
            { s = 4, e = 6, conceal = '', conceal_anchor = 4 },
        }
        local raw = wrap.wrap_line(text, 6, 6, 0)
        local con = wrap.wrap_line(text, 6, 6, 0, runs)
        assert.is_truthy(con.first_end_byte)
        assert.is_true(con.first_end_byte > raw.first_end_byte)
    end)

    it('reserves inline insert (icon) width, breaking earlier', function()
        local text = 'abcd efgh' -- 9 columns, fits width 9
        assert.is_nil(wrap.wrap_line(text, 9, 9, 0).first_end_byte)
        -- a 2-column inline icon at byte 0 pushes the row past width 9
        local inserts = { { b = 0, w = 2 } }
        assert.is_truthy(wrap.wrap_line(text, 9, 9, 0, nil, inserts).first_end_byte)
    end)

    it('combines conceal and insert like a rendered link', function()
        -- Visible: 2-col icon + 't' + ' more' = 8, fits width 8.
        local text = '[t](url) more'
        local runs = {
            { s = 0, e = 1, conceal = '', conceal_anchor = 0 },
            { s = 2, e = 8, conceal = '', conceal_anchor = 2 },
        }
        local inserts = { { b = 0, w = 2 } }
        assert.is_truthy(wrap.wrap_line(text, 8, 8, 0).first_end_byte) -- raw 13 > 8
        assert.is_nil(wrap.wrap_line(text, 8, 8, 0, runs, inserts).first_end_byte)
    end)
end)

describe('wrap.split_cells', function()
    it('splits rows with and without outer pipes', function()
        assert.are.same({ 'a', 'b', 'c' }, wrap.split_cells('| a | b | c |'))
        assert.are.same({ 'a', 'b' }, wrap.split_cells('a | b'))
    end)

    it('keeps a genuinely empty cell and unescapes \\|', function()
        assert.are.same({ '', 'b' }, wrap.split_cells('|  | b |'))
        assert.are.same({ 'a|b', 'c' }, wrap.split_cells('| a\\|b | c |'))
    end)
end)

describe('wrap.split_cells_pos', function()
    it('returns per-char source byte positions', function()
        local cells = wrap.split_cells_pos('| a | b |')
        assert.are.equal('a', cells[1].text)
        assert.are.same({ { c = 'a', b = 2 } }, cells[1].chars)
        assert.are.equal('b', cells[2].text)
        assert.are.same({ { c = 'b', b = 6 } }, cells[2].chars)
    end)

    it('maps an escaped pipe to the pipe byte', function()
        local cells = wrap.split_cells_pos('| a\\|b | c |')
        assert.are.equal('a|b', cells[1].text)
        assert.are.same({
            { c = 'a', b = 2 }, { c = '|', b = 4 }, { c = 'b', b = 5 },
        }, cells[1].chars)
    end)

    it('tracks multibyte cell content positions', function()
        local cells = wrap.split_cells_pos('| 가 | b |')
        assert.are.same({ { c = '가', b = 2 } }, cells[1].chars)
        assert.are.same({ { c = 'b', b = 8 } }, cells[2].chars)
    end)
end)

describe('wrap.parse_aligns', function()
    it('reads alignment markers from the delimiter row', function()
        assert.are.same({ 'left', 'right', 'center' },
            wrap.parse_aligns('| :--- | ---: | :--: |'))
        assert.are.same({ 'left', 'left' }, wrap.parse_aligns('| --- | --- |'))
    end)
end)

describe('wrap.wrap_cell', function()
    it('wraps at spaces within the cell width', function()
        assert.are.same({ 'aaaa', 'bbbb', 'cccc' }, wrap.wrap_cell('aaaa bbbb cccc', 4))
    end)

    it('hard-breaks CJK by display width', function()
        local r = wrap.wrap_cell(string.rep('가', 6), 4) -- 2 cols each -> 2 per row
        assert.are.equal(3, #r)
    end)

    it('returns a single empty row for empty text', function()
        assert.are.same({ '' }, wrap.wrap_cell('', 10))
    end)
end)

describe('wrap.flatten_runs', function()
    it('splits overlapping intervals into stacked runs', function()
        local runs = wrap.flatten_runs({
            { s = 0, e = 10, hl = 'A', priority = 100, seq = 1 },
            { s = 4, e = 6, hl = 'B', priority = 100, seq = 2 },
        }, 10)
        assert.are.same({
            { s = 0, e = 4, hl = { 'A' } },
            { s = 4, e = 6, hl = { 'A', 'B' } },
            { s = 6, e = 10, hl = { 'A' } },
        }, runs)
    end)

    it('orders the hl stack by priority before capture order', function()
        local runs = wrap.flatten_runs({
            { s = 0, e = 2, hl = 'High', priority = 110, seq = 1 },
            { s = 0, e = 2, hl = 'Low', priority = 100, seq = 2 },
        }, 2)
        assert.are.same({ { s = 0, e = 2, hl = { 'Low', 'High' } } }, runs)
    end)

    it('keeps conceal and its anchor on every slice of the interval', function()
        local runs = wrap.flatten_runs({
            { s = 2, e = 4, conceal = '', priority = 100, seq = 1 },
            { s = 3, e = 6, hl = 'A', priority = 100, seq = 2 },
        }, 8)
        assert.are.same({
            { s = 2, e = 3, conceal = '', conceal_anchor = 2 },
            { s = 3, e = 4, hl = { 'A' }, conceal = '', conceal_anchor = 2 },
            { s = 4, e = 6, hl = { 'A' } },
        }, runs)
    end)

    it('lets a higher-priority conceal win', function()
        local runs = wrap.flatten_runs({
            { s = 0, e = 2, conceal = 'x', priority = 100, seq = 1 },
            { s = 0, e = 2, conceal = '', priority = 110, seq = 2 },
        }, 2)
        assert.are.equal('', runs[1].conceal)
    end)
end)

describe('wrap.compute_table_layout', function()
    it('keeps natural widths and distributes leftover when there is room', function()
        local rows = { { 'ab', string.rep('x', 50) } } -- col1 natural 2, col2 natural 50
        local w = wrap.compute_table_layout(rows, 80, 30, 5)
        assert.are.equal(2, w[1])          -- short column stays at its content width
        assert.is_true(w[2] > 30)          -- capped column grew past the 30 cap with leftover
        assert.is_true(w[1] + w[2] + 7 <= 80) -- fits the budget (overhead 3N+1 = 7)
    end)

    it('shrinks columns proportionally when over budget', function()
        local rows = { { string.rep('a', 40), string.rep('b', 40) } }
        local w = wrap.compute_table_layout(rows, 30, 30, 5)
        assert.is_true(w[1] >= 5 and w[2] >= 5) -- respects the min floor
        assert.is_true(w[1] + w[2] + 7 <= 30)
    end)
end)

describe('wrap behavior', function()
    before_each(function()
        pcall(vim.api.nvim_del_augroup_by_name, 'markdown_visual_wrap')
        pcall(vim.api.nvim_del_user_command, 'MarkdownWrapToggle')
        vim.cmd('enew')
        vim.bo.filetype = ''
        vim.g.markdown_visual_wrap_enabled = nil
    end)

    it('has a setup function', function()
        assert.is_function(wrap.setup)
    end)

    it('wraps markdown windows natively and restores the option', function()
        wrap.setup()
        vim.wo.wrap = false
        local pattern = vim.bo.formatlistpat
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        assert.is_true(vim.wo.wrap)
        vim.wo.wrap = false
        -- OptionSet is suppressed during startup in headless tests.
        vim.api.nvim_exec_autocmds('OptionSet', { pattern = 'wrap' })
        assert.is_true(vim.wo.wrap)
        vim.bo.filetype = ''
        vim.api.nvim_exec_autocmds('WinEnter', {})
        assert.is_false(vim.wo.wrap)
        assert.are.equal(pattern, vim.bo.formatlistpat)
    end)

    it('starts the treesitter highlighter on markdown buffers', function()
        wrap.setup()
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'some **bold** text' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        local buf = vim.api.nvim_get_current_buf()
        assert.is_truthy(vim.treesitter.highlighter.active[buf])
    end)

    it('keeps line numbers visible in the custom statuscolumn', function()
        wrap.setup({ left_pad = 2 })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        -- The reading margin must not blank out the number column.
        assert.is_truthy(vim.wo.statuscolumn:find('%%s'))
        assert.is_truthy(vim.wo.statuscolumn:find('v:lnum'))
        assert.is_truthy(vim.wo.statuscolumn:find('v:relnum'))
    end)

    it('restores statuscolumn when the window switches to a non-markdown buffer', function()
        wrap.setup({ left_pad = 2 })
        vim.wo.statuscolumn = '' -- window-local; normalize any leak from a prior test
        local original = vim.wo.statuscolumn
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        assert.are_not.equal(original, vim.wo.statuscolumn) -- applied

        -- Same window, now showing a non-markdown buffer.
        vim.bo.filetype = ''
        vim.api.nvim_exec_autocmds('WinEnter', {})
        assert.are.equal(original, vim.wo.statuscolumn) -- restored, numbers return
    end)

    it('drops scrolloff only near image links and restores it afterwards', function()
        local old_img = package.loaded['neopp.img']
        package.loaded['neopp.img'] = { set = function() end, del = function() end }
        vim.g.neopp_images_enabled = true
        wrap.setup()
        vim.wo.scrolloff = 3
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'text' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        wrap.refresh(0)
        local plain = vim.wo.scrolloff
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { '![a](a.png)' })
        wrap.refresh(0)
        local with_image = vim.wo.scrolloff
        package.loaded['neopp.img'], vim.g.neopp_images_enabled = old_img, nil
        assert.are.equal(3, plain)
        assert.are.equal(0, with_image)

        vim.bo.filetype = ''
        vim.api.nvim_exec_autocmds('WinEnter', {})
        assert.are.equal(3, vim.wo.scrolloff)
    end)

    it('wraps the cursor line like any other line', function()
        wrap.setup()
        local width = vim.api.nvim_win_get_width(0)
        local long = string.rep('word ', math.ceil(width / 5) + 5) .. 'END'
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { long, long, 'short' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        wrap.refresh(0)
        local rows = screen.line(1)
        assert.is_true(#rows > 1)
        assert.matches('END$', rows[#rows])
        assert.are.same(rows, screen.line(2))
    end)

    it('scrolls one screen row at a time through a wrapped line', function()
        wrap.setup({ max_width = 24, left_pad = 0, right_pad = 0 })
        local lines = { string.rep('word ', 20) }
        for i = 2, 40 do lines[i] = 'line ' .. i end
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.wo.scrolloff = 0
        vim.api.nvim_win_set_cursor(0, { 9, 0 })
        vim.fn.winrestview({ topline = 1, lnum = 9, col = 0 })
        wrap.refresh(0)

        assert.is_true(#screen.line(1) >= 3)
        local steps = { screen.window() }
        local function scroll(keys, step)
            vim.cmd('normal! ' .. keys)
            wrap.refresh(0) -- same refresh WinScrolled schedules
            local rows = screen.window()
            if steps[step] then
                assert.are.same(steps[step], rows)
            else
                -- 'smoothscroll' may mark a cut line, so compare from the second row.
                assert.are.same({ unpack(steps[step - 1], 3) }, { unpack(rows, 2, #rows - 1) })
                steps[step] = rows
            end
        end
        for step = 2, 6 do scroll('\005', step) end -- Ctrl-E: one screen row down
        for step = 5, 1, -1 do scroll('\025', step) end -- Ctrl-Y: one screen row up

        local mouse, mousescroll = vim.o.mouse, vim.o.mousescroll
        vim.o.mouse = 'a'
        vim.o.mousescroll = 'ver:1,hor:6'
        vim.api.nvim_feedkeys(vim.keycode('<ScrollWheelDown>'), 'xt', false)
        wrap.refresh(0)
        assert.are.same(steps[2], screen.window())
        vim.o.mouse, vim.o.mousescroll = mouse, mousescroll
    end)

    it('skips lines hidden inside a closed fold', function()
        -- Under a closed fold, refresh must decorate visible segments only.
        wrap.setup({ max_width = 30 })
        local width = vim.api.nvim_win_get_width(0)
        local long = string.rep('word ', math.ceil(width / 5) + 20)
        local lines = {}
        for i = 1, 200 do
            lines[i] = long
        end
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.wo.foldmethod = 'manual'
        vim.cmd('5,150fold')
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        vim.cmd('redraw')
        wrap.refresh(0)

        local ns = vim.api.nvim_create_namespace('markdown_visual_wrap')
        local folded = vim.api.nvim_buf_get_extmarks(0, ns, { 5, 0 }, { 148, -1 }, {})
        local visible = vim.api.nvim_buf_get_extmarks(0, ns, { 1, 0 }, { 3, -1 }, {})
        assert.are.equal(0, #folded)
        assert.is_true(#visible > 0)

        vim.cmd('normal! zR')
        vim.wo.foldmethod = 'manual'
    end)

    it('caps the wrap width at max_width when the window is wider', function()
        wrap.setup({ max_width = 30, left_pad = 0, right_pad = 0 })
        -- A 60-col line: fits the (wider) test window, but exceeds max_width = 30.
        local line = string.rep('word ', 12)
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'short', line })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 1, 0 }) -- cursor off the long line
        wrap.refresh(0)

        local ns = vim.api.nvim_create_namespace('markdown_visual_wrap')
        local on_long = vim.api.nvim_buf_get_extmarks(0, ns, { 1, 0 }, { 1, -1 }, {})
        assert.is_true(#on_long > 0) -- wrapped because of the 30-col cap
    end)

    it('keeps the layout when asked to scroll horizontally', function()
        wrap.setup({ max_width = 30, left_pad = 0, right_pad = 0 })
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'cursor', string.rep('word ', 20) })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        wrap.refresh(0)
        local before = screen.line(2)
        vim.cmd('normal! 10zl')
        wrap.refresh(0)
        assert.are.equal(0, vim.fn.winsaveview().leftcol)
        assert.are.same(before, screen.line(2))
    end)

    it('leaves fenced code out of the text width and never wraps it', function()
        wrap.setup({ max_width = 30, left_pad = 0, right_pad = 0 })
        local long = string.rep('word ', 60) .. 'END'
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { long, '```lua', long, '```' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 4, 0 })
        wrap.refresh(0)

        local prose = vim.api.nvim_buf_get_extmarks(0, own_ns, { 0, 0 }, { 0, -1 }, {})
        assert.is_true(#prose > 0)
        local code = screen.line(3)
        assert.are.equal(1, #code)
        assert.are.equal(vim.api.nvim_win_get_width(0), vim.fn.strdisplaywidth(code[1]))
        assert.is_truthy(code[1]:find('…$'))
    end)

    it('keeps every kind of long code line on one row at any cursor column', function()
        wrap.setup({ left_pad = 0, right_pad = 0 })
        local long = '\tif a\tthen ' .. string.rep('한글 word\tx ', 30) .. 'END'
        vim.api.nvim_buf_set_lines(0, 0, -1, false, {
            'intro', '', '```lua', long, '```', '',
            '> ```', '> ' .. long, '> ```', '> after', '', '- item', '', '  ```plantuml', '  ' .. long, '  ```', '',
            'text', '', '    ' .. long, '', 'end' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        local lines = vim.o.lines
        vim.o.lines = 60
        local function check(where)
            wrap.refresh(0)
            vim.fn.winrestview({ topline = 1 })
            for _, lnum in ipairs({ 4, 8, 15, 20 }) do
                assert.are.equal(1, #screen.line(lnum), where .. ', line ' .. lnum)
            end
        end
        vim.api.nvim_win_set_cursor(0, { 22, 0 })
        check('cursor elsewhere')
        for _, lnum in ipairs({ 4, 8, 15, 20 }) do
            local last = #vim.fn.getline(lnum) - 1
            for col = 0, last, 7 do
                vim.api.nvim_win_set_cursor(0, { lnum, col })
                check('cursor ' .. lnum .. ':' .. col)
                local text = vim.fn.getline(lnum)
                local under = text:sub(col + 1 + vim.str_utf_start(text, col + 1),
                    col + 1 + vim.str_utf_end(text, col + 1))
                if under ~= '\t' and under ~= '>' then
                    local info = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1]
                    local cell = vim.fn.screenstring(info.winrow + vim.fn.winline() - 1,
                        info.wincol + vim.fn.wincol() - 1)
                    assert.are.equal(under, cell, 'cursor cell ' .. lnum .. ':' .. col)
                end
            end
            vim.api.nvim_win_set_cursor(0, { lnum, last })
            check('end of ' .. lnum)
            assert.is_truthy(screen.line(lnum)[1]:find('END'))
        end
        vim.o.lines = lines
    end)

    it('scrolls one screen row at a time across code fences', function()
        wrap.setup({ left_pad = 0, right_pad = 0 })
        local lines = { 'intro', '```lua', 'local x = 1', 'local y = 2', '```' }
        for i = 6, 40 do lines[i] = 'line ' .. i end
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.wo.scrolloff = 0
        vim.api.nvim_win_set_cursor(0, { 10, 0 })
        vim.fn.winrestview({ topline = 1, lnum = 10, col = 0 })
        wrap.refresh(0)

        local highlighter = vim.treesitter.highlighter.active[vim.api.nvim_get_current_buf()]
        assert.is_nil(highlighter:get_query('markdown'):query().has_conceal_line)
        for top = 2, 6 do
            vim.cmd('normal! \005')
            wrap.refresh(0)
            assert.are.equal(top, vim.fn.winsaveview().topline)
        end
        for top = 5, 1, -1 do
            vim.cmd('normal! \025')
            wrap.refresh(0)
            assert.are.equal(top, vim.fn.winsaveview().topline)
        end

        local mouse, mousescroll = vim.o.mouse, vim.o.mousescroll
        vim.o.mouse = 'a'
        vim.o.mousescroll = 'ver:1,hor:6'
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<ScrollWheelDown>', true, false, true), 'xt', false)
        wrap.refresh(0)
        assert.are.equal(2, vim.fn.winsaveview().topline)
        vim.o.mouse, vim.o.mousescroll = mouse, mousescroll

        wrap.disable(0)
        highlighter = vim.treesitter.highlighter.active[vim.api.nvim_get_current_buf()]
        assert.is_true(highlighter:get_query('markdown'):query().has_conceal_line)
        wrap.apply(0)
        highlighter = vim.treesitter.highlighter.active[vim.api.nvim_get_current_buf()]
        assert.is_nil(highlighter:get_query('markdown'):query().has_conceal_line)
    end)

    it('styles and conceals inline markup in continuation rows', function()
        wrap.setup({ left_pad = 0, right_pad = 0 })
        local width = vim.api.nvim_win_get_width(0)
        local long = string.rep('x', width - 3) .. ' **bold** end'
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { long, 'short' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 2, 0 }) -- cursor off the long line
        wrap.refresh(0)
        assert.are.equal('bold end', screen.line(1)[2])
        assert.are_not.equal(screen.attr('end'), screen.attr('bold'))
    end)

    it('uses hanging indent spaces, not rendered list prefixes, on continuation rows', function()
        wrap.setup({ max_width = 24, left_pad = 0, right_pad = 0 })
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { '- one two three four five six seven eight', 'short' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        wrap.refresh(0)
        local rows = screen.line(1)
        assert.is_true(#rows > 1)
        assert.matches('^● one', rows[1])
        for i = 2, #rows do assert.matches('^  %l', rows[i]) end
        assert.matches('eight$', rows[#rows])
    end)

    it('hangs task-list continuation rows under the rendered checkbox glyph', function()
        wrap.setup({ max_width = 24, left_pad = 0, right_pad = 0 })
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { '- [x] one two three four five six seven eight', 'short' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        wrap.refresh(0)
        local rows = screen.line(1)
        assert.is_true(#rows > 1)
        assert.matches('one two', rows[1])
        for i = 2, #rows do assert.matches('^   %l', rows[i]) end
        assert.matches('eight$', rows[#rows])
    end)

    it('uses raw marker width, not nested bullet icons, on continuation rows', function()
        wrap.setup({ max_width = 24, left_pad = 0, right_pad = 0 })
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { '- parent', '    - one two three four five six seven eight', 'short' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 3, 0 })
        wrap.refresh(0)
        local rows = screen.line(2)
        assert.is_true(#rows > 1)
        assert.matches('^    %S+ one', rows[1])
        for i = 2, #rows do assert.matches('^      %l', rows[i]) end
        assert.matches('eight$', rows[#rows])
    end)

    it('flushes heading continuation rows left in read mode', function()
        wrap.setup({ max_width = 24, left_pad = 0, right_pad = 0 })
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { '# one two three four five six seven eight', 'short' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        require('nvim_config.read_mode').enter()
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        wrap.refresh(0)
        local rows = screen.line(1)
        require('nvim_config.read_mode').exit(0) -- before the assertions, so a failure cannot
                                     -- leak read mode into the next test
        assert.is_true(#rows > 1)
        -- '#'s are concealed, so the title and its continuation start at column 0.
        for _, row in ipairs(rows) do assert.matches('^%l', row) end
    end)

    it('keeps the grid under the cursor and shows the source while inserting', function()
        wrap.setup({ left_pad = 0, right_pad = 0 })
        vim.api.nvim_buf_set_lines(0, 0, -1, false, {
            'prose',
            '| Name | Description |',
            '| :--- | :---------- |',
            '| a | a fairly long description that wraps inside the cell here because it outgrows the window |',
            '| b | short |',
            'tail',
        })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 1, 0 }) -- cursor off the table
        wrap.refresh(0)
        local grid = screen.line(4)
        assert.is_true(#grid > 2)
        assert.matches('^│ a%s+│ a fairly', grid[1])

        vim.api.nvim_win_set_cursor(0, { 4, 0 })
        local get_mode = vim.api.nvim_get_mode
        for _, mode in ipairs({ 'n', 'v', 'i' }) do
            vim.api.nvim_get_mode = function() return { mode = mode, blocking = false } end
            local ok, err = pcall(wrap.refresh, 0)
            vim.api.nvim_get_mode = get_mode
            assert(ok, err)
            local rows = screen.line(4)
            if mode == 'i' then
                assert.matches('^├', rows[#rows])
                assert.matches('^| a | a fairly', rows[1])
            else
                assert.are.same(grid, rows, mode)
            end
        end
    end)

    it('styles table cells, conceals markers, and keeps the grid aligned', function()
        wrap.setup({ left_pad = 0, right_pad = 0 })
        vim.api.nvim_buf_set_lines(0, 0, -1, false, {
            'prose',
            '| **Head** | Other |',
            '| :------- | :---- |',
            '| `code` cell | **bold** |',
            '',
        })
        vim.api.nvim_set_hl(0, '@markup.raw', { italic = true, cterm = { italic = true } })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 1, 0 }) -- cursor off the table
        wrap.refresh(0)

        local rows = {}
        for lnum = 1, 4 do vim.list_extend(rows, screen.line(lnum)) end
        table.remove(rows, 1) -- prose; its virtual line is the top border
        assert.are.same({
            '┌───────────┬───────┐',
            '│ Head      │ Other │',
            '├───────────┼───────┤',
            '│ code cell │ bold  │',
            '└───────────┴───────┘',
        }, rows)
        assert.are_not.equal(screen.attr('cell'), screen.attr('bold'))
        assert.are_not.equal(screen.attr('cell'), screen.attr('code'))
    end)

    it('accounts for a foreign inline insert in the wrap width', function()
        wrap.setup({ max_width = 30, left_pad = 0, right_pad = 0 })
        -- Short prose line: no markdown markers, so treesitter conceals nothing.
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'aaaa bbbb cccc', 'short' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 2, 0 }) -- cursor off line 1
        wrap.refresh(0)
        assert.are.same({ 'aaaa bbbb cccc' }, screen.line(1))

        -- A foreign-namespace inline icon consumes columns and forces a wrap.
        local foreign = vim.api.nvim_create_namespace('test_foreign_deco')
        vim.api.nvim_buf_set_extmark(0, foreign, 0, 0, {
            virt_text = { { string.rep('X', 20), 'Comment' } },
            virt_text_pos = 'inline',
        })
        wrap.refresh(0)
        assert.are.same({ string.rep('X', 20) .. 'aaaa bbbb', 'cccc' }, screen.line(1))
    end)

    it('accounts for a foreign conceal in the wrap width', function()
        wrap.setup({ max_width = 30, left_pad = 0, right_pad = 0 })
        local head = 'aaaa bbbb'
        local line = head .. string.rep(' cccc', 10)
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { line, 'short' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        wrap.refresh(0)
        assert.are.equal(2, #screen.line(1))

        -- Foreign conceal of the tail leaves 9 visible columns: no wrap.
        local foreign = vim.api.nvim_create_namespace('test_foreign_deco2')
        vim.api.nvim_buf_set_extmark(0, foreign, 0, #head, {
            end_col = #line, conceal = '',
        })
        wrap.refresh(0)
        assert.are.same({ head }, screen.line(1))
    end)

    it('picks up a foreign extmark from a same-event CursorMoved reaction, even when its own autocmd fires first (large-jump race)', function()
        -- Regression: wrap's refresh must run after a foreign plugin's scheduled
        -- CursorMoved decoration, even when wrap's autocmd fires first.
        wrap.setup({ max_width = 30, left_pad = 0, right_pad = 0 })
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'aaaa bbbb cccc', 'short' })
        vim.bo.filetype = 'markdown'
        vim.api.nvim_exec_autocmds('FileType', { pattern = 'markdown' })
        local buf = vim.api.nvim_get_current_buf()

        -- Flush pending refreshes so dedup doesn't swallow the CursorMoved below.
        vim.wait(50, function() return false end)

        local foreign_ns = vim.api.nvim_create_namespace('test_foreign_large_jump_deco')
        vim.api.nvim_create_autocmd('CursorMoved', {
            once = true,
            callback = function()
                vim.schedule(function()
                    pcall(vim.api.nvim_buf_set_extmark, buf, foreign_ns, 0, 0, {
                        virt_text = { { string.rep('X', 20) } }, virt_text_pos = 'inline',
                    })
                end)
            end,
        })

        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        vim.api.nvim_exec_autocmds('CursorMoved', {})
        vim.wait(200, function()
            return #vim.api.nvim_buf_get_extmarks(buf, own_ns, { 0, 0 }, { 0, -1 }, {}) > 0
        end)
        assert.are.same({ string.rep('X', 20) .. 'aaaa bbbb', 'cccc' }, screen.line(1))
    end)

    it('MarkdownWrapToggle flips the global flag', function()
        wrap.setup()
        assert.is_true(vim.g.markdown_visual_wrap_enabled)
        vim.cmd('MarkdownWrapToggle')
        assert.is_false(vim.g.markdown_visual_wrap_enabled)
        vim.cmd('MarkdownWrapToggle')
        assert.is_true(vim.g.markdown_visual_wrap_enabled)
    end)

    it('uses the header columns and keeps pipe-less rows and escaped ending pipes', function()
        local lines = {
            '| H1 | H2 |', '| --- | --- |', '| A | B | Extra |', 'SingleCell',
            [[| X | Ends \|]], '', 'After',
        }
        wrap.setup({ left_pad = 0, right_pad = 0 })
        vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
        vim.bo.filetype = 'markdown'
        vim.api.nvim_win_set_cursor(0, { #lines, 0 })
        wrap.refresh(0)

        assert.matches('^│%s*A%s*│%s*B%s*│$', screen.line(3)[1])
        assert.matches('^│%s*SingleCell%s*│%s*│$', screen.line(4)[1])
        assert.matches('^│%s*X%s*│%s*Ends |%s*│$', screen.line(5)[1])
        assert.same(lines, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it('draws a single-column table with either kind of closing delimiter', function()
        wrap.setup({ left_pad = 0, right_pad = 0 })
        vim.bo.filetype = 'markdown'
        for _, suffix in ipairs({ '', ' |' }) do
            vim.api.nvim_buf_set_lines(0, 0, -1, false, {
                '| Header' .. suffix, '| ---' .. suffix, [[| Ends with \|]] .. suffix, '', 'After',
            })
            vim.api.nvim_win_set_cursor(0, { 5, 0 })
            wrap.refresh(0)
            assert.matches('^│%s*Ends with |%s*│$', screen.line(3)[1], nil, suffix)
        end
    end)
end)

describe('wrap table border fade', function()
    local wrap = require('nvim_config.rendermark.wrap')
    local function border_fg()
        return vim.api.nvim_get_hl(0, { name = 'RendermarkTableBorder' }).fg
    end

    it('defaults to 0.5 and follows table_border_fade', function()
        vim.api.nvim_set_hl(0, 'Normal', { fg = 0xffffff, bg = 0x000000 })
        wrap.setup({})
        assert.are.equal(0x808080, border_fg())
        wrap.setup({ table_border_fade = 0 })
        assert.are.equal(0xffffff, border_fg())
        wrap.setup({ table_border_fade = 1 })
        assert.are.equal(0x000000, border_fg())
    end)
end)
