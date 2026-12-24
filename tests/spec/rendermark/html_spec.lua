local html = require('nvim_config.rendermark.html')
local wrap = require('nvim_config.rendermark.wrap')
local screen = dofile('tests/spec/rendermark/helpers.lua')
local ns = vim.api.nvim_create_namespace('rendermark_html')

local function marks(row)
    return vim.api.nvim_buf_get_extmarks(0, ns, { row, 0 }, { row, -1 }, { details = true })
end

local function has(row, pred)
    for _, item in ipairs(marks(row)) do
        if pred(item[4]) then return item[4] end
    end
end

local function render(lines, cursor)
    vim.cmd('enew!')
    vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
    vim.bo.filetype = 'markdown'
    vim.api.nvim_win_set_cursor(0, { cursor or #lines, 0 })
    html.refresh(0, (cursor or #lines) - 1)
end

local function label(row)
    return has(row, function(d) return d.virt_text_pos == 'inline' end)
end

-- Drawn screen rows of the first line, with the whole renderer.
local function shown(lines)
    wrap.setup({ left_pad = 0, right_pad = 0 })
    render(lines)
    wrap.apply(0)
    wrap.refresh(0)
    return screen.line(1)
end

describe('rendermark HTML', function()
    after_each(function()
        pcall(vim.api.nvim_del_augroup_by_name, 'markdown_visual_wrap')
        wrap.disable(0)
    end)

    it('collapses details under its summary and toggles it', function()
        html.setup()
        render({ '<details>', '<summary>Notes</summary>', 'body', '</details>', 'after' })
        local title = label(0)
        assert.equals('▶ Notes', vim.trim(title.virt_text[1][1]))
        assert.is_truthy(has(2, function(d) return d.conceal_lines == '' end))
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        assert.is_true(html.toggle())
        assert.is_nil(has(2, function(d) return d.conceal_lines == '' end))
        local summary_tags = 0
        for _, item in ipairs(marks(1)) do
            if item[4].conceal == '' then summary_tags = summary_tags + 1 end
        end
        assert.equals(2, summary_tags)
        assert.is_truthy(has(3, function(d) return d.conceal == '' end))
        assert.equals('▼', vim.trim(label(0).virt_text[1][1]))
    end)

    it('collapses and toggles details in quotes and list items', function()
        render({ '> <details>', '> <summary>Quote</summary>', '> inside', '> </details>', '',
            '- <details>', '  <summary>List</summary>', '  inside', '  </details>', '', 'tail' })
        for _, opener in ipairs({ 0, 5 }) do
            assert.is_truthy(label(opener))
            assert.is_true(html.is_hidden(0, opener + 2))
            vim.api.nvim_win_set_cursor(0, { opener + 1, 0 })
            assert.is_true(html.toggle())
            assert.is_false(html.is_hidden(0, opener + 2))
        end
    end)

    it('returns the cursor to the summary when collapsing from the body', function()
        render({ '<details open>', '<summary>Notes</summary>', 'body', '</details>', 'after' }, 3)
        assert.is_true(html.toggle())
        assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(0))
        assert.is_true(html.is_hidden(0, 2))
    end)

    it('keeps an opened block expanded after inserting lines above it', function()
        render({ '<details>', '<summary>Notes</summary>', 'body', '</details>' })
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        html.toggle()
        vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'intro' })
        html.refresh(0, 0)
        assert.is_nil(has(3, function(d) return d.conceal_lines == '' end))
        assert.equals('▼', vim.trim(label(1).virt_text[1][1]))
    end)

    it('honors the open attribute and a later manual collapse', function()
        render({ '<details open>', 'body', '</details>' })
        assert.is_nil(has(1, function(d) return d.conceal_lines == '' end))
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        html.toggle()
        vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'intro' })
        html.refresh(0, 0)
        assert.is_truthy(has(2, function(d) return d.conceal_lines == '' end))
    end)

    it('conceals style tags and highlights their contents', function()
        render({ '<mark>gold</mark> <u>under</u> <s>old</s> <del>gone</del>' })
        for _, group in ipairs({ 'RendermarkHtmlMark', 'RendermarkHtmlUnderline',
            'RendermarkHtmlStrike' }) do
            assert.is_truthy(has(0, function(d) return d.hl_group == group end))
        end
        local concealed = 0
        for _, item in ipairs(marks(0)) do
            if item[4].conceal == '' then concealed = concealed + 1 end
        end
        assert.equals(8, concealed)
    end)

    it('turns br into a display row and leaves code fences literal', function()
        assert.same({ 'before', 'after' }, shown({ 'before<br>after', '```html', '<mark>literal</mark>', '```' }))
        assert.is_nil(has(2, function(d) return d.conceal == '' end))
    end)

    it('turns br into a display row right after quoted code', function()
        for _, code in ipairs({ { '> ```lua', '> x<br>y', '> ```' }, { '> - ```lua', '>   x<br>y', '>   ```' } }) do
            local lines = vim.list_extend(vim.deepcopy(code), { '> first<br>second', '', 'end' })
            shown(lines)
            local quoted = screen.line(4)
            assert.equals(2, #quoted)
            assert.matches('first$', quoted[1])
            assert.matches('second$', quoted[2])
            assert.matches('x<br>y', screen.line(2)[1])
        end
    end)

    it('keeps styling on the display row after br', function()
        assert.same({ 'before', 'after' }, shown({ '<mark>before<br>after</mark>', 'tail' }))
        assert.equals(screen.attr('before'), screen.attr('after'))
        assert.are_not.equal(screen.attr('tail'), screen.attr('after'))
    end)

    it('leaves fenced HTML inside details literal', function()
        render({ '<details open>', '<summary>Notes</summary>', '```html',
            '<mark>literal</mark>', '```', '</details>' })
        assert.is_nil(has(3, function(d) return d.conceal == '' end))
    end)

    it('leaves HTML literal across a code span and renders tags after it', function()
        render({ 'Before `literal', '<mark>example</mark><br>` <u>real</u><br>after', 'End' })
        for _, item in ipairs(marks(1)) do
            if item[4].conceal or item[4].hl_group then
                assert.is_true(item[3] >= #'<mark>example</mark><br>`')
            end
        end
        assert.is_truthy(has(1, function(d) return d.hl_group == 'RendermarkHtmlUnderline' end))
        shown({ 'Before `literal', '<mark>example</mark><br>` <u>real</u><br>after', 'End' })
        assert.same({ '<mark>example</mark><br> real', 'after' }, screen.line(2))
    end)

    it('leaves inline code tags literal', function()
        render({ '`<mark>literal</mark>` <mark>real</mark>' })
        local concealed = 0
        for _, item in ipairs(marks(0)) do
            if item[4].conceal == '' then concealed = concealed + 1 end
        end
        assert.equals(2, concealed)
    end)

    it('uses exact, case-insensitive details tags and attribute names', function()
        render({ '<DETAILS data-open="yes" title="a>b">', '<SUMMARY>Title</SUMMARY>',
            '<details-widget>', 'body', '</details-widget>', '</DETAILS>', 'tail' }, 1)
        assert.equals('▶ Title', vim.trim(has(0, function(d) return d.virt_text ~= nil end).virt_text[1][1]))
        assert.is_true(html.is_hidden(0, 4))
        assert.is_true(html.toggle())
        assert.is_false(html.is_hidden(0, 4))

        render({ '<details OPEN>', 'body', '</details>' }, 1)
        assert.is_false(html.is_hidden(0, 1))
    end)

    it('honors edits to the open attribute', function()
        render({ '<details>', 'body', '</details>' })
        assert.is_true(html.is_hidden(0, 1))
        vim.api.nvim_buf_set_text(0, 0, 8, 0, 8, { ' open' })
        html.refresh(0, 2)
        assert.is_false(html.is_hidden(0, 1))
        vim.api.nvim_buf_set_text(0, 0, 8, 0, 13, { '' })
        html.refresh(0, 2)
        assert.is_true(html.is_hidden(0, 1))
    end)

    it('shows the text of a multiline summary and ignores summary syntax in fences', function()
        render({ '<details>', '<summary>', '<u>First</u>', 'second', '</summary>',
            '```html', '<summary>literal</summary>', '```', '</details>', 'tail' }, 1)
        local title = has(0, function(d) return d.virt_text ~= nil end)
        assert.equals('▶ First second', vim.trim(title.virt_text[1][1]))
        assert.is_true(html.toggle())
        assert.is_nil(has(6, function(d) return d.conceal == '' end))
    end)

    it('collapses and expands a details block contained in one source row', function()
        render({ '<details><summary>Title</summary>body</details>', 'tail' }, 1)
        assert.equals('▶ Title', vim.trim(label(0).virt_text[1][1]))
        assert.is_true(html.toggle())
        html.refresh(0, 1)
        assert.equals('▼ ', has(0, function(d) return d.virt_text_pos == 'inline' end).virt_text[1][1])
        local hidden = {}
        for _, mark in ipairs(marks(0)) do
            if mark[4].conceal == '' then
                hidden[#hidden + 1] = mark[3]
            end
        end
        assert.same({ 0, 9, 23, 37 }, hidden)
    end)

    it('keeps the closing row of a collapsed block only for text after it', function()
        local function hidden(lines)
            render(vim.list_extend(lines, { '', 'tail' }))
            local rows = {}
            for row = 0, #lines - 3 do rows[#rows + 1] = html.is_hidden(0, row) end
            return rows
        end
        assert.same({ false, true, false }, hidden({ '<details>', 'body', 'more</details> after' }))
        assert.is_true(html.is_concealed(0, 2, 13))
        assert.is_false(html.is_concealed(0, 2, 14))
        assert.same({ false, true, true }, hidden({ '<details>', 'body', '</details> \t' }))
        assert.same({ false, false }, hidden({ '<details>', '</details> after' }))
        -- An inner block whose row holds only the closing tag of the outer one.
        assert.same({ false, false, true }, hidden({ '<details open>', '<details>', '</details></details>' }))
        -- A collapsed outer block hides the text after the inner one.
        assert.same({ false, true, true, true },
            hidden({ '<details>', '<details>', '</details> inner', '</details>' }))
    end)

    it('starts a block after a closing tag or a checkbox but not after text', function()
        local function labels(line)
            render({ line, '', 'tail' })
            local out = {}
            for _, item in ipairs(marks(0)) do
                if item[4].virt_text_pos == 'inline' then out[#out + 1] = item[4].virt_text[1][1] end
            end
            return out
        end
        local block = '<details><summary>%s</summary>x</details>'
        assert.same({ '▶ A', '▶ B' }, labels(block:format('A') .. ' ' .. block:format('B')))
        assert.same({ '▶ A' }, labels(block:format('A') .. ' text ' .. block:format('B')))
        assert.same({ '▶ A' }, labels('- [ ] ' .. block:format('A')))
        assert.same({ '▶ A' }, labels('2) [X] ' .. block:format('A')))
        assert.same({}, labels('[ ] ' .. block:format('A')))
        assert.same({}, labels('- [ ]' .. block:format('A')))
    end)

    it('keeps the state of blocks that open on one row after an edit above', function()
        render({ '<details><summary>Outer</summary><details><summary>Inner</summary>', 'body', '</details>',
            '</details>', '', 'tail' }, 1)
        assert.equals('▶ Outer', vim.trim(label(0).virt_text[1][1]))
        assert.is_true(html.toggle())
        assert.is_true(html.is_hidden(0, 1))
        assert.is_false(html.is_hidden(0, 3))
        vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'inserted' })
        html.refresh(0, 6)
        assert.is_true(html.is_hidden(0, 2))
        assert.is_false(html.is_hidden(0, 4))
    end)

    it('splits only br elements and preserves Markdown code and link display in the tail', function()
        assert.same({ 'start', 'A<br>B', 'Label<br-widget>tail' },
            shown({ 'start<br class="a>b">`A<br>B`<br id="x">[Label](notes.md)<br-widget>tail', 'end' }))
        for _, line in ipairs({ 'start<!-- <br> -->tail', '[Label](notes.md "alpha<br>beta")' }) do
            assert.equals(1, #shown({ line, 'end' }))
        end
    end)

    it('leaves escaped and literal HTML tags unstyled', function()
        render({ [[\<mark>escaped\</mark> ` ``<u>literal</u>`` <mark title="a>b">Styled</mark>]], 'end' })
        local concealed = {}
        for _, mark in ipairs(marks(0)) do
            if mark[4].conceal == '' then
                concealed[#concealed + 1] = vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]
                    :sub(mark[3] + 1, mark[4].end_col)
            end
        end
        assert.same({ '<mark title="a>b">', '</mark>' }, concealed)
        render({ [[\` A <u>Word</u> ` <span title="</u>">text</span>]], 'end' })
        assert.is_truthy(has(0, function(d) return d.hl_group == 'RendermarkHtmlUnderline' end))
        assert.equals(3, #marks(0))
    end)

    it('combines virtual-row styles and preserves nested and multiline ranges', function()
        render({ '<s>Alpha <s>Beta</s> Gamma<br><u>both', 'next</u></s>', 'end' })
        local outer = has(0, function(d) return d.hl_group == 'RendermarkHtmlStrike' and d.end_col > 25 end)
        assert.is_truthy(outer)
        local groups = {}
        for _, item in ipairs(marks(0)) do
            local d = item[4]
            if d.hl_group and item[3] <= 33 and d.end_col >= 37 then groups[d.hl_group] = true end
        end
        assert.same({ RendermarkHtmlStrike = true, RendermarkHtmlUnderline = true }, groups)
        assert.is_truthy(has(1, function(d) return d.hl_group == 'RendermarkHtmlUnderline' end))
    end)

    it('renders HTML inside table cells without folding or breaking the grid', function()
        shown({ '| Kind | Value |', '| --- | --- |',
            '| <details><summary>Title</summary> body</details> | <mark>hot</mark><br><u>under</u> <s>old</s> <del>gone</del> |',
            'tail' })
        local rows = screen.line(3)
        assert.is_true(#rows >= 3)
        assert.is_truthy(rows[1]:find('Title body', 1, true))
        assert.is_truthy(rows[1]:find('hot', 1, true))
        assert.is_falsy(rows[1]:find('under', 1, true))
        assert.is_truthy(rows[2]:find('under', 1, true))
        for _, row in ipairs(rows) do
            assert.is_falsy(row:find('<details>', 1, true))
            assert.is_falsy(row:find('<summary>', 1, true))
            assert.is_falsy(row:find('<br>', 1, true))
            assert.equals(vim.fn.strdisplaywidth(rows[1]), vim.fn.strdisplaywidth(row))
        end
        for _, text in ipairs({ 'hot', 'under', 'old' }) do
            assert.are_not.equal(screen.attr('body'), screen.attr(text), text)
        end
        assert.is_nil(has(2, function(d) return d.conceal_lines == '' end))
    end)

    it('paints only visible segments and refreshes them without an edit', function()
        render({ '<mark>first</mark>', '<u>second</u>', '<details><summary>T</summary>x</details>', 'tail' }, 4)
        html.refresh(0, 3, { { 0, 1 } })
        assert.is_truthy(has(0, function(d) return d.hl_group == 'RendermarkHtmlMark' end))
        assert.equals(0, #marks(1))
        assert.equals(0, #marks(2))
        html.refresh(0, 3, { { 1, 3 } })
        assert.equals(0, #marks(0))
        assert.is_truthy(has(1, function(d) return d.hl_group == 'RendermarkHtmlUnderline' end))
        assert.equals('▶ T', label(2).virt_text[1][1])
        html.refresh(0, 2, { { 1, 3 } }) -- the cursor row shows its source before the label
        assert.is_nil(has(2, function(d) return d.conceal ~= nil end))
        assert.equals(' ▶ T', label(2).virt_text[1][1])
        html.refresh(0, 1, { { 1, 3 } })
        assert.is_truthy(has(2, function(d) return d.conceal ~= nil end))
    end)

    it('reads the full buffer once and skips the parser for plain text', function()
        render({ 'plain', 'text' })
        local get_lines, get_parser = vim.api.nvim_buf_get_lines, vim.treesitter.get_parser
        local reads, parses = 0, 0
        vim.api.nvim_buf_get_lines = function(buf, first, last, strict)
            if first == 0 and last == -1 then reads = reads + 1 end
            return get_lines(buf, first, last, strict)
        end
        vim.treesitter.get_parser = function(...)
            parses = parses + 1
            return get_parser(...)
        end
        vim.api.nvim_buf_set_lines(0, 0, 1, false, { 'edited' })
        local ok, err = pcall(html.refresh, 0, 0, { { 0, 2 } })
        vim.api.nvim_buf_get_lines, vim.treesitter.get_parser = get_lines, get_parser
        assert.is_true(ok, err)
        assert.equals(1, reads)
        assert.equals(0, parses)
    end)

    it('keeps offscreen table breaks available without painting them', function()
        render({ '| Kind | Value |', '| --- | --- |',
            '| text | `literal<br>` real<br>tail |', 'after' })
        html.refresh(0, 3, { { 0, 1 } })
        local breaks = html.table_breaks(0, 2)
        assert.is_truthy(breaks)
        local count = 0
        for _ in pairs(breaks) do count = count + 1 end
        assert.equals(1, count)
        assert.equals(0, #marks(2))
    end)

    it('keeps details concealed offscreen while painting its label on demand', function()
        render({ '<details>', '<summary>Notes</summary>', 'body', '</details>', 'after' })
        html.refresh(0, 4, { { 4, 5 } })
        assert.equals(0, #marks(0))
        assert.is_true(html.is_hidden(0, 2))
        assert.is_truthy(has(2, function(d) return d.conceal_lines == '' end))
        html.refresh(0, 4, { { 0, 1 } })
        assert.is_truthy(label(0))
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'plain' })
        html.refresh(0, 0, { { 0, 1 } })
        assert.equals(0, #marks(0))
        assert.is_false(html.is_hidden(0, 0))
    end)

    it('skips concealed rows when moving down and up', function()
        render({ '<details>', '<summary>Notes</summary>', 'body', '</details>', 'after' }, 1)
        local win = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_cursor(win, { 2, 0 })
        assert.is_true(html.skip_hidden(win, 1))
        assert.equals(5, vim.fn.line('.'))
        vim.api.nvim_win_set_cursor(win, { 4, 0 })
        assert.is_true(html.skip_hidden(win, 5))
        assert.equals(1, vim.fn.line('.'))
    end)
end)
