from tmux_case import TmuxCase


class MarkdownCheckbox(TmuxCase):
    def open_tasks(self):
        self.file('case.md', '- [ ] task\n- [ ] secondary\n')
        self.command('edit case.md')

    def assert_tasks(self, mark):
        self.wait_lua('return vim.fn.mode()', 'n')
        self.assertEqual([f'- [{mark}] task', f'- [{mark}] secondary'],
                         self.lua('return vim.api.nvim_buf_get_lines(0, 0, -1, false)'))

    def test_block_leaves_checkboxes_outside_selected_columns_unchanged(self):
        self.open_tasks()
        self.keys('8', '|', 'C-v', 'j')
        self.wait_lua("return vim.fn.mode() == '\\22' and vim.fn.line('.') == 2", True)
        self.keys('C-Space')
        self.assert_tasks(' ')

    def test_block_toggles_checkboxes_inside_selected_columns(self):
        self.open_tasks()
        self.keys('3', '|', 'C-v', 'j', 'l', 'l')
        self.wait_lua("return vim.fn.mode() == '\\22' and vim.fn.col('.') == 5", True)
        self.keys('C-Space')
        self.assert_tasks('x')

    def test_visual_line_toggles_checkboxes_on_both_rows(self):
        self.open_tasks()
        self.keys('V', 'j')
        self.wait_lua("return vim.fn.mode() == 'V' and vim.fn.line('.') == 2", True)
        self.keys('C-Space')
        self.assert_tasks('x')

    def test_list_shaped_text_in_an_html_comment_is_left_unchanged(self):
        self.file('case.md', '<!--\n- example\n-->\n\nEND\n')
        self.command('edit case.md')
        self.command('2')
        self.keys('C-Space')
        self.command('5')
        self.assertEqual(['<!--', '- example', '-->', '', 'END'],
                         self.lua('return vim.api.nvim_buf_get_lines(0, 0, -1, false)'))
        self.assertFalse(self.lua('return vim.bo.modified'))
