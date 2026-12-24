"""Task sorting through a real mdloom server, isolated by its own runtime directory."""

import os
from pathlib import Path
import shutil
import signal
import tempfile
from unittest import mock, skipUnless

from tmux_case import TmuxCase


# Same lookup as init.lua and lsp/servers/markdown.lua.
MDLOOM = Path.home() / "workspace/mdloom"
AVAILABLE = (MDLOOM / "editors/nvim").is_dir() and bool(
    shutil.which("mdloom") or any((MDLOOM / "target" / profile / "mdloom").exists()
                                  for profile in ("debug", "release")))
LINES = "return vim.api.nvim_buf_get_lines(0, 0, -1, false)"
SORT = ("Space", "m", "s")


@skipUnless(AVAILABLE, "needs the mdloom plugin and binary")
class MdloomSort(TmuxCase):
    def setUp(self):
        # mdloom requires a private directory, and its socket path must stay short.
        self.runtime = tempfile.mkdtemp(prefix="mdloom-")
        self.addCleanup(self.stop_daemon)
        with mock.patch.dict(os.environ, NVIM_TEST_MDLOOM="1", MDLOOM_RUNTIME_DIR=self.runtime):
            super().setUp()
        (self.project / ".mdloom").mkdir()

    def stop_daemon(self):
        marker = os.fsencode(f"MDLOOM_RUNTIME_DIR={self.runtime}")
        for process in Path("/proc").iterdir():
            try:
                if (process.name.isdigit()
                        and b"__daemon" in (process / "cmdline").read_bytes().split(b"\0")
                        and marker in (process / "environ").read_bytes().split(b"\0")):
                    os.kill(int(process.name), signal.SIGTERM)
            except OSError:
                pass
        shutil.rmtree(self.runtime, ignore_errors=True)

    def open_tasks(self, lines):
        self.file("tasks.md", "\n".join(lines) + "\n")
        self.command("edit tasks.md")
        self.wait_lua("return #vim.lsp.get_clients({ bufnr = 0, name = 'mdloom' })", 1)
        self.keys("3", "G")
        self.wait_lua("return vim.fn.line('.')", 3)

    def test_read_mode_refuses_to_sort_without_a_prompt(self):
        lines = ["# Tasks", "", "- [x] Done", "- [ ] Todo"]
        self.open_tasks(lines)
        self.keys("Space", "r")
        self.wait_lua("return vim.w.read_mode_active == true", True)
        self.keys(*SORT)
        self.wait_screen("mdloom: sorting is unavailable in read mode")
        self.assertNotIn("Press ENTER", self.screen())
        self.assertEqual({"mode": "n", "blocking": False}, self.lua("return vim.api.nvim_get_mode()"))
        self.assertEqual(lines, self.lua(LINES))
        self.assertFalse(self.lua("return vim.bo.modified"))
        self.keys("Space", "r")
        self.wait_lua("return vim.w.read_mode_active == true", False)
        self.keys("3", "G", *SORT)
        self.wait_lua(LINES, ["# Tasks", "", "- [ ] Todo", "- [x] Done"])

    def test_large_list_sort_keeps_every_item(self):
        tasks = [f"- [{' ' if i % 2 else 'x'}] Task {i:04}" for i in range(5000)]
        self.open_tasks(["# Tasks", "", *tasks])
        self.keys(*SORT)
        self.wait_screen("Task 0003")
        self.wait_lua("return vim.fn.getline(3)", "- [ ] Task 0001")
        # The sort is stable: open items first, each group in its original order.
        self.assertEqual(["# Tasks", "", *tasks[1::2], *tasks[::2]], self.lua(LINES))
