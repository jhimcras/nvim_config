from tmux_case import TmuxCase


class Prjroot(TmuxCase):
    def test_applies_project_indent_options_before_editing_a_new_file(self):
        self.file(".prjroot", "return { options = { shiftwidth = 3, softtabstop = 3, expandtab = true } }\n")
        self.file("existing.txt", "existing\n")
        options = "return {vim.bo.shiftwidth, vim.bo.softtabstop, vim.bo.expandtab}"
        expected_options = [3, 3, True]

        self.command("edit existing.txt")
        self.assertEqual(expected_options, self.lua(options))

        self.command("edit new.txt")
        self.assertEqual(expected_options, self.lua(options))
        self.keys("i", "Tab", "v", "a", "l", "u", "e", "Space", "=", "Space", "1", "Escape")
        self.wait_lua("return vim.api.nvim_get_current_line()", "   value = 1")

        self.command("write")
        self.command("edit")
        self.assertEqual(expected_options, self.lua(options))
        self.assertEqual("   value = 1", self.lua("return vim.api.nvim_get_current_line()"))
