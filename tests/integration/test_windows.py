from tmux_case import TmuxCase


class Windows(TmuxCase):
    def test_reopen_mapping_restores_split_side_file_and_cursor(self):
        self.file("second.txt", "one\ntwo\nthree\nfour\n")
        self.command("vsplit second.txt")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
        self.keys("3", "G", "l")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)", [3, 1])
        side = self.lua("return vim.fn.winlayout()[2][2][2] == vim.api.nvim_get_current_win()")
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.keys("Space", "u")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
        self.assertEqual("second.txt", self.lua("return vim.fn.expand('%:t')"))
        self.assertEqual([3, 1], self.lua("return vim.api.nvim_win_get_cursor(0)"))
        self.assertEqual(side, self.lua(
            "return vim.fn.winlayout()[2][2][2] == vim.api.nvim_get_current_win()"))

    def test_reopen_restores_manual_fold_in_shared_buffer(self):
        self.file("main.txt", "".join(f"line {i}\n" for i in range(1, 8)))
        self.command("edit")
        survivor = self.lua("return vim.api.nvim_get_current_win()")
        self.command("vsplit")
        self.command("setlocal foldmethod=manual foldenable")
        self.command("2,4fold")
        folds = "return {vim.fn.foldclosed(2), vim.fn.foldclosedend(2)}"
        self.assertEqual([2, 4], self.lua(folds))
        self.command("close")
        self.command("Reopen")

        self.assertEqual(2, self.lua("return #vim.api.nvim_tabpage_list_wins(0)"))
        self.assertEqual([2, 4], self.lua(folds))
        self.assertEqual(-1, self.lua(
            f"return vim.api.nvim_win_call({survivor}, function() return vim.fn.foldclosed(2) end)"))

    def test_reopen_restores_the_alternate_file(self):
        self.file("first.txt", "first\n")
        self.file("second.txt", "second\n")
        self.command("rightbelow vsplit first.txt")
        self.command("edit second.txt")
        self.assertEqual("first.txt", self.lua("return vim.fn.expand('#:t')"))
        self.command("close")
        self.command("Reopen")

        self.assertEqual(["second.txt", "first.txt"], self.lua(
            "return {vim.fn.expand('%:t'), vim.fn.expand('#:t')}"))
        self.keys("C-^")
        self.wait_lua("return vim.fn.expand('%:t')", "first.txt")

    def test_reopen_restores_the_window_jumplist(self):
        for name in ("main", "first", "second"):
            self.file(f"{name}.txt", "".join(f"{name} {i}\n" for i in range(1, 13)))
        self.command("edit")
        self.command("rightbelow vsplit first.txt")
        self.command("clearjumps")
        self.keys("4", "j")
        self.wait_lua("return vim.fn.line('.')", 5)
        self.command("edit second.txt")
        self.command("close")
        self.command("Reopen")

        self.assertEqual("second.txt", self.lua("return vim.fn.expand('%:t')"))
        self.assertEqual([["first.txt", 5]], self.lua(
            "return vim.tbl_map(function(j) return {vim.fn.fnamemodify(vim.fn.bufname(j.bufnr), ':t'), j.lnum} end, "
            "vim.fn.getjumplist()[1])"))
        win = self.lua("return vim.api.nvim_get_current_win()")
        self.keys("C-o")
        self.wait_lua("return vim.fn.expand('%:t')", "first.txt")
        self.assertEqual([win, 5], self.lua(
            "return {vim.api.nvim_get_current_win(), vim.fn.line('.')}"))

    def test_reopen_restores_the_window_local_argument_list(self):
        self.file("wrong.txt", "wrong\n")
        self.file("first.txt", "first\n")
        self.file("second.txt", "second\n")
        self.command("args main.txt wrong.txt")
        self.command("rightbelow vsplit")
        self.command("arglocal first.txt second.txt")
        self.command("close")
        self.command("Reopen")

        self.assertEqual([["first.txt", "second.txt"], 0, "first.txt"], self.lua(
            "return {vim.fn.argv(), vim.fn.argidx(), vim.fn.expand('%:t')}"))
        self.command("next")
        self.assertEqual("second.txt", self.lua("return vim.fn.expand('%:t')"))
        self.file("third file.txt", "third\n")
        self.command(r"argadd third\ file.txt")
        self.command("close")
        self.command("Reopen")
        self.assertEqual([["first.txt", "second.txt", "third file.txt"], 1, "second.txt"], self.lua(
            "return {vim.fn.argv(), vim.fn.argidx(), vim.fn.expand('%:t')}"))
        self.command("next")
        self.assertEqual("third file.txt", self.lua("return vim.fn.expand('%:t')"))
        self.command("wincmd h")
        self.assertEqual([["main.txt", "wrong.txt"], 0, "main.txt"], self.lua(
            "return {vim.fn.argv(), vim.fn.arglistid(), vim.fn.expand('%:t')}"))

    def test_reopen_restores_visible_window_local_matches(self):
        self.file("main.txt", "workspace notes\nREVIEW_PENDING belongs to review.txt\n")
        self.command("edit")
        self.file("review.txt", "review log\nREVIEW_PENDING investigate this record\nREVIEW_DONE checked\n")
        self.command("rightbelow vsplit review.txt")
        self.command("match Search /REVIEW_PENDING/")
        self.command("close")
        self.command("Reopen")

        matches = self.lua("return vim.fn.getmatches()")
        self.assertEqual([("Search", "REVIEW_PENDING")], [
            (match["group"], match["pattern"]) for match in matches
        ])
        self.assertEqual([], self.lua("return vim.fn.getmatches(vim.fn.win_getid(vim.fn.winnr('h')))"))
        self.command("redraw!")
        self.assertTrue(self.lua(
            "local pos = vim.fn.screenpos(0, 2, 1) "
            "return vim.fn.screenattr(pos.row, pos.col) "
            "~= vim.fn.screenattr(pos.row, pos.col + #'REVIEW_PENDING ')"))

    def test_reopen_keeps_window_local_directory(self):
        self.file("target.txt", "ROOT_TARGET\n")
        self.file("sub/editor.txt", "EDITOR\n")
        self.file("sub/target.txt", "SUB_TARGET\n")
        self.command("vsplit sub/editor.txt")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
        self.command("lcd sub")
        before = self.lua("return vim.fn.getcwd()")
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
        self.assertEqual(1, self.lua("return vim.fn.haslocaldir()"))
        self.assertEqual(before, self.lua("return vim.fn.getcwd()"))
        self.command("edit target.txt")
        self.assertEqual("SUB_TARGET", self.lua("return vim.fn.getline(1)"))
        self.assertTrue(self.lua("return vim.api.nvim_buf_get_name(0)").endswith("/sub/target.txt"))
        self.command("wincmd p")
        self.assertEqual(0, self.lua("return vim.fn.haslocaldir()"))

    def test_reopen_does_not_inherit_anchor_local_directory(self):
        self.file("editor.txt", "EDITOR\n")
        self.file("target.txt", "ROOT_TARGET\n")
        self.file("sub/target.txt", "SUB_TARGET\n")
        self.command("botright vsplit editor.txt")
        self.keys("C-w", "h")
        self.command("lcd sub")
        self.keys("C-w", "l")
        self.wait_lua("return vim.fn.expand('%:t')", "editor.txt")
        self.assertEqual(0, self.lua("return vim.fn.haslocaldir()"))
        self.command("close")
        self.command("Reopen")
        self.assertEqual("editor.txt", self.lua("return vim.fn.expand('%:t')"))
        self.assertEqual(0, self.lua("return vim.fn.haslocaldir()"))
        self.assertEqual(str(self.project), self.lua("return vim.fn.getcwd()"))
        self.command("edit target.txt")
        self.assertEqual("ROOT_TARGET", self.lua("return vim.fn.getline(1)"))
        self.keys("C-w", "h")
        self.wait_lua("return vim.fn.expand('%:t')", "main.txt")
        self.assertEqual(1, self.lua("return vim.fn.haslocaldir()"))
        self.assertEqual(str(self.project / "sub"), self.lua("return vim.fn.getcwd()"))

    def test_reopen_restores_full_height_window_beside_nested_split(self):
        for name in ("left.txt", "upper.txt", "lower.txt", "right.txt"):
            self.file(name, name + "\n")
        self.command("edit left.txt")
        self.command("rightbelow vsplit upper.txt")
        self.command("belowright split lower.txt")
        self.command("botright vsplit right.txt")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 4)
        layout = (
            "local function walk(node) if node[1] == 'leaf' then return "
            "vim.fn.fnamemodify(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(node[2])), ':t') "
            "end local kids = {} for _, child in ipairs(node[2]) do kids[#kids + 1] = walk(child) end "
            "return {node[1], kids} end return walk(vim.fn.winlayout())")
        before = self.lua(layout)
        self.assertEqual(["row", ["left.txt", ["col", ["upper.txt", "lower.txt"]], "right.txt"]],
                         before)
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 4)
        self.assertEqual(before, self.lua(layout))
        self.assertEqual("right.txt", self.lua("return vim.fn.expand('%:t')"))

    def test_reopen_tab_without_room_keeps_record_until_resized(self):
        names = [f"part{i}.txt" for i in range(1, 6)]
        for name in names:
            self.file(name, name + "\n")
        self.command("tabnew part1.txt")
        for name in names[1:]:
            self.command("split " + name)
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 5)
        self.command("tabclose")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.tmux("resize-window", "-t", "test:0", "-x", "120", "-y", "8")
        self.wait_lua("return vim.o.lines", 8)
        self.command("Reopen")
        self.assertIn("Not enough room", self.lua(
            "return vim.api.nvim_exec2('messages', {output=true}).output"))
        self.assertEqual([1, 1, "main.txt", 1], self.lua(
            "return {vim.fn.tabpagenr('$'), #vim.api.nvim_tabpage_list_wins(0), "
            "vim.fn.expand('%:t'), require('nvim_config.reopen').depth()}"))
        self.assertEqual("", self.lua("return vim.v.errmsg"))
        self.tmux("resize-window", "-t", "test:0", "-x", "120", "-y", "40")
        self.wait_lua("return vim.o.lines", 40)
        self.command("Reopen")
        self.wait_lua("return vim.fn.tabpagenr('$')", 2)
        # :split puts each new window above, so the last split is on top.
        self.assertEqual(list(reversed(names)), self.lua(
            "local names = {} for _, leaf in ipairs(vim.fn.winlayout()[2]) do "
            "names[#names + 1] = vim.fn.fnamemodify(vim.api.nvim_buf_get_name("
            "vim.api.nvim_win_get_buf(leaf[2])), ':t') end return names"))
        self.assertEqual(0, self.lua("return require('nvim_config.reopen').depth()"))

    def test_reopen_window_without_room_keeps_records_until_resized(self):
        names = [f"part{i}.txt" for i in range(1, 5)]
        for name in names:
            self.file(name, name + "\n")
        for name in names:
            self.command("split " + name)
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 5)
        layout = (
            "local names = {} for _, leaf in ipairs(vim.fn.winlayout()[2]) do "
            "names[#names + 1] = vim.fn.fnamemodify(vim.api.nvim_buf_get_name("
            "vim.api.nvim_win_get_buf(leaf[2])), ':t') end return names")
        # An older record below the one that will not fit.
        self.command("execute bufwinnr('part1.txt') .. 'close'")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("execute bufwinnr('part3.txt') .. 'close'")
        self.wait_lua("return require('nvim_config.reopen').depth()", 2)
        before = ["part4.txt", "part2.txt", "main.txt"]
        self.assertEqual(before, self.lua(layout))
        current = self.lua("return vim.api.nvim_get_current_win()")
        self.tmux("resize-window", "-t", "test:0", "-x", "120", "-y", "8")
        self.wait_lua("return vim.o.lines", 8)
        sizes = self.lua("return vim.fn.winrestcmd()")
        self.command("Reopen")
        self.assertIn("Not enough room to reopen the closed window", self.lua(
            "return vim.api.nvim_exec2('messages', {output=true}).output"))
        self.assertEqual(before, self.lua(layout))
        self.assertEqual(sizes, self.lua("return vim.fn.winrestcmd()"))
        self.assertEqual([1, current, 2], self.lua(
            "return {vim.fn.tabpagenr('$'), vim.api.nvim_get_current_win(), "
            "require('nvim_config.reopen').depth()}"))
        self.assertEqual("", self.lua("return vim.v.errmsg"))
        self.tmux("resize-window", "-t", "test:0", "-x", "120", "-y", "40")
        self.wait_lua("return vim.o.lines", 40)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 4)
        self.assertEqual(["part4.txt", "part3.txt", "part2.txt", "main.txt"], self.lua(layout))
        self.assertEqual("part3.txt", self.lua("return vim.fn.expand('%:t')"))
        self.assertEqual(1, self.lua("return require('nvim_config.reopen').depth()"))

    def test_reopen_loclist_without_room_keeps_records_until_resized(self):
        names = [f"part{i}.txt" for i in range(1, 4)]
        for name in names:
            self.file(name, name + "\n")
        for name in names:
            self.command("split " + name)
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 4)
        layout = (
            "local names = {} for _, leaf in ipairs(vim.fn.winlayout()[2]) do "
            "local buf = vim.api.nvim_win_get_buf(leaf[2]) "
            "names[#names + 1] = vim.bo[buf].buftype == 'quickfix' and 'loclist' or "
            "vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ':t') end return names")
        # An older record below the one that will not fit.
        self.command("execute bufwinnr('part1.txt') .. 'close'")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("execute bufwinnr('main.txt') .. 'wincmd w'")
        origin = self.lua("return vim.api.nvim_get_current_win()")
        self.lua("return vim.fn.setloclist(0, {}, ' ', {title = 'hits', items = {"
                 "{filename = 'part2.txt', lnum = 1, text = 'part2'},"
                 "{filename = 'part3.txt', lnum = 1, text = 'part3'}}})")
        self.command("lopen")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.command("lclose")
        self.wait_lua("return require('nvim_config.reopen').depth()", 2)
        before = ["part3.txt", "part2.txt", "main.txt"]
        self.assertEqual(before, self.lua(layout))
        # Stand somewhere other than the origin so a stray focus change shows.
        self.command("execute bufwinnr('part3.txt') .. 'wincmd w'")
        current = self.lua("return vim.api.nvim_get_current_win()")
        self.tmux("resize-window", "-t", "test:0", "-x", "120", "-y", "8")
        self.wait_lua("return vim.o.lines", 8)
        sizes = self.lua("return vim.fn.winrestcmd()")
        self.command("Reopen")
        self.assertIn("Not enough room to reopen the closed window", self.lua(
            "return vim.api.nvim_exec2('messages', {output=true}).output"))
        self.assertEqual(before, self.lua(layout))
        self.assertEqual(sizes, self.lua("return vim.fn.winrestcmd()"))
        self.assertEqual([1, current, 2], self.lua(
            "return {vim.fn.tabpagenr('$'), vim.api.nvim_get_current_win(), "
            "require('nvim_config.reopen').depth()}"))
        self.assertEqual("", self.lua("return vim.v.errmsg"))
        self.tmux("resize-window", "-t", "test:0", "-x", "120", "-y", "40")
        self.wait_lua("return vim.o.lines", 40)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 4)
        self.assertEqual(["part3.txt", "part2.txt", "main.txt", "loclist"], self.lua(layout))
        self.assertEqual(["quickfix", origin, "hits"], self.lua(
            "local info = vim.fn.getloclist(0, {filewinid = 0, title = 0}) "
            "return {vim.bo.buftype, info.filewinid, info.title}"))
        self.assertEqual(1, self.lua("return require('nvim_config.reopen').depth()"))

    def test_read_mode_mapping_restores_editing_and_statusline(self):
        cursor = self.lua("return vim.o.guicursor")
        options = self.lua("return {vim.wo.cursorline, vim.wo.relativenumber, vim.wo.scrolloff}")
        self.keys("Space", "r")
        self.wait_lua("return vim.w.read_mode_active == true", True)
        self.assertFalse(self.lua("return vim.bo.modifiable"))
        self.assertIn("StatuslineGeneralActive_1_read", self.statusline())
        self.keys("Escape")
        self.wait_lua("return vim.w.read_mode_active == true", False)
        self.assertTrue(self.lua("return vim.bo.modifiable"))
        self.assertEqual(cursor, self.lua("return vim.o.guicursor"))
        self.assertEqual(options, self.lua(
            "return {vim.wo.cursorline, vim.wo.relativenumber, vim.wo.scrolloff}"))
        self.assertNotIn("StatuslineGeneralActive_1_read", self.statusline())

    def test_read_mode_buffer_switch_restores_editing_of_previous_file(self):
        self.file("other.txt", "beta\ncharlie\n")
        self.keys("Space", "r")
        self.wait_lua("return vim.w.read_mode_active == true", True)
        self.command("edit other.txt")
        self.wait_lua("return vim.fn.expand('%:t')", "other.txt")
        self.assertTrue(self.lua("return vim.w.read_mode_active == true"))
        self.assertFalse(self.lua("return vim.bo.modifiable"))
        self.keys("Escape")
        self.wait_lua("return vim.w.read_mode_active == true", False)
        self.command("edit main.txt")
        self.wait_lua("return vim.fn.expand('%:t')", "main.txt")
        self.assertEqual([True, True], self.lua(
            "return {vim.bo[vim.fn.bufnr('main.txt')].modifiable, "
            "vim.bo[vim.fn.bufnr('other.txt')].modifiable}"))
        self.keys("i")
        self.tmux("send-keys", "-t", "test:0.0", "-l", "X")
        self.keys("Escape")
        self.wait_lua("return vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]", "Xalpha")

    def test_reopen_keeps_tab_local_directory(self):
        self.file("target.txt", "ROOT_TARGET\n")
        self.file("sub/editor.txt", "EDITOR\n")
        self.file("sub/target.txt", "SUB_TARGET\n")
        root = self.lua("return vim.fn.getcwd()")
        self.command("tabnew sub/editor.txt")
        self.command("tcd sub")
        self.command("tabclose")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return vim.fn.tabpagenr('$')", 2)
        self.assertEqual(1, self.lua("return vim.fn.haslocaldir(-1)"))
        self.assertEqual(root + "/sub", self.lua("return vim.fn.getcwd()"))
        self.command("edit target.txt")
        self.assertEqual("SUB_TARGET", self.lua("return vim.fn.getline(1)"))
        self.command("tabprevious")
        self.assertEqual(root, self.lua("return vim.fn.getcwd()"))

    def test_reopen_does_not_inherit_location_list(self):
        self.file("review.txt", "one\ntwo\n")
        self.command("rightbelow vsplit review.txt")
        self.command("wincmd h")
        self.command(
            "lgetexpr ['review.txt:2:1:LEFT TASK']")
        self.command("wincmd l")
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
        self.assertEqual("review.txt", self.lua("return vim.fn.expand('%:t')"))
        self.assertEqual(0, self.lua("return vim.fn.getloclist(0, {size = 0}).size"))
        self.command("wincmd h")
        self.assertEqual(1, self.lua("return vim.fn.getloclist(0, {size = 0}).size"))

    def test_reopen_restores_location_list_history(self):
        self.file("main.txt", "alpha\nbravo\n")
        self.command("edit")
        self.command("vsplit")
        self.command("lvimgrep /alpha/ main.txt")
        self.command("lvimgrep /bravo/ main.txt")
        current = ("local list = vim.fn.getloclist(0, {nr = 0, items = 0}) "
                   "return {list.nr, vim.fn.getloclist(0, {nr = '$'}).nr, list.items[1].text}")
        self.command("lolder")
        self.assertEqual([1, 2, "alpha"], self.lua(current))
        self.command("lnewer")
        self.assertEqual([2, 2, "bravo"], self.lua(current))
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
        self.assertEqual([2, 2, "bravo"], self.lua(current))
        self.command("lolder 1")
        self.assertEqual([1, 2, "alpha"], self.lua(current))
        # Closed while an older list is selected.
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
        self.assertEqual([1, 2, "alpha"], self.lua(current))
        self.command("lnewer")
        self.assertEqual([2, 2, "bravo"], self.lua(current))
        self.assertEqual("", self.lua("return vim.v.errmsg"))

    def test_reopen_restores_diff_mode(self):
        self.file("left.txt", "header\nvalue: before\nfooter\n")
        self.file("right.txt", "header\nvalue: after\nfooter\n")
        self.command("edit left.txt")
        self.command("diffthis")
        self.command("vert diffsplit right.txt")
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
        for _ in range(2):
            self.assertTrue(self.lua("return vim.wo.diff and vim.wo.scrollbind"))
            self.assertTrue(self.lua("return vim.fn.diff_hlID(2, 1) > 0"))
            self.command("wincmd w")

    def test_reopen_keeps_window_fixed_buffer(self):
        self.file("reference.txt", "reference\n")
        self.file("other.txt", "other\n")
        self.command("rightbelow vsplit reference.txt")
        self.command("setlocal winfixbuf")
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
        self.assertEqual(["reference.txt", True], self.lua(
            "return {vim.fn.expand('%:t'), vim.wo.winfixbuf}"))
        self.command("edit other.txt")
        self.assertIn("E1513", self.lua("return vim.v.errmsg"))
        self.assertEqual("reference.txt", self.lua("return vim.fn.expand('%:t')"))
        self.lua("vim.v.errmsg = '' return true")
        self.command("wincmd h")
        self.assertEqual(["main.txt", False], self.lua(
            "return {vim.fn.expand('%:t'), vim.wo.winfixbuf}"))

    def test_reopen_keeps_virtual_column_past_line_end(self):
        self.file("right.txt", "abc\n")
        self.command("rightbelow vsplit right.txt")
        self.command("set virtualedit=all")
        self.keys("2", "0", "|")
        self.wait_lua("return vim.fn.virtcol('.')", 20)
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
        self.assertEqual(["right.txt", 20, 16], self.lua(
            "return {vim.fn.expand('%:t'), vim.fn.virtcol('.'), vim.fn.winsaveview().coladd}"))

    def test_reopen_restores_the_jumplist_position_for_ctrl_i(self):
        for name in ("main", "first", "second"):
            self.file(f"{name}.txt", "".join(f"{name} {i}\n" for i in range(1, 13)))
        self.command("edit")
        self.command("rightbelow vsplit first.txt")
        self.command("clearjumps")
        self.keys("4", "j")
        self.wait_lua("return vim.fn.line('.')", 5)
        self.command("edit second.txt")
        self.keys("6", "j")
        self.wait_lua("return vim.fn.line('.')", 7)
        self.keys("C-o")
        self.wait_lua("return vim.fn.expand('%:t')", "first.txt")
        jumps = ("return {vim.fn.expand('%:t'), vim.fn.line('.'), vim.fn.getjumplist()[2], "
                 "vim.tbl_map(function(j) return {vim.fn.fnamemodify(vim.fn.bufname(j.bufnr), ':t'), j.lnum} end, "
                 "vim.fn.getjumplist()[1])}")
        expected = ["first.txt", 5, 0, [["first.txt", 5], ["second.txt", 7]]]
        self.assertEqual(expected, self.lua(jumps))
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)

        self.assertEqual(expected, self.lua(jumps))
        win = self.lua("return vim.api.nvim_get_current_win()")
        self.keys("C-i")
        self.wait_lua("return vim.fn.expand('%:t')", "second.txt")
        self.assertEqual([win, 7], self.lua(
            "return {vim.api.nvim_get_current_win(), vim.fn.line('.')}"))

    def test_reopen_restores_smoothscroll_offset_inside_wrapped_line(self):
        self.file("right.txt", " ".join(f"segment-{i:03d}" for i in range(300)) + "\nend marker\n")
        self.command("rightbelow vsplit right.txt")
        self.command("setlocal wrap smoothscroll")
        self.keys("g", "g", "C-e", "C-e", "C-e")
        self.wait_lua("return vim.fn.winsaveview().skipcol > 0", True)
        view = ("return {vim.fn.expand('%:t'), vim.fn.winsaveview().topline, "
                "vim.fn.winsaveview().skipcol, vim.fn.winwidth(0)}")
        before = self.lua(view)
        self.assertEqual(1, before[1])
        top = self.screen().splitlines()[1]
        self.assertIn("segment-0", top)
        self.assertNotIn("segment-000", top)
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)

        self.assertEqual(before, self.lua(view))
        self.wait_screen(top)
        self.assertEqual(top, self.screen().splitlines()[1])

    def test_reopen_restores_window_local_winbar(self):
        self.file("notes.txt", "notes\n")
        self.command("edit notes.txt")
        self.command("rightbelow vsplit")
        self.command("setlocal winbar=RIGHT_REVIEW")
        self.wait_screen("RIGHT_REVIEW")
        right = self.lua("return vim.fn.winnr()")
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)

        self.assertEqual(["notes.txt", right, "RIGHT_REVIEW"], self.lua(
            "return {vim.fn.expand('%:t'), vim.fn.winnr(), vim.wo.winbar}"))
        self.assertEqual("", self.lua("return vim.wo[vim.fn.win_getid(1)].winbar"))
        self.wait_screen("RIGHT_REVIEW")

    def test_reopen_restores_window_local_signcolumn(self):
        self.command("setlocal signcolumn=no")
        self.command("rightbelow vsplit")
        self.command("setlocal signcolumn=yes:4")
        info = "return {vim.fn.winnr(), vim.wo.signcolumn, vim.fn.getwininfo(vim.fn.win_getid())[1].textoff}"
        right = self.lua(info)
        left = self.lua("return {vim.wo[vim.fn.win_getid(1)].signcolumn, "
                        "vim.fn.getwininfo(vim.fn.win_getid(1))[1].textoff}")
        self.assertEqual("yes:4", right[1])
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)

        self.assertEqual(right, self.lua(info))
        self.assertEqual(left, self.lua("return {vim.wo[vim.fn.win_getid(1)].signcolumn, "
                                        "vim.fn.getwininfo(vim.fn.win_getid(1))[1].textoff}"))

    def test_reopen_keeps_window_fixed_height(self):
        self.file("main.txt", "".join(f"main {i}\n" for i in range(1, 101)))
        self.file("reference.txt", "".join(f"reference {i}\n" for i in range(1, 101)))
        self.command("edit")
        self.command("setlocal nowinfixheight")
        self.command("belowright 6split reference.txt")
        self.command("setlocal winfixheight")
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)

        self.assertEqual(["reference.txt", 2, True, 6], self.lua(
            "return {vim.fn.expand('%:t'), vim.fn.winnr(), vim.wo.winfixheight, "
            "vim.api.nvim_win_get_height(0)}"))
        self.assertFalse(self.lua("return vim.wo[vim.fn.win_getid(1)].winfixheight"))
        self.keys("C-w", "=")
        self.wait_lua("return vim.api.nvim_win_get_height(0)", 6)

    def test_reopen_keeps_window_local_spell(self):
        self.file("review.txt", "This is a sentennce for review.\n")
        self.command("edit review.txt")
        self.command("setlocal nospell")
        self.command("rightbelow vsplit")
        self.command("setlocal spell spelllang=en")
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)

        self.assertEqual([2, True], self.lua("return {vim.fn.winnr(), vim.wo.spell}"))
        self.assertFalse(self.lua("return vim.wo[vim.fn.win_getid(1)].spell"))
        self.keys("g", "g", "0", "]", "s")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)", [1, 10])
        self.assert_no_errors()

    def test_reopen_keeps_window_local_colorcolumn(self):
        self.file("main.txt", "0123456789abcdefghijklmnopqrstuvwxyz0123456789\n")
        self.command("edit")
        self.command("setlocal colorcolumn=20")
        self.command("rightbelow vsplit")
        self.command("setlocal colorcolumn=35")
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)

        self.assertEqual([2, "35"], self.lua("return {vim.fn.winnr(), vim.wo.colorcolumn}"))
        self.assertEqual("20", self.lua("return vim.wo[vim.fn.win_getid(1)].colorcolumn"))
        self.assert_no_errors()

    def test_reopen_keeps_preferred_column_on_short_line(self):
        line = "0123456789abcdefghijklmnopqrstuvwxyz\n"
        self.file("main.txt", line + "x\n" + line)
        self.command("edit")
        self.command("rightbelow vsplit")
        position = "return {vim.fn.winnr(), vim.fn.line('.'), vim.fn.col('.'), vim.fn.getcurpos()[5]}"
        for keys, curswant, col in (("20|", 20, 20), ("$", 2147483647, 36)):
            self.keys("g", "g", *keys, "j")
            self.wait_lua(position, [2, 2, 1, curswant])
            self.command("close")
            self.wait_lua("return require('nvim_config.reopen').depth()", 1)
            self.command("Reopen")
            self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)
            self.assertEqual([2, 2, 1, curswant], self.lua(position))
            self.keys("j")
            self.wait_lua(position, [2, 3, col, curswant])
        self.assert_no_errors()

    def test_reopen_keeps_window_local_scroll(self):
        self.file("main.txt", "".join(f"line {i}\n" for i in range(1, 101)))
        self.command("edit")
        self.command("rightbelow vsplit")
        self.command("setlocal scroll=3")
        state = "return {vim.fn.winnr(), vim.api.nvim_win_get_height(0), vim.wo.scroll}"
        before = self.lua(state)
        self.assertEqual([2, 3], [before[0], before[2]])
        self.keys("g", "g", "C-d")
        self.wait_lua("return vim.fn.line('.') > 1", True)
        landed = self.lua("return vim.fn.line('.')")
        self.keys("g", "g")
        self.wait_lua("return vim.fn.line('.')", 1)
        self.command("close")
        self.wait_lua("return require('nvim_config.reopen').depth()", 1)
        self.command("Reopen")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 2)

        self.assertEqual(before, self.lua(state))
        self.assertNotEqual(3, self.lua("return vim.wo[vim.fn.win_getid(1)].scroll"))
        self.keys("C-d")
        self.wait_lua("return vim.fn.line('.') > 1", True)
        self.assertEqual(landed, self.lua("return vim.fn.line('.')"))
        self.assert_no_errors()
