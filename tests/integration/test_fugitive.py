import os
from pathlib import Path
import subprocess
import unittest

from tmux_case import TmuxCase


SITE = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share")) / "nvim/site"
PLUGIN = SITE / "pack/pckr/opt/vim-fugitive"

HEIGHTS = "return vim.tbl_map(vim.api.nvim_win_get_height, vim.api.nvim_tabpage_list_wins(0))"
# Per tab: the diff windows' file names (sorted) and the number of commit windows.
TABS = """
return vim.tbl_map(function(tab)
    local diffs, commits = {}, 0
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        local buf = vim.api.nvim_win_get_buf(win)
        if vim.wo[win].diff then
            diffs[#diffs + 1] = vim.fs.basename(vim.api.nvim_buf_get_name(buf))
        elseif vim.bo[buf].filetype == 'git' then
            commits = commits + 1
        end
    end
    table.sort(diffs)
    return { diffs, commits }
end, vim.api.nvim_list_tabpages())
"""


@unittest.skipUnless(PLUGIN.is_dir(), "vim-fugitive is not installed")
class Fugitive(TmuxCase):
    def setUp(self):
        super().setUp()
        self.git("init", "-qb", "main")
        for stage in ("before", "after"):
            for name in ("a.txt", "b.txt"):
                self.file(name, f"{name} {stage}\n")
            self.git("add", "a.txt", "b.txt")
            self.git("commit", "-qm", stage)
        self.command(f"set packpath+={SITE}")
        self.command("packadd vim-fugitive")
        self.command("lua require('nvim_config.plugins.misc').setup_fugitive()")
        self.command("edit a.txt")

    def git(self, *args):
        env = {**self.env, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"}
        subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                        *args], cwd=self.project, env=env, check=True, capture_output=True)

    def open_status(self):
        self.command("Git")
        self.wait_lua("return vim.bo.filetype", "fugitive")
        self.assertTrue(self.lua("return vim.wo.winfixheight"))

    def assert_equalizes(self):
        self.keys("C-w", "=")
        self.command("redraw")
        heights = self.lua(HEIGHTS)
        self.assertLessEqual(max(heights) - min(heights), 1, heights)

    def open_diff(self, name):
        self.command(f"call search('^diff --git a/{name}[.]txt', 'w')")
        self.keys("o")
        self.wait_lua("return vim.wo.diff", True)

    def test_file_in_status_window_equalizes(self):
        self.open_status()
        self.command("resize 12")
        self.command("edit b.txt")
        self.assertEqual(12, self.lua("return vim.api.nvim_win_get_height(0)"))
        self.assert_equalizes()

    def test_status_is_pinned_again_on_return(self):
        self.open_status()
        self.command("resize 12")
        for _ in range(2):
            self.command("edit b.txt")
            self.assertFalse(self.lua("return vim.wo.winfixheight"))
            self.keys("C-o")
            self.wait_lua("return {vim.bo.filetype, vim.wo.winfixheight}", ["fugitive", True])
        self.keys("C-w", "=")
        self.command("redraw")
        self.assertEqual(12, self.lua("return vim.api.nvim_win_get_height(0)"))

    def test_status_shown_elsewhere_is_pinned_again_on_return(self):
        # The second window keeps the status loaded, so returning fires no FileType.
        self.open_status()
        self.command("split")
        self.command("wincmd j")
        self.command("edit b.txt")
        self.assertFalse(self.lua("return vim.wo.winfixheight"))
        self.keys("C-o")
        self.wait_lua("return {vim.bo.filetype, vim.wo.winfixheight}", ["fugitive", True])

    def test_unpinned_status_window_stays_unpinned(self):
        self.open_status()
        self.command("setlocal nowinfixheight")
        self.command("wincmd p")
        self.command("wincmd p")
        self.assertEqual(["fugitive", False],
                         self.lua("return {vim.bo.filetype, vim.wo.winfixheight}"))

    def test_pin_set_by_others_is_kept(self):
        self.command("split")
        self.command("setlocal winfixheight")
        self.command("Gedit :")
        self.wait_lua("return vim.bo.filetype", "fugitive")
        self.command("edit b.txt")
        self.assertTrue(self.lua("return vim.wo.winfixheight"))

    def test_reopened_status_window_is_released_for_a_file(self):
        self.open_status()
        self.command("resize 12")
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return {vim.bo.filetype, vim.wo.winfixheight}", ["fugitive", True])
        self.command("edit b.txt")
        self.assert_equalizes()

    def test_commit_diff_replaces_only_the_pair_of_its_tab(self):
        a, b = ["a.txt", "a.txt"], ["b.txt", "b.txt"]
        self.command("Gedit HEAD")
        self.open_diff("a")
        self.command("wincmd b")
        self.command("tab split")
        self.open_diff("b")
        self.wait_lua(TABS, [[a, 1], [b, 1]])
        # Replace the pair in each tab again, alternating between them.
        for name, expected in (("b", [[b, 1], [b, 1]]), ("a", [[b, 1], [a, 1]]),
                               ("a", [[a, 1], [a, 1]]), ("b", [[a, 1], [b, 1]])):
            self.keys("g", "t")
            self.command("wincmd b")
            self.open_diff(name)
            self.wait_lua(TABS, expected)


if __name__ == "__main__":
    unittest.main()
