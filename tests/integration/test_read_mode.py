import time

from tmux_case import TmuxCase


MARKS = ("local ns = vim.api.nvim_get_namespaces().read_mode_search "
         "return ns and #vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}) or 0")


class ReadMode(TmuxCase):
    def setUp(self):
        super().setUp()
        self.file("note.txt", "heading\none prefix NEEDLE suffix\nending\n")
        self.command("edit note.txt")
        self.command("vsplit")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
        self.keys("Space", "r")
        self.wait_lua("return vim.w.read_mode_active == true", True)
        self.keys("/")
        self.wait_lua("return vim.fn.getcmdtype()", "/")
        self.tmux("send-keys", "-t", "test:0.0", "-l", "NEEDLE")
        self.keys("Enter")
        self.wait_lua(MARKS, 1)

    def assert_plain_needle_after_nohlsearch(self):
        self.command("close")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 1)
        self.assertFalse(self.lua("return vim.w.read_mode_active == true"))
        self.assertEqual(0, self.lua(MARKS))
        self.command("nohlsearch")
        self.wait_lua("return vim.v.hlsearch", 0)
        # capture-pane -e emits SGR only on attribute changes, so an unbroken
        # run means NEEDLE shares its neighbours' colours.
        self.wait_screen("one prefix NEEDLE suffix")
        ansi = self.tmux("capture-pane", "-p", "-e", "-t", "test:0.0")
        line = next(row for row in ansi.splitlines() if "NEEDLE" in row)
        self.assertIn("one prefix NEEDLE suffix", line)

    def test_closing_searched_read_window_clears_its_highlight(self):
        self.assert_plain_needle_after_nohlsearch()

    def test_escape_before_close_clears_its_highlight(self):
        self.keys("Escape")
        self.wait_lua("return vim.w.read_mode_active == true", False)
        self.assertEqual(0, self.lua(MARKS))
        self.assert_plain_needle_after_nohlsearch()


class ReadModeExit(TmuxCase):
    def test_j_after_exit_moves_by_display_line(self):
        self.file("wrap.txt", "0123456789" * 26 + "\nNEXT LINE\n")
        self.command("edit wrap.txt")
        self.command("setlocal wrap")
        self.keys("g", "g", "0")
        self.keys("j")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)[2] > 0", True)
        self.assertEqual(1, self.lua("return vim.api.nvim_win_get_cursor(0)[1]"))
        self.keys("g", "g", "0")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)[2]", 0)
        self.keys("Space", "r")
        self.wait_lua("return vim.w.read_mode_active == true", True)
        self.keys("Escape")
        self.wait_lua("return vim.w.read_mode_active == true", False)
        self.assertTrue(self.lua("return vim.bo.modifiable"))
        self.keys("j")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)[2] > 0", True)
        self.assertEqual(1, self.lua("return vim.api.nvim_win_get_cursor(0)[1]"))


class ReadModeSearchEnd(TmuxCase):
    def test_search_without_match_reports_and_keeps_view(self):
        lines = ["x"] * 120
        lines[79] = "NEEDLE"
        self.file("note.txt", "\n".join(lines) + "\n")
        self.command("edit note.txt")
        self.keys("Space", "r")
        self.wait_lua("return vim.w.read_mode_active == true", True)
        self.keys("5", "0", "G", "z", "t")
        self.wait_lua("return vim.fn.winsaveview().topline", 50)

        self.keys("/")
        self.wait_lua("return vim.fn.getcmdtype()", "/")
        self.tmux("send-keys", "-t", "test:0.0", "-l", "absent_token")
        self.keys("Enter")
        self.wait_screen("E486")
        self.assertEqual(50, self.lua("return vim.fn.winsaveview().topline"))
        self.assertEqual([50, 0], self.lua("return vim.api.nvim_win_get_cursor(0)"))
        self.assertTrue(self.lua("return vim.w.read_mode_active == true"))

        self.keys("/")
        self.wait_lua("return vim.fn.getcmdtype()", "/")
        self.tmux("send-keys", "-t", "test:0.0", "-l", "NEEDLE")
        self.keys("Enter")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)", [80, 0])
        self.wait_lua(MARKS, 1)
        self.assertIn("E486", self.lua("return vim.v.errmsg"))
        self.lua("vim.v.errmsg = '' return true")

    def test_n_past_last_match_reports_and_keeps_view(self):
        lines = ["x"] * 40
        lines[9] = lines[29] = "NEEDLE"
        self.file("note.txt", "\n".join(lines) + "\n")
        self.command("edit note.txt")
        self.command("set nowrapscan")
        self.keys("Space", "r")
        self.wait_lua("return vim.w.read_mode_active == true", True)
        self.keys("/")
        self.wait_lua("return vim.fn.getcmdtype()", "/")
        self.tmux("send-keys", "-t", "test:0.0", "-l", "NEEDLE")
        self.keys("Enter")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)[1]", 10)
        self.keys("n")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)[1]", 30)
        self.wait_lua("return #vim.api.nvim_buf_get_extmarks(0, "
                      "vim.api.nvim_get_namespaces().read_mode_search, 0, -1, {})", 1)
        top = self.lua("return vim.fn.winsaveview().topline")
        self.keys("n")
        self.wait_screen("E385")
        self.assertIn("E385", self.lua("return vim.fn.execute('messages')"))
        self.assertEqual(30, self.lua("return vim.api.nvim_win_get_cursor(0)[1]"))
        self.assertEqual(0, self.lua("return vim.api.nvim_win_get_cursor(0)[2]"))
        self.assertEqual(top, self.lua("return vim.fn.winsaveview().topline"))
        self.assertTrue(self.lua("return vim.w.read_mode_active == true"))
        # E385 is the expected error; keep teardown's v:errmsg check clean.
        self.lua("vim.v.errmsg = '' return true")


class ReadModeRepeatAndSplit(TmuxCase):
    def enter_read(self):
        self.keys("Space", "r")
        self.wait_lua("return vim.w.read_mode_active == true", True)

    def test_n_after_moving_searches_from_current_line(self):
        lines = ["x"] * 85
        lines[9] = lines[29] = lines[74] = "NEEDLE"
        self.file("note.txt", "\n".join(lines) + "\n")
        self.command("edit note.txt")
        self.enter_read()
        self.keys("/")
        self.wait_lua("return vim.fn.getcmdtype()", "/")
        self.tmux("send-keys", "-t", "test:0.0", "-l", "NEEDLE")
        self.keys("Enter")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)[1]", 10)
        self.keys("6", "0", "G")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)[1]", 60)
        self.keys("n")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)[1]", 75)
        self.assertTrue(self.lua("return vim.w.read_mode_active == true"))

    def test_n_advances_within_same_line(self):
        self.file("note.txt", "NEEDLE a NEEDLE b NEEDLE\nend\n")
        self.command("edit note.txt")
        self.enter_read()
        self.keys("/")
        self.wait_lua("return vim.fn.getcmdtype()", "/")
        self.tmux("send-keys", "-t", "test:0.0", "-l", "NEEDLE")
        self.keys("Enter")
        self.wait_lua("return vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces().read_mode_search, 0, -1, {})[1][3]", 9)
        self.keys("n")
        self.wait_lua("return vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces().read_mode_search, 0, -1, {})[1][3]", 18)

    def test_end_offset_search_highlights_landed_match(self):
        self.file("main.txt", "start\nalpha needle beta needle gamma\nlater needle finish\n")
        self.command("edit main.txt")
        self.command("set hlsearch")
        self.enter_read()
        self.keys("/")
        self.wait_lua("return vim.fn.getcmdtype()", "/")
        self.tmux("send-keys", "-t", "test:0.0", "-l", "needle/e")
        self.keys("Enter")
        mark = ("local m = vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces().read_mode_search, "
                "0, -1, {details = true})[1] return m and {m[2], m[3], m[4].end_col}")
        self.wait_lua(mark, [1, 6, 12])
        self.keys("n")
        self.wait_lua(mark, [1, 18, 24])

    def test_command_after_backward_search_keeps_match(self):
        self.file("main.txt", "start\n" + "TOKEN " * 5 + "\nend\n")
        self.command("edit main.txt")
        self.enter_read()
        self.keys("G")
        self.wait_lua("return vim.fn.line('.')", 3)
        self.tmux("send-keys", "-t", "test:0.0", "-l", "?TOKEN?e")
        self.keys("Enter")
        mark = ("local m = vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces().read_mode_search, "
                "0, -1, {details = true})[1] return m and {m[2], m[3], m[4].end_col}")
        self.wait_lua(mark, [1, 24, 29])
        self.command("echo 'ack'")
        self.assertEqual([1, 24, 29], self.lua(mark))
        self.keys("n")
        self.wait_lua(mark, [1, 18, 23])

    def test_repeat_on_dense_line_is_fast(self):
        count = 10000
        self.file("main.txt", "header\n" + "TOKEN " * count + "\nfooter\n")
        self.command("edit main.txt")
        self.command("set nowrap")
        self.keys("G")
        self.wait_lua("return vim.fn.line('.')", 3)
        self.tmux("send-keys", "-t", "test:0.0", "-l", "?TOKEN?e")
        self.keys("Enter")
        cursor_col = "return vim.api.nvim_win_get_cursor(0)[2]"
        col = (count - 1) * 6 + 4
        self.wait_lua(cursor_col, col)
        self.wait_screen("?/?")
        moves = []
        for _ in range(3):
            col -= 1
            start = time.monotonic()
            self.keys("h")
            while self.lua(cursor_col) != col:
                self.assertLess(time.monotonic() - start, 5)
                time.sleep(0.005)
            moves.append((time.monotonic() - start) * 1000)
        self.assertLessEqual(sorted(moves)[1], 100, moves)

        self.enter_read()
        self.keys("G")
        self.wait_lua("return vim.fn.line('.')", 3)
        self.tmux("send-keys", "-t", "test:0.0", "-l", "?TOKEN?e")
        self.keys("Enter")
        mark = ("local m = vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces().read_mode_search, "
                "0, -1, {details = true})[1] return m and {m[2], m[3], m[4].end_col}")
        col = (count - 1) * 6
        self.wait_lua(mark, [1, col, col + 5])
        repeats, commands = [], []
        for _ in range(3):
            col -= 6
            start = time.monotonic()
            self.keys("n")
            while self.lua(mark) != [1, col, col + 5]:
                self.assertLess(time.monotonic() - start, 5)
                time.sleep(0.005)
            repeats.append((time.monotonic() - start) * 1000)
        for number in range(1, 4):
            col -= 6
            self.keys("n")
            start = time.monotonic()
            self.tmux("send-keys", "-t", "test:0.0", "-l", f":echo 'ACK' . {number}")
            self.keys("Enter")
            while f"ACK{number}" not in self.screen():
                self.assertLess(time.monotonic() - start, 5)
                time.sleep(0.005)
            commands.append((time.monotonic() - start) * 1000)
            self.wait_lua(mark, [1, col, col + 5])
        self.assertLessEqual(sorted(repeats)[1], 100, repeats)
        self.assertLessEqual(sorted(commands)[1], 100, commands)

    def test_line_offset_search_highlights_landed_match(self):
        # Native n with /pat/+1 searches on from the landing line (3, col 0) and
        # finds line 3's match; +1 is clamped to the last line, so it stays on 3.
        self.file("main.txt", "start\nalpha needle beta needle gamma\nlater needle finish\n")
        self.command("edit main.txt")
        self.command("set hlsearch")
        self.enter_read()
        self.keys("/")
        self.wait_lua("return vim.fn.getcmdtype()", "/")
        self.tmux("send-keys", "-t", "test:0.0", "-l", "needle/+1")
        self.keys("Enter")
        mark = ("local m = vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces().read_mode_search, "
                "0, -1, {details = true})[1] return m and {m[2], m[3], m[4].end_col}")
        self.wait_lua(mark, [1, 6, 12])
        self.keys("n")
        self.wait_lua(mark, [2, 6, 12])

    def test_split_from_read_window_gets_normal_options(self):
        self.file("note.txt", "a\nb\nc\n")
        self.file("side.txt", "1\n2\n3\n")
        self.command("edit note.txt")
        self.command("set number relativenumber")
        self.enter_read()
        self.command("rightbelow vsplit side.txt")
        self.assertFalse(self.lua("return vim.w.read_mode_active == true"))
        self.assertTrue(self.lua("return vim.wo.relativenumber"))
        self.assertTrue(self.lua("return vim.bo.modifiable"))
        self.command("wincmd p")
        self.assertTrue(self.lua("return vim.w.read_mode_active == true"))
        self.assertFalse(self.lua("return vim.wo.relativenumber"))

    def test_n_updates_cmdline_search_count(self):
        self.file("note.txt", "alpha\nTRACEPOINT one\nbeta\nTRACEPOINT two\ngamma\n")
        self.command("edit note.txt")
        self.enter_read()
        self.keys("/")
        self.wait_lua("return vim.fn.getcmdtype()", "/")
        self.tmux("send-keys", "-t", "test:0.0", "-l", "TRACEPOINT")
        self.keys("Enter")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)[1]", 2)
        self.wait_screen("[1/2]")
        self.keys("n")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)[1]", 4)
        self.wait_screen("[2/2]")
        self.assertNotIn("[1/2]", self.screen().splitlines()[-1])


class ReadModeNohlsearch(TmuxCase):
    def test_nohlsearch_clears_read_search_highlight(self):
        self.file("note.txt", "heading\none prefix NEEDLE suffix\nending\n")
        self.command("edit note.txt")
        self.keys("Space", "r")
        self.wait_lua("return vim.w.read_mode_active == true", True)
        self.keys("/")
        self.wait_lua("return vim.fn.getcmdtype()", "/")
        self.tmux("send-keys", "-t", "test:0.0", "-l", "NEEDLE")
        self.keys("Enter")
        self.wait_lua(MARKS, 1)
        self.assertEqual(1, self.lua("return vim.v.hlsearch"))
        self.command("nohlsearch")
        self.wait_lua(MARKS, 0)
        self.assertEqual(0, self.lua("return vim.v.hlsearch"))
        self.assertTrue(self.lua("return vim.w.read_mode_active == true"))
        self.assertEqual(2, self.lua("return vim.api.nvim_win_get_cursor(0)[1]"))
        # capture-pane -e emits SGR only on attribute changes, so an unbroken
        # run means NEEDLE shares its neighbours' colours.
        self.wait_screen("one prefix NEEDLE suffix")
        ansi = self.tmux("capture-pane", "-p", "-e", "-t", "test:0.0")
        line = next(row for row in ansi.splitlines() if "NEEDLE" in row)
        self.assertIn("one prefix NEEDLE suffix", line)
