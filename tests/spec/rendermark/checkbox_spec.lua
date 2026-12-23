local checkbox = require('nvim_config.rendermark.checkbox')

describe('rendermark/checkbox.lua list edits', function()
    local buf, previous

    before_each(function()
        previous = vim.api.nvim_get_current_buf()
        buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_set_current_buf(buf)
        checkbox.setup()
    end)

    after_each(function()
        vim.api.nvim_set_current_buf(previous)
        vim.api.nvim_buf_delete(buf, { force = true })
        vim.api.nvim_del_augroup_by_name('rendermark_checkbox')
    end)

    local function toggle(lines, first, last)
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.api.nvim_buf_set_mark(buf, '<', first or 1, 0, {})
        vim.api.nvim_buf_set_mark(buf, '>', last or #lines, 0, {})
        checkbox.toggle_visual()
        return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    end

    it('toggles checked and unchecked markers while preserving indentation and content', function()
        assert.are.same({ '  - [x] 한글', '* [ ] done', '+ [ ] upper' },
            toggle({ '  - [ ] 한글', '* [x] done', '+ [X] upper' }))
    end)

    it('adds an unchecked box to bullet and numbered items and leaves prose unchanged', function()
        assert.are.same({ '- [ ] plain', '12. [ ] numbered', '3) [ ] item', '# heading', 'prose' },
            toggle({ '- plain', '12. numbered', '3) item', '# heading', 'prose' }))
    end)

    it('edits only the visual range', function()
        assert.are.same({ '- first', '- [x] second', '- third' },
            toggle({ '- first', '- [ ] second', '- third' }, 2, 2))
    end)

    it('adds a checkbox before a one-letter link without changing the label', function()
        assert.are.same({ '- [ ] [A](notes.md)', '- [ ] [x](notes.md)' },
            toggle({ '- [A](notes.md)', '- [x](notes.md)' }))
    end)

    it('leaves list-shaped code untouched while toggling prose lists', function()
        assert.are.same({ '```md', '- literal', '```', '', '- [ ] plain', '', 'prose', '', '    - indented' },
            toggle({ '```md', '- literal', '```', '', '- plain', '', 'prose', '', '    - indented' }))
    end)

    it('leaves thematic breaks untouched while toggling list items', function()
        assert.are.same({ '- - -', '', '* * *', '', '> - - -', '', '- [ ] item' },
            toggle({ '- - -', '', '* * *', '', '> - - -', '', '- item' }))
    end)

    it('leaves YAML front matter untouched while toggling body items', function()
        assert.are.same({ '---', 'tags:', '- alpha', '---', '', '- [ ] item' },
            toggle({ '---', 'tags:', '- alpha', '---', '', '- item' }))
    end)

    it('leaves HTML comments untouched while toggling the lists around them', function()
        assert.are.same({ '- [ ] item', '  <!--', '  - nested', '', '  - [ ] task', '  -->', '- [ ] after' },
            toggle({ '- item', '  <!--', '  - nested', '', '  - [ ] task', '  -->', '- after' }))
        assert.are.same({ '> <!--', '> - quoted', '> -->', '> - [ ] after' },
            toggle({ '> <!--', '> - quoted', '> -->', '> - after' }))
    end)

    it('leaves only the comment part of another HTML block untouched', function()
        assert.are.same({ '<details title="<!--">', '- [ ] before', '<!--', '- hidden', '-->', '- [ ] after', '</details>' },
            toggle({ '<details title="<!--">', '- before', '<!--', '- hidden', '-->', '- after', '</details>' }))
    end)

    it('preserves single-character custom checkbox states', function()
        local lines = { '- [-] cancelled', '- [?] question', '- [✓] done' }
        assert.are.same(lines, toggle(lines))
    end)

    it('toggles blocks that include the list prefix or any checkbox column', function()
        vim.bo[buf].filetype = 'markdown'
        local function check(input, keys, expected)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, input)
            vim.api.nvim_win_set_cursor(0, { 1, 0 })
            vim.api.nvim_feedkeys(vim.keycode(keys .. '<C-Space>'), 'x', false)
            assert.are.same(expected, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
        end
        local unchecked, checked = { '- [ ] task', '- [ ] second' }, { '- [x] task', '- [x] second' }
        check(unchecked, '<C-v>j', checked)
        check(unchecked, '4|<C-v>j', checked)
        check(unchecked, '3|<C-v>jll', checked)
        check({ '- task', '- second' }, '<C-v>j', unchecked)
        check(unchecked, '7|<C-v>j', unchecked)
        check(unchecked, 'Vj', checked)
    end)

    it('toggles a nested quoted task through the normal-mode mapping', function()
        vim.bo[buf].filetype = 'markdown'
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '> > - [ ] quoted' })
        vim.fn.maparg('<C-Space>', 'n', false, true).callback()
        assert.are.equal('> > - [x] quoted', vim.api.nvim_get_current_line())
    end)

    it('warns without editing or throwing in a nonmodifiable buffer', function()
        vim.bo[buf].filetype = 'markdown'
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '- [ ] todo' })
        vim.bo[buf].modifiable = false
        assert.has_no.errors(vim.fn.maparg('<C-Space>', 'n', false, true).callback)
        assert.are.equal('- [ ] todo', vim.api.nvim_get_current_line())
    end)

    it('installs a normal-mode callback for Markdown but does not map plain text', function()
        vim.bo[buf].filetype = 'text'
        assert.are.equal('', vim.fn.maparg('<C-Space>', 'n'))
        vim.bo[buf].filetype = 'markdown'
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '- [ ] mapped' })
        vim.fn.maparg('<C-Space>', 'n', false, true).callback()
        assert.are.equal('- [x] mapped', vim.api.nvim_get_current_line())
    end)
end)
