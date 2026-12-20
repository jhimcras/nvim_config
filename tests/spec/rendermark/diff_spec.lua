local api = vim.api
local H = require('tests.spec.rendermark.image.helpers')

describe('Markdown diff', function()
    local render, image, buf, normal, compare, dir, store
    local old_img, old_backend

    before_each(function()
        old_img, old_backend = package.loaded['neopp.img'], _G.__rendermark_image_backend
        _G.__rendermark_image_backend = nil
        store = {}
        package.loaded['neopp.img'] = {
            set = function(id, path) store[id] = path end,
            del = function(id) store[id] = nil end,
        }
        dir = vim.fn.tempname()
        vim.fn.mkdir(dir, 'p')
        local file = assert(io.open(dir .. '/image.png', 'wb'))
        file:write('\137PNG\r\n\026\n' .. string.char(0, 0, 0, 13) .. 'IHDR'
            .. string.char(0, 0, 0, 160, 0, 0, 0, 80))
        file:close()
        api.nvim_set_option_value('columns', 130, {})
        render = require('nvim_config.rendermark')
        image = require('nvim_config.rendermark.image')
        render.setup({ max_width = 30, diagram = { preview = { auto = true } } })
        image.set_diagram_source(H.fence_source({ status = 'ready', path = dir .. '/image.png' }))
        vim.cmd('tabnew')
        normal, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
        api.nvim_buf_set_name(buf, dir .. '/doc.md')
        api.nvim_buf_set_lines(buf, 0, -1, false, {
            '# Title', string.rep('long text ', 20),
            '| First | Second |', '| --- | --- |', '| one | two |',
            '![image](image.png)', 'before', '```plantuml', 'a -> b', '```', 'after',
        })
        vim.bo[buf].filetype = 'markdown'
        api.nvim_win_set_cursor(normal, { 11, 0 })
        render.refresh(normal)
    end)

    after_each(function()
        vim.cmd('tabclose!')
        api.nvim_buf_delete(buf, { force = true })
        image.clear_diagram_source()
        package.loaded['neopp.img'], _G.__rendermark_image_backend = old_img, old_backend
        vim.fn.delete(dir, 'rf')
    end)

    local function diff_command(win, command)
        api.nvim_win_call(win, function()
            vim.cmd(command)
            -- Neovim suppresses OptionSet while executing startup commands.
            api.nvim_exec_autocmds('OptionSet', { pattern = 'diff' })
        end)
    end

    local function sync()
        vim.wait(40)
        image.send_images()
        vim.wait(40)
        image.send_images()
    end

    local function image_count(win)
        local count = 0
        for id in pairs(store) do
            if id:find(':win:' .. win .. ':', 1, true) then count = count + 1 end
        end
        return count
    end

    it('keeps source rows in the diff while rendering the same buffer in a regular split', function()
        vim.cmd('vsplit')
        compare = api.nvim_get_current_win()
        diff_command(compare, 'diffthis')
        sync()
        assert.is_false(vim.wo[compare].wrap)
        assert.equals(0, vim.wo[compare].conceallevel)
        assert.equals(0, api.nvim_win_text_height(compare, {}).fill)
        assert.equals(11, api.nvim_win_text_height(compare, {}).all)
        assert.is_true(api.nvim_win_text_height(normal, {}).fill > 0)
        assert.equals(0, image_count(compare))
        assert.equals(2, image_count(normal))
        assert.is_false(require('nvim_config.rendermark.html').toggle())

        diff_command(normal, 'diffthis')
        sync()
        assert.equals(0, api.nvim_win_text_height(normal, {}).fill)
        assert.same({}, store)

        diff_command(compare, 'diffoff!')
        sync()
        assert.is_true(api.nvim_win_text_height(compare, {}).fill > 0)
        assert.equals(2, image_count(compare))
    end)
    it('closes an active diagram preview and keeps matching diff rows aligned', function()
        local function preview_count()
            local count = 0
            for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
                if vim.w[win].rendermark_diagram_preview_source then count = count + 1 end
            end
            return count
        end

        api.nvim_win_set_cursor(normal, { 9, 0 })
        sync()
        assert.equals(1, preview_count())

        local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
        lines[6] = '![different](missing.png)'
        lines[9] = 'b -> c'
        vim.fn.writefile(lines, dir .. '/other.md')
        diff_command(normal, 'vertical diffsplit ' .. vim.fn.fnameescape(dir .. '/other.md'))
        compare = api.nvim_get_current_win()
        vim.bo.filetype = 'markdown'
        sync()
        assert.same({}, store)
        assert.equals(0, preview_count())
        assert.equals(0, api.nvim_win_text_height(compare, {}).fill)
        assert.equals(0, api.nvim_win_text_height(normal, {}).fill)
        api.nvim_win_call(normal, function() vim.cmd('normal! zRggzt') end)
        api.nvim_win_call(compare, function() vim.cmd('normal! zRggzt') end)
        vim.cmd('syncbind')
        assert.equals(vim.fn.screenpos(normal, 11, 1).row, vim.fn.screenpos(compare, 11, 1).row)
        assert.is_true(vim.fn.screenpos(compare, 11, 1).row > 0)
    end)

end)
