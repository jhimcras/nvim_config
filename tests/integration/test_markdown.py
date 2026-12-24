import re
import time

from tmux_case import TmuxCase


class Markdown(TmuxCase):
    def open_wrap_table(self):
        self.file('wrap.md', '| H1 | H2 |\n| --- | --- |\n| A | B |\n\n' + 'long ' * 80 + 'tail\n')
        self.command('edit wrap.md')
        self.keys('G')
        self.wait_screen('├')

    def test_wrap_disables_table_from_another_buffer(self):
        self.open_wrap_table()
        self.command('vnew side.txt')
        self.command('MarkdownWrapToggle')
        self.keys('C-w', 'p')
        self.wait_screen('| H1 | H2 |')
        self.assertNotIn('├', self.screen())
        self.assertFalse(self.lua("return vim.b.markdown_visual_wrap"))
        self.assertTrue(self.lua("return require('nvim_config.rendermark.wrap').table_row("
                                 "vim.api.nvim_get_current_buf(), 2) == nil"))

    def test_wrap_restores_options_and_table_on_filetype_change(self):
        self.open_wrap_table()
        self.command('MarkdownWrapToggle')
        self.command('setlocal wrap linebreak breakindent statuscolumn=ORIGINAL')
        self.command('MarkdownWrapToggle')
        self.wait_screen('├')
        self.command('setlocal filetype=text')
        self.wait_screen('| H1 | H2 |')
        self.assertNotIn('├', self.screen())
        self.assertEqual([True, True, True, 'ORIGINAL'],
                         self.lua('return {vim.wo.wrap, vim.wo.linebreak, vim.wo.breakindent, vim.wo.statuscolumn}'))

    def test_wrap_toggle_restores_native_linebreak_and_indent(self):
        self.open_wrap_table()
        self.command('MarkdownWrapToggle')
        self.command('setlocal wrap linebreak breakindent')
        self.command('MarkdownWrapToggle')
        self.wait_screen('├')
        self.command('MarkdownWrapToggle')
        self.assertEqual([True, True, True],
                         self.lua('return {vim.wo.wrap, vim.wo.linebreak, vim.wo.breakindent}'))

    def test_wrap_preserves_the_other_split_when_moving_to_the_line_end(self):
        self.open_wrap_table()
        self.command('rightbelow vsplit')
        self.keys('$')
        self.wait_lua('return vim.fn.col(".") > 400', True)
        self.assertEqual(0, self.lua('return vim.fn.winsaveview().leftcol'))
        left = '\n'.join(line[:55] for line in self.screen().splitlines())
        self.assertIn('│ H1', left)
        self.assertIn('├', left)

    def test_wrap_uses_native_wrap_in_a_narrow_window(self):
        self.file('narrow.md', 'start ' + 'word ' * 17 + 'END\n')
        self.command('rightbelow 19vsplit narrow.md')
        self.wait_lua('return vim.api.nvim_win_get_width(0)', 19)
        self.wait_lua('return vim.wo.wrap', True)
        self.wait_screen('END')

    def test_quoted_table_has_two_columns(self):
        self.file('quoted.md', '> | H1 | H2 |\n> | --- | --- |\n> | A | B |\n\nAfter\n')
        self.command('edit quoted.md')
        self.keys('G')
        self.wait_screen('▎ │ H1')
        self.assertRegex(self.screen(), r'▎ │\s+A\s+│\s+B\s+│')

    def test_thematic_break_render_and_cursor_source(self):
        self.file('rule.md', 'top\n\n' + '- ' * 130 + '\n\nbottom\n')
        self.command('edit rule.md')
        self.keys('G')
        self.wait_screen('────────')
        self.assertNotIn('- - -', self.screen())
        self.keys('3', 'G')
        self.wait_screen('- - -')
        self.assertNotIn('────────', self.screen())

    def test_za_preserves_native_fold_priority_and_error(self):
        self.file('details.md', 'top\n\n<details open>\n<summary>S</summary>\n\nf1\nf2\nf3\n\n</details>\n\nend\n')
        self.command('edit details.md')
        self.keys('6', 'G', 'z', 'f', '2', 'j')
        self.wait_lua('return vim.fn.foldclosed(6)', 6)
        self.keys('z', 'a')
        self.wait_lua('return vim.fn.foldclosed(6)', -1)
        self.wait_screen('f3')
        self.keys('g', 'g', 'z', 'a')
        self.wait_screen('E490:')
        self.assertNotIn('stack traceback', self.screen())
        self.assertEqual('E490: No fold found', self.lua('local message = vim.v.errmsg; vim.v.errmsg = ""; return message'))

    def test_closed_fold_suppresses_table_overlay(self):
        self.file('fold.md', 'top\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nafter\n')
        self.command('edit fold.md')
        self.wait_screen('│ a │ b │')
        self.keys('3', 'G', 'z', 'f', '2', 'j', 'g', 'g')
        self.wait_lua('return vim.fn.foldclosed(3)', 3)
        self.wait_screen('| a | b |')
        self.assertNotIn('│ a │ b │', self.screen())

    def test_gi_reveals_last_insert_in_closed_details(self):
        self.file('details.md', 'top\n\n<details>\n<summary>S</summary>\nbeta\n</details>\n\nend\n')
        self.command('edit details.md')
        self.keys('3', 'G', 'z', 'a', '5', 'G', 'A', 'x', 'Escape')
        self.wait_screen('betax')
        self.keys('3', 'G', 'z', 'a', 'G', 'g', 'i', 'Z', 'Z', 'Escape')
        self.wait_screen('betaxZZ')
        self.assertEqual('<details>', self.lua('return vim.fn.getline(3)'))

    def test_open_line_reveals_details_before_inserting(self):
        self.file('details.md', 'top\n\n<details>\n<summary>S</summary>\nbeta\n</details>\n\nend\n')
        self.command('edit details.md')
        self.wait_screen('▶ S')
        self.keys('3', 'G', 'o', 'X', 'Escape')
        self.wait_screen('beta')
        self.assertEqual('X', self.lua('return vim.fn.getline(4)'))

    def test_long_code_line_stays_on_one_row_and_follows_the_cursor(self):
        self.file('code.md', '```lua\nSTART' + 'x' * 180 + 'END\n```\n\nafter\n')
        self.command('edit code.md')
        rows = 'return vim.fn.screenpos(0, 3, 1).row - vim.fn.screenpos(0, 2, 1).row'
        self.keys('G')
        self.wait_screen('x…')
        self.assertEqual(1, self.lua(rows))
        self.keys('2', 'G', '$')
        self.wait_screen('xEND')
        self.assertNotIn('START', self.screen())
        self.assertEqual(1, self.lua(rows))
        self.keys('A', 'typed')
        self.wait_screen('ENDtyped')
        self.assertEqual(1, self.lua(rows))
        self.keys('Escape', '0')
        self.wait_screen('START')
        self.assertEqual(1, self.lua(rows))

    def test_long_details_title_wraps_to_continuation_rows(self):
        self.file('details.md', 'top\n\n<details>\n<summary>' + 'long ' * 40
                  + 'SUMMARY_END</summary>\nbody\n</details>\n\nend\n')
        self.command('edit details.md')
        self.keys('G')
        self.wait_screen('SUMMARY_END')
        self.assertIn('▶ long', self.screen())

    def test_fold_commands_open_and_close_details(self):
        self.file('details.md', 'top\n\n<details>\n<summary>S</summary>\nfirst\n</details>\n\n'
                  '<details>\n<summary>T</summary>\nsecond\n</details>\n\nend\n')
        self.command('edit details.md')
        self.keys('3', 'G', 'z', 'o')
        self.wait_screen('first')
        self.keys('z', 'c')
        self.wait_screen('▶ S')
        self.assertNotIn('first', self.screen())
        self.keys('z', 'R')
        self.wait_screen('second')
        self.assertIn('first', self.screen())

    def test_markdown_does_not_start_an_lsp_client(self):
        # core excludes external LSP processes even when the host has mdloom.
        self.file('plain.md', '# title\n\ntext\n')
        self.command('edit plain.md')
        self.wait_lua('return vim.bo.filetype', 'markdown')
        self.assertEqual('', self.lua("return table.concat(vim.tbl_map(function(c) return c.name end, vim.lsp.get_clients()), ',')"))

    def test_search_reveals_matches_inside_collapsed_details(self):
        self.file('details.md', 'Before\n\n<details>\n<summary>More information</summary>\n'
                                'uniqueword\n</details>\n\nAfter\n')
        self.command('edit details.md')
        self.wait_screen('▶ More information')
        self.assertNotIn('uniqueword', self.screen())
        self.tmux('send-keys', '-t', 'test:0.0', '-l', '/uniqueword')
        self.keys('Enter')
        self.wait_lua("return vim.fn.line('.')", 5)
        self.wait_screen('uniqueword')
        self.assertFalse(self.lua("return require('nvim_config.rendermark.html').is_hidden(0, 4)"))

    def test_tall_image_scrolls_inside_a_bounded_viewport(self):
        image = self.project / 'tall.png'
        image.write_bytes(b'\x89PNG\r\n\x1a\n' + bytes(8)
                          + (548).to_bytes(4, 'big') + (5000).to_bytes(4, 'big'))
        source = 'before\n![image](tall.png)\nafter\n'
        self.file('image.md', source)
        self.command("lua vim.g.rendermark_img_stub=true; require('nvim_config.rendermark.image').setup({})")
        self.command('edit image.md')
        self.keys('2', 'G')
        self.wait_lua("return vim.fn.line('.')", 2)
        self.wait_screen('548x5000px y=0/')
        geometry = self.lua("for _, e in pairs(_G.__rendermark_image_backend.stub_store) do "
                            "if e.opts.buf == vim.api.nvim_get_current_buf() then return e.opts end end")
        height = self.lua('return vim.api.nvim_win_get_height(0)')
        self.assertEqual(height, geometry['virt_height'])
        self.assertEqual(548, geometry['display_width_px'])
        maximum = ((5000 - height * 18 + 17) // 18) * 18

        offset = ("for _, e in pairs(_G.__rendermark_image_backend.stub_store) do "
                  "if e.opts.buf == vim.api.nvim_get_current_buf() then "
                  "return e.opts.text_grid_row*18-e.opts.dest_y_px end end")
        self.keys('10', 'j')
        self.wait_lua(offset, 180)
        self.assertEqual(2, self.lua("return vim.fn.line('.')"))
        self.wait_screen('y=180/')
        self.keys(str((maximum - 180) // 18), 'j')
        self.wait_lua(offset, maximum)
        self.assertEqual(2, self.lua("return vim.fn.line('.')"))
        self.keys('j')
        self.wait_lua("return vim.fn.line('.')", 3)
        self.keys('k')
        self.wait_lua("return vim.fn.line('.')", 2)
        self.wait_lua(offset, maximum)

        self.keys('Space', 'r')
        self.wait_lua('return vim.w.read_mode_active == true', True)
        self.keys('k')
        self.wait_lua(offset, maximum - 18)
        self.keys('Escape')
        self.wait_lua('return vim.w.read_mode_active == true', False)
        self.assertEqual(source.splitlines(), self.lua('return vim.api.nvim_buf_get_lines(0,0,-1,false)'))
        self.assertFalse(self.lua('return vim.bo.modified'))

    def test_counted_ctrl_e_leaves_tall_image_like_separate_scrolls(self):
        (self.project / 'tall.png').write_bytes(b'\x89PNG\r\n\x1a\n' + bytes(8)
                                                + (160).to_bytes(4, 'big') + (2048).to_bytes(4, 'big'))
        source = ('Before\n![tall](tall.png)\nAfter\nFourth\nFifth\nSixth\n'
                  + ''.join(f'Row{i}\n' for i in range(60))
                  + ''.join(f'Extra row {i}\n' for i in range(1, 66)))
        self.command("lua vim.g.rendermark_img_stub=true; require('nvim_config.rendermark.image').setup({})")
        offset = ("for _, e in pairs(_G.__rendermark_image_backend.stub_store) do "
                  "if e.opts.buf == vim.api.nvim_get_current_buf() then "
                  "return e.opts.text_grid_row*18-e.opts.dest_y_px end end")
        results = []
        for name, counts in (('single.md', ('80',)), ('split.md', ('77', '3'))):
            self.file(name, source)
            self.command('edit ' + name)
            self.keys('2', 'G')
            self.wait_lua("return vim.fn.line('.')", 2)
            self.wait_lua(offset, 0)
            for count in counts:
                self.keys(count, 'C-e')
                if count == '77':
                    self.wait_lua(offset, 1386)
                    self.assertEqual(2, self.lua("return vim.fn.line('.')"))
            self.wait_lua("return vim.fn.line('.') > 2", True)
            results.append(self.lua('local view = vim.fn.winsaveview(); '
                                    'return {view.topline, view.topfill, view.lnum}'))
        self.assertEqual(3, results[1][2])
        self.assertEqual(results[1], results[0])

    def test_tall_image_offset_survives_edits_on_other_lines(self):
        (self.project / 'tall.png').write_bytes(b'\x89PNG\r\n\x1a\n' + bytes(8)
                                                + (200).to_bytes(4, 'big') + (1500).to_bytes(4, 'big'))
        self.file('image2.md', 'before\n![a](tall.png)\nmid\n![b](tall.png)\nafter\ntail\n')
        self.command("lua vim.g.rendermark_img_stub=true; require('nvim_config.rendermark.image').setup({})")
        self.command('edit image2.md')
        self.keys('2', 'G')
        self.wait_lua("return vim.fn.line('.')", 2)
        self.wait_screen('200x1500px y=0/')
        # Image a's GUI origin and the y= offsets shown by every stub label, by source row.
        state = ("local a for _, e in pairs(_G.__rendermark_image_backend.stub_store) do "
                 "if e.opts.row == 1 then a = e.opts.dest_y_px end end "
                 "local labels = {} for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, -1, 0, -1, {details=true})) do "
                 "for _, l in ipairs(m[4].virt_lines or {}) do for _, c in ipairs(l) do "
                 "local y = type(c[1]) == 'string' and c[1]:match('y=(%d+)/') "
                 "if y then labels[#labels+1] = tonumber(y) end end end end "
                 "return {a, labels}")
        height = self.lua('return vim.api.nvim_win_get_height(0)')
        maximum = ((1500 - height * 18 + 17) // 18) * 18
        self.keys(str(maximum // 18), 'j')
        self.wait_screen('y=%d/' % maximum)
        self.assertEqual(2, self.lua("return vim.fn.line('.')"))
        self.keys('j')
        self.wait_lua("return vim.fn.line('.')", 3)
        self.keys('j')
        self.wait_lua("return vim.fn.line('.')", 4)
        before = self.lua(state)
        self.assertIn(maximum, before[1])
        self.keys('A', 'X', 'Escape')
        self.wait_lua("return vim.fn.getline(4)", '![b](tall.png)X')
        self.wait_lua('return vim.fn.mode()', 'n')
        # Trailing text makes b an inline (unscrolled) image; a keeps its offset.
        self.wait_lua(state, [before[0], [maximum]])
        self.keys('u')
        self.wait_lua("return vim.fn.getline(4)", '![b](tall.png)')
        self.wait_lua(state, before)

    def test_tall_image_returns_when_its_fold_opens(self):
        (self.project / 'tall.png').write_bytes(b'\x89PNG\r\n\x1a\n' + bytes(8)
                                                + (548).to_bytes(4, 'big') + (5000).to_bytes(4, 'big'))
        self.file('image.md', 'before\n![image](tall.png)\nafter\n' + ''.join('l%d\n' % i for i in range(1, 6)))
        self.command("lua vim.g.rendermark_img_stub=true; require('nvim_config.rendermark.image').setup({})")
        self.command('edit image.md')
        self.command('setlocal foldmethod=manual')
        self.keys('2', 'G')
        self.wait_lua("return vim.fn.line('.')", 2)
        self.wait_screen('548x5000px y=0/')
        count = "local n=0 for _ in pairs(_G.__rendermark_image_backend.stub_store) do n=n+1 end return n"
        self.keys('z', 'f', 'j')
        self.keys('z', 'c')
        self.wait_lua('return vim.fn.foldclosed(2)', 2)
        self.wait_lua(count, 0)
        self.keys('z', 'o')
        # No further input: the box must come back by itself within 1s.
        self.timeout = 1
        try:
            self.wait_lua(count, 1)
            self.wait_screen('548x5000px y=0/')
        finally:
            del self.timeout
        self.assertEqual(-1, self.lua('return vim.fn.foldclosed(2)'))

    def test_image_scroll_keys_keep_typeahead_order_like_plain_text(self):
        self.command("lua vim.g.rendermark_img_stub=true; require('nvim_config.rendermark.image').setup({})")
        results = {}
        for name in ('m.txt', 'm.md'):
            self.file(name, 'aaa\nbbb\nccc\nddd\n')
            self.command('edit ' + name)
            if name == 'm.md':
                self.wait_lua("return vim.fn.maparg('j', 'n', false, true).buffer", 1)
            self.keys('g', 'g')
            self.wait_lua("return vim.fn.line('.')", 1)
            # Both keys in one send: x is already in typeahead when j's mapping runs.
            self.keys('j', 'x')
            self.wait_lua('return vim.bo.modified', True)
            typed = self.lua("return {vim.api.nvim_buf_get_lines(0,0,-1,false), vim.fn.line('.')}")
            self.command("call setreg('a', 'jx')")
            self.keys('@', 'a')
            self.wait_lua("return #table.concat(vim.api.nvim_buf_get_lines(0,0,-1,false))", 10)
            replayed = self.lua("return {vim.api.nvim_buf_get_lines(0,0,-1,false), vim.fn.line('.')}")
            results[name] = (typed, replayed)
        self.assertEqual([[['aaa', 'bb', 'ccc', 'ddd'], 2], [['aaa', 'bb', 'cc', 'ddd'], 3]],
                         list(map(list, results['m.txt'])))
        self.assertEqual(results['m.txt'], results['m.md'])

    def open_stub_images(self, picture, source):
        (self.project / picture).write_bytes(b'\x89PNG\r\n\x1a\n' + bytes(8)
                                             + (120).to_bytes(4, 'big') + (120).to_bytes(4, 'big'))
        self.file('image.md', source)
        self.command("lua vim.g.rendermark_img_stub=true; require('nvim_config.rendermark.image').setup({})")
        self.command('edit image.md')
        self.keys('G')

    def wait_boxes(self, count):
        deadline = time.monotonic() + self.timeout
        while self.screen().count('- img:') != count or self.screen().count('+----------+') != count:
            if time.monotonic() > deadline:
                self.fail(f'Expected {count} image boxes:\n{self.screen()}')
            time.sleep(0.05)

    def test_multiline_img_tag_draws_the_same_box_as_a_single_line_tag(self):
        source = '<img\n  src="blue.png"\n  alt="Blue">\n\n<img src="blue.png" alt="Blue">\n\nEND\n'
        self.open_stub_images('blue.png', source)
        self.wait_boxes(2)
        self.assertNotIn('src=', self.screen())
        rows = [line for line in self.screen().splitlines() if 'img: blu' in line or '+----------+' in line]
        self.assertEqual(4, len(rows))
        self.assertEqual(rows[0][6:], rows[2][6:])
        self.command('RendermarkImageOpen')
        self.assertEqual(1, self.lua("return #vim.api.nvim_list_tabpages()"))
        self.command('2')
        self.wait_screen('src="blue.png"')
        self.command('RendermarkImageOpen')
        self.wait_lua("return #vim.api.nvim_list_tabpages()", 2)
        self.keys('q')
        self.wait_lua("return #vim.api.nvim_list_tabpages()", 1)
        # Breaking the source name and restoring it follows the edit.
        self.command('2s/src/xrc/')
        self.keys('G')
        self.wait_boxes(1)
        self.command('2s/xrc/src/')
        self.keys('G')
        self.wait_boxes(2)
        self.assertEqual(source.splitlines(), self.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))

    def test_multiline_img_tag_scrolls_like_a_single_line_tag(self):
        tail = ''.join(f'\nline {i}\n' for i in range(60))
        views = []
        for tag in ('<img\n  src="blue.png"\n  alt="Blue">\n', '<img src="blue.png" alt="Blue">\n'):
            self.open_stub_images('blue.png', 'top\n\n' + tag + tail)
            self.command('edit! | set nonumber norelativenumber')
            self.keys('g', 'g', '/', 'l', 'i', 'n', 'e', 'Space', '5', 'Enter')
            self.wait_boxes(1)
            self.command('nohlsearch')
            views.append([])
            for key in ['C-e'] * 10 + ['C-y'] * 10:
                before = self.lua('return vim.fn.winsaveview()')
                self.keys(key)
                self.wait_lua('local v=vim.fn.winsaveview() return v.topline ~= %d or v.topfill ~= %d'
                              % (before['topline'], before['topfill']), True)
                self.lua('vim.cmd.redraw() return true')
                time.sleep(0.1)
                views[-1].append(self.screen().splitlines()[1:34])
        self.assertEqual(views[1], views[0])

    def test_escaped_angle_bracket_in_a_reference_definition_finds_the_image(self):
        self.open_stub_images('a>b.png', '![Test][ref]\n\n[ref]: <a\\>b.png>\n\n![Inline](<a\\>b.png>)\n\n'
                                         '![Encoded][encoded]\n\n[encoded]: <a%3Eb.png>\n\nEND\n')
        self.wait_boxes(3)

    def test_table_wrap_checkbox_and_read_mode_render_without_editing_source(self):
        source = ("# Heading\n\n- [ ] task\n\n"
                  "| Name | Value |\n| --- | --- |\n| 한글 | content |\n\n"
                  + "A long paragraph with words for wrapping. " * 8 + "\n")
        self.file("note.md", source)
        self.command("edit note.md")
        self.wait_lua("return vim.bo.filetype", "markdown")
        self.wait_lua("return vim.b.markdown_visual_wrap == true", True)
        self.keys("G")
        self.wait_lua("return vim.fn.line('.')", 9)
        self.keys("Space", "r")
        self.wait_lua("return vim.w.read_mode_active == true", True)
        # Virtual lines show table borders; the source stays intact.
        rendered = self.lua("local lines={}; for _, ns in pairs(vim.api.nvim_get_namespaces()) do "
                            "for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, "
                            "{details=true, type='virt_lines'})) do "
                            "for _, row in ipairs(mark[4].virt_lines or {}) do "
                            "local s=''; for _, chunk in ipairs(row) do s=s..chunk[1] end; "
                            "lines[#lines+1]=s end end end; return lines")
        self.assertTrue(any("┌" in line for line in rendered), rendered)
        self.wait_screen("│ 한글 │ content │")
        self.assertEqual(8, len(re.findall(r"A\s+long\s+paragraph", self.screen())))
        self.assertEqual(source.splitlines(), self.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))
        self.assertFalse(self.lua("return vim.bo.modified"))
        self.keys("Escape")
        self.wait_lua("return vim.w.read_mode_active == true", False)
        self.keys("3", "G", "C-Space")
        self.wait_lua("return vim.api.nvim_get_current_line()", "- [x] task")
        self.assertTrue(self.lua("return vim.bo.modified"))

    def test_table_rewraps_after_vsplit_while_other_window_has_focus(self):
        row = "| alpha beta gamma delta | alpha beta gamma delta | alpha beta gamma delta |\n"
        self.file("table.md", "# Data\n\n| first | second | THIRDTAG |\n| --- | --- | --- |\n" + row * 3)
        self.file("side.txt", "SIDE-PANEL\n")
        self.command("edit table.md")
        self.wait_lua("return vim.b.markdown_visual_wrap == true", True)
        self.wait_screen("THIRDTAG")
        self.command("vsplit side.txt")
        self.wait_lua("return vim.fn.expand('%:t')", "side.txt")
        windows = "local r={} for _,w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do r[#r+1]=vim.api.nvim_win_get_width(w) end return r"
        self.assertIn(59, self.lua(windows))
        self.wait_screen("SIDE-PANEL")
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            screen = self.screen()
            if "THIRDTAG" in screen and re.search(r"THIRDTAG[^\n]*│", screen):
                return
            time.sleep(0.05)
        self.fail("table clipped after split:\n" + self.screen())

    def test_checkbox_bulk_toggle_of_2000_rows_is_fast_and_one_undo(self):
        self.file("c.md", "".join(f"- [ ] task-{i:04d}\n" for i in range(1, 2001)))
        self.command("edit c.md")
        self.wait_lua("return vim.b.markdown_visual_wrap == true", True)
        self.wait_screen("[ ] task-0001")
        count = "local n=0 for _,s in ipairs(vim.api.nvim_buf_get_lines(0,0,-1,false)) do if s:find('- [x]',1,true)==1 then n=n+1 end end return n"
        durations = []
        for _ in range(3):
            self.keys("g", "g", "V", "G")
            self.wait_lua("return vim.fn.mode()", "V")
            start = time.monotonic()
            self.keys("C-Space")
            while "[x] task-0001" not in self.screen():
                self.assertLess(time.monotonic() - start, 5)
                time.sleep(0.01)
            durations.append((time.monotonic() - start) * 1000)
            self.wait_lua(count, 2000)
            self.keys("u")
            self.wait_lua(count, 0)
            self.wait_screen("[ ] task-0001")
        durations.sort()
        self.assertLess(durations[1], 250, durations)

    def test_large_table_cell_edit_shows_first_character_quickly(self):
        rows = ["| Index | Reading | Source | Comment |", "| --- | --- | --- | --- |"]
        rows += [f"| {i:04d} | Value{i:04d} | Sensor A | Reviewed |" for i in range(1, 3001)]
        self.file("big.md", "\n".join(rows) + "\n")
        self.command("edit big.md")
        self.wait_lua("return vim.b.markdown_visual_wrap == true", True)
        self.wait_screen("Value0001")
        durations = []
        for number, row in enumerate((1502, 1700, 2100), 1):
            value = "Value%04d" % (row - 2)
            self.command(f"call cursor({row}, 18)")
            self.wait_screen(value)
            self.keys("a")
            self.wait_lua("return vim.fn.mode()", "i")
            start = time.monotonic()
            self.keys("X")
            while value + "X" not in self.screen():
                self.assertLess(time.monotonic() - start, 5)
                time.sleep(0.005)
            durations.append((time.monotonic() - start) * 1000)
            self.keys("Escape", "j")
            self.wait_lua("return vim.fn.line('.')", row + 1)
            self.assertEqual(f"| {row - 2:04d} | {value}X | Sensor A | Reviewed |",
                             self.lua(f"return vim.api.nvim_buf_get_lines(0, {row - 1}, {row}, false)[1]"))
        durations.sort()
        self.assertLess(durations[1], 100, durations)
