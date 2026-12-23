from tmux_case import TmuxCase


class Grep(TmuxCase):
    def test_rg_filter_sort_delete_and_jump_preserve_list_owner(self):
        self.file("a.txt", "needle keep\nneedle drop\nother\n")
        self.file("z.txt", "other\nneedle keep\n")
        owner = self.lua("return vim.api.nvim_get_current_win()")
        self.command("Grep needle")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.wait_lua("return vim.w.grep_status", "done")
        self.wait_lua("return #vim.fn.getloclist(0)", 3)
        self.assertEqual(owner, self.lua("return vim.fn.getloclist(0, {filewinid=0}).filewinid"))
        self.command("Lfilter /keep/")
        self.wait_lua("return #vim.fn.getloclist(0)", 2)
        self.assertEqual(["keep"], self.lua("return require('nvim_config.qflist.filter').get_filter_chain(0)"))
        self.keys("s", "n")
        self.wait_lua("return vim.w.sort_order", "asc")
        self.assertEqual(["a.txt", "z.txt"], self.lua(
            "local names={}; for _, i in ipairs(vim.fn.getloclist(0)) do "
            "names[#names+1]=vim.fn.fnamemodify(vim.fn.bufname(i.bufnr), ':t') end; return names"))
        self.keys("d", "d")
        self.wait_lua("return #vim.fn.getloclist(0)", 1)
        self.keys("Enter")
        self.wait_lua("return vim.fn.expand('%:t')", "z.txt")
        self.assertEqual(owner, self.lua("return vim.api.nvim_get_current_win()"))
        self.assertEqual([2, 0], self.lua("return vim.api.nvim_win_get_cursor(0)"))
        self.command("lclose")
        self.wait_lua("return #vim.api.nvim_tabpage_list_wins(0)", 1)
        self.command("lopen")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.assertEqual(1, self.lua("return #vim.fn.getloclist(0)"))
        self.assertEqual(owner, self.lua("return vim.fn.getloclist(0, {filewinid=0}).filewinid"))
        self.assertEqual(self.lua(f"return vim.w[{owner}].loclist_tag"),
                         self.lua("return vim.w.loclist_tag"))
        self.assertEqual(0, self.lua("return #require('nvim_config.launcher').GetRunningProcesses()"))

    def test_dd_honors_count(self):
        self.file("main.txt", "needle alpha\nneedle bravo\nneedle charlie\nneedle delta\n")
        self.command("Grep needle")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.wait_lua("return vim.w.grep_status", "done")
        self.wait_lua("return #vim.fn.getloclist(0)", 4)
        self.keys("g", "g", "2", "d", "d")
        self.wait_lua("return #vim.fn.getloclist(0)", 2)
        self.assertEqual([3, 4], self.lua(
            "local l={}; for _, i in ipairs(vim.fn.getloclist(0)) do l[#l+1]=i.lnum end; return l"))

    def test_lfilter_on_100k_results_keeps_owner_and_jump(self):
        for file in range(100):
            self.file(f"f{file:03}.txt", "".join(
                f"needle {'keepmark' if (file * 1000 + line) % 100 == 1 else 'dropmark'} {line}\n"
                for line in range(1000)))
        owner = self.lua("return vim.api.nvim_get_current_win()")
        self.command("Grep needle")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.wait_lua("return vim.w.grep_status", "done")
        self.wait_lua("return vim.fn.getloclist(0, {size=0}).size", 100000)
        # rg emits files in no fixed order; sort so the first result is known.
        self.keys("s", "n")
        self.wait_lua("return vim.w.sort_order", "asc")
        self.keys("g", "g")
        self.command("Lfilter /keepmark/")
        self.wait_lua("return vim.fn.getloclist(0, {size=0}).size", 1000)
        self.assertEqual(owner, self.lua("return vim.fn.getloclist(0, {filewinid=0}).filewinid"))
        self.assertEqual(1000, self.lua("return vim.fn.getloclist(" + str(owner) + ", {size=0}).size"))
        self.assertEqual(["keepmark"], self.lua("return require('nvim_config.qflist.filter').get_filter_chain(0)"))
        self.keys("g", "g", "Enter")
        self.wait_lua("return vim.fn.expand('%:t')", "f000.txt")
        self.assertEqual(owner, self.lua("return vim.api.nvim_get_current_win()"))
        self.assertEqual([2, 0], self.lua("return vim.api.nvim_win_get_cursor(0)"))
        self.assert_no_errors()

    def test_cfilter_keeping_most_of_50k_results_jumps_to_source(self):
        self.file("labels.txt", "".join(
            f"{'DROP_LABEL' if line == 0 or line % 100 == 99 else 'KEEP_LABEL'} {line}\n"
            for line in range(50000)))
        self.command("vimgrep /LABEL/j labels.txt")
        self.command("copen")
        self.wait_lua("return vim.fn.getqflist({size=0}).size", 50000)
        self.command("Cfilter /KEEP_LABEL/")
        self.wait_lua("return vim.fn.getqflist({size=0}).size", 49499)
        self.assertEqual(0, self.lua("return vim.fn.getqflist()[1].text:find('DROP') and 1 or 0"))
        self.keys("g", "g", "Enter")
        self.wait_lua("return vim.api.nvim_win_get_cursor(0)[1]", 2)
        self.assert_no_errors()

    def test_colder_after_cfilter_restores_unfiltered_results(self):
        self.file("main.txt", "needle keep alpha\nneedle drop beta\nneedle keep gamma\n")
        self.command("edit")
        self.command("vimgrep /needle/ main.txt")
        self.command("copen")
        self.wait_lua("return #vim.fn.getqflist()", 3)
        self.command("Cfilter /keep/")
        self.wait_lua("return #vim.fn.getqflist()", 2)
        self.wait_screen(":vimgrep /needle/ main.txt → keep")
        self.assertNotIn("main.txt|2 col 1-7| needle drop beta", self.screen())
        self.command("colder")
        self.wait_lua("return #vim.fn.getqflist()", 3)
        self.wait_screen("main.txt|2 col 1-7| needle drop beta")
        self.assertNotIn(":vimgrep /needle/ main.txt →", self.screen())
        self.assert_no_errors()

    def test_lolder_after_lfilter_restores_unfiltered_results(self):
        self.file("main.txt", "needle keep alpha\nneedle drop beta\nneedle keep gamma\n")
        owner = self.lua("return vim.api.nvim_get_current_win()")
        self.command("Grep needle")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.wait_lua("return vim.w.grep_status", "done")
        self.wait_lua("return #vim.fn.getloclist(0)", 3)
        self.command("Lfilter /keep/")
        self.wait_lua("return #vim.fn.getloclist(0)", 2)
        self.wait_screen("Search: needle → keep")
        self.assertNotIn("main.txt|2 col 1| needle drop beta", self.screen())
        self.command("lolder")
        self.wait_lua("return #vim.fn.getloclist(0)", 3)
        self.wait_screen("main.txt|2 col 1| needle drop beta")
        self.assertNotIn("Search: needle →", self.screen())
        self.assertEqual(owner, self.lua("return vim.fn.getloclist(0, {filewinid=0}).filewinid"))
        self.assertEqual(self.lua(f"return vim.w[{owner}].loclist_tag"),
                         self.lua("return vim.w.loclist_tag"))
        self.command("lnewer")
        self.wait_lua("return #vim.fn.getloclist(0)", 2)
        self.wait_screen("Search: needle → keep")
        self.assert_no_errors()

    def test_lfilter_label_survives_lclose_and_lopen(self):
        self.file("main.txt", "needle keep alpha\nneedle drop beta\nneedle keep gamma\n")
        self.command("Grep needle")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.wait_lua("return vim.w.grep_status", "done")
        self.wait_lua("return #vim.fn.getloclist(0)", 3)
        self.command("Lfilter /keep/")
        self.wait_lua("return #vim.fn.getloclist(0)", 2)
        self.wait_screen("Search: needle → keep")
        list_id = self.lua("return vim.fn.getloclist(0, {id=0}).id")
        self.command("lclose")
        self.wait_lua("return vim.bo.buftype", "")
        self.command("lopen")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.assertEqual(list_id, self.lua("return vim.fn.getloclist(0, {id=0}).id"))
        self.assertEqual([1, 3], self.lua(
            "local l={}; for _, i in ipairs(vim.fn.getloclist(0)) do l[#l+1]=i.lnum end; return l"))
        self.assertEqual(["keep"], self.lua("return require('nvim_config.qflist.filter').get_filter_chain(0)"))
        self.wait_screen("Search: needle → keep")
        self.assert_no_errors()

    def test_cfilter_label_belongs_to_quickfix_from_either_window(self):
        self.file("main.txt", "LOC alpha\nLOC beta\nQF KEEP one\nQF drop two\n")
        self.command("edit")
        owner = self.lua("return vim.api.nvim_get_current_win()")
        self.command("lvimgrep /LOC/ %")
        self.command("lopen")
        self.command("Lfilter /LOC/")
        location_status = ":lvimgrep /LOC/ main.txt → LOC"
        self.wait_screen(location_status)
        location_items = self.lua("return vim.fn.getloclist(0)")
        self.assertEqual(2, len(location_items))
        self.keys("C-w", "p")
        self.wait_lua("return vim.api.nvim_get_current_win()", owner)
        self.command("vimgrep /QF/ %")
        self.assertEqual(2, self.lua("return #vim.fn.getqflist()"))
        self.command("Cfilter /KEEP/")
        self.command("copen")
        self.assertEqual(self.lua("return vim.fn.getqflist({winid=0}).winid"),
                         self.lua("return vim.api.nvim_get_current_win()"))
        self.wait_screen(":vimgrep /QF/ main.txt → KEEP")
        self.assertEqual(["QF KEEP one"], self.lua(
            "return vim.tbl_map(function(item) return item.text end, vim.fn.getqflist())"))
        self.assertEqual(location_items, self.lua(f"return vim.fn.getloclist({owner})"))
        self.wait_screen(location_status)
        self.assertNotIn(location_status + " →", self.screen())

        self.command("Cfilter /one/")
        self.wait_screen(":vimgrep /QF/ main.txt → KEEP → one")
        self.assertEqual(1, self.lua("return #vim.fn.getqflist()"))
        self.assertEqual(location_items, self.lua(f"return vim.fn.getloclist({owner})"))
        self.wait_screen(location_status)
        self.assertNotIn(location_status + " →", self.screen())

    def test_visual_grep_keeps_final_multibyte_character(self):
        self.file("main.txt", "a한\na한\na글\nab\nab\n")
        self.command("edit")
        self.keys("g", "g", "0", "v", "l", "Space", "g")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.wait_lua("return vim.w.grep_status", "done")
        self.assertEqual([1, 2], self.lua(
            "local l={}; for _, i in ipairs(vim.fn.getloclist(0)) do l[#l+1]=i.lnum end; table.sort(l); return l"))
        self.assertIn("a한", self.lua("return vim.fn.getloclist(0, {title=0}).title"))
        self.command("lclose")
        self.command("edit")
        self.keys("4", "g", "g", "0", "v", "l", "Space", "g")
        self.wait_lua("return vim.w.grep_status", "done")
        self.assertEqual([4, 5], self.lua(
            "local l={}; for _, i in ipairs(vim.fn.getloclist(0)) do l[#l+1]=i.lnum end; table.sort(l); return l"))
        self.assert_no_errors()

    def test_diw_on_100k_results_keeps_remaining_and_cursor_target(self):
        self.file("main.txt", "".join(
            f"fbneedle {'keepmark' if n % 100 == 2 else 'dropmark'} row{n:06}\n"
            for n in range(1, 100001)))
        self.command("Grep fbneedle")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.wait_lua("return vim.w.grep_status", "done")
        self.wait_lua("return vim.fn.getloclist(0, {size=0}).size", 100000)
        self.keys("s", "n")
        self.wait_lua("return vim.w.sort_order", "asc")
        self.keys("g", "g", "0")
        self.keys("/", "d", "r", "o", "p", "m", "a", "r", "k", "Enter")
        self.keys("d", "i", "w")
        self.wait_lua("return vim.fn.getloclist(0, {size=0}).size", 1000)
        self.assertEqual(1, self.lua("return vim.api.nvim_win_get_cursor(0)[1]"))
        self.keys("g", "g", "Enter")
        self.wait_lua("return vim.fn.expand('%:t')", "main.txt")
        self.assertEqual(2, self.lua("return vim.api.nvim_win_get_cursor(0)[1]"))
        self.assert_no_errors()

    def test_noncapturing_group_pattern_searches_without_error(self):
        self.file("main.txt", "alpha\nbeta\nalpha second\n")
        for pat in ("(?:alpha)", "(alpha)"):
            self.command(f"Grep {pat}")
            self.wait_lua("return vim.bo.buftype", "quickfix")
            self.wait_lua("return vim.w.grep_status", "done")
            self.assertEqual([1, 3], self.lua(
                "local l={}; for _, i in ipairs(vim.fn.getloclist(0)) do l[#l+1]=i.lnum end; table.sort(l); return l"))
            self.command("lclose")
        self.assert_no_errors()

    def test_dd_before_current_quickfix_entry_keeps_current_entry(self):
        self.file("sample.txt", "needle first\nneedle second\nneedle target\n")
        self.command("edit sample.txt")
        self.command("vimgrep /needle/ sample.txt")
        self.wait_lua("return #vim.fn.getqflist()", 3)
        self.command("cc 3")
        self.command("copen")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.keys("g", "g", "d", "d")
        self.wait_lua("return #vim.fn.getqflist()", 2)
        self.assertEqual([2, 3], self.lua(
            "local l={}; for _, i in ipairs(vim.fn.getqflist()) do l[#l+1]=i.lnum end; return l"))
        self.assertEqual(2, self.lua("return vim.fn.getqflist({idx=0}).idx"))
        self.keys("C-w", "p")
        self.wait_lua("return vim.bo.buftype", "")
        self.command("cc")
        self.wait_lua("return vim.fn.line('.')", 3)
        self.assertEqual("sample.txt", self.lua("return vim.fn.expand('%:t')"))

    def test_dd_on_or_after_current_loclist_entry_adjusts_current_entry(self):
        self.file("sample.txt", "needle a\nneedle b\nneedle c\nneedle d\n")
        self.command("edit sample.txt")
        self.command("lvimgrep /needle/ sample.txt")
        self.wait_lua("return #vim.fn.getloclist(0)", 4)
        self.command("ll 2")
        self.command("lopen")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.keys("G", "d", "d")
        self.wait_lua("return #vim.fn.getloclist(0)", 3)
        self.assertEqual(2, self.lua("return vim.fn.getloclist(0, {idx=0}).idx"))
        self.keys("2", "G", "2", "d", "d")
        self.wait_lua("return #vim.fn.getloclist(0)", 1)
        self.assertEqual(1, self.lua("return vim.fn.getloclist(0, {idx=0}).idx"))

    def check_sn_keeps_current_entry(self, loclist):
        self.file("sample.txt", "needle first\nneedle second\nneedle third\n")
        self.command("edit sample.txt")
        prefix, get = ("l", "vim.fn.getloclist(0") if loclist else ("", "vim.fn.getqflist(")
        what = ", {idx=0}" if loclist else "{idx=0}"
        self.command(f"{prefix}vimgrep /needle/ sample.txt")
        self.wait_lua(f"return #{get})", 3)
        self.command("ll 2" if loclist else "cc 2")
        self.command("lopen" if loclist else "copen")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        for order, lines in (("asc", [1, 2, 3]), ("desc", [3, 2, 1])):
            self.keys("s", "n")
            self.wait_lua("return vim.w.sort_order", order)
            self.assertEqual(lines, self.lua(
                "local l={}; for _, i in ipairs(" + get + ")) do l[#l+1]=i.lnum end; return l"))
            self.assertEqual(2, self.lua(f"return {get}{what}).idx"))
        self.keys("C-w", "p")
        self.wait_lua("return vim.bo.buftype", "")
        self.command("normal! G")
        self.wait_lua("return vim.fn.line('.')", 3)
        self.command("ll" if loclist else "cc")
        self.wait_lua("return vim.fn.line('.')", 2)
        self.assertEqual("sample.txt", self.lua("return vim.fn.expand('%:t')"))
        self.assert_no_errors()

    def test_sn_keeps_current_quickfix_entry(self):
        self.check_sn_keeps_current_entry(loclist=False)

    def test_sn_keeps_current_loclist_entry(self):
        self.check_sn_keeps_current_entry(loclist=True)

    def check_diw_keeps_cursor_on_next_result(self, first, loclist):
        for name, text in ((first, "needle first"), ("b.txt", "needle drop"),
                           ("c.txt", "needle next"), ("d.txt", "needle later")):
            self.file(name, text + "\n")
        self.command("edit b.txt")
        prefix, get = ("l", "vim.fn.getloclist(0)") if loclist else ("", "vim.fn.getqflist()")
        self.command(f"{prefix}vimgrep /needle/ *.txt")
        self.wait_lua(f"return #{get}", 4)
        self.command(f"{prefix}open" if loclist else "copen")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        names = ("local l={}; for _, i in ipairs(" + get + ") do "
                 "l[#l+1]=vim.fn.fnamemodify(vim.fn.bufname(i.bufnr), ':t') end; return l")
        self.assertEqual([first, "b.txt", "c.txt", "d.txt"], self.lua(names))
        self.keys("g", "g", "j", "$")
        self.wait_lua("return vim.fn.expand('<cword>')", "drop")
        self.keys("d", "i", "w")
        self.wait_lua(f"return #{get}", 2)
        self.assertEqual(["c.txt", "d.txt"], self.lua(names))
        self.assertEqual(1, self.lua("return vim.api.nvim_win_get_cursor(0)[1]"))
        self.keys("Enter")
        self.wait_lua("return vim.fn.expand('%:t')", "c.txt")

    def test_diw_with_pipe_in_filename_keeps_cursor_on_next_quickfix_result(self):
        self.check_diw_keeps_cursor_on_next_result("a|drop.txt", loclist=False)

    def test_diw_with_plain_filename_keeps_cursor_on_next_quickfix_result(self):
        self.check_diw_keeps_cursor_on_next_result("a-drop.txt", loclist=False)

    def test_diw_with_pipe_in_filename_keeps_cursor_on_next_loclist_result(self):
        self.check_diw_keeps_cursor_on_next_result("a|drop.txt", loclist=True)

    def check_word_delete_moves_current_entry(self, rows, current, key, kept, expected, loclist):
        self.file("sample.txt", "".join(f"needle {row}\n" for row in rows))
        self.command("edit sample.txt")
        prefix, get = ("l", "vim.fn.getloclist(0") if loclist else ("", "vim.fn.getqflist(")
        what = ", {idx=0}" if loclist else "{idx=0}"
        self.command(f"{prefix}vimgrep /needle/ sample.txt")
        self.wait_lua(f"return #{get})", len(rows))
        self.command(f"ll {current}" if loclist else f"cc {current}")
        self.command("lopen" if loclist else "copen")
        self.wait_lua("return vim.bo.buftype", "quickfix")
        self.keys("g", "g", "$")
        self.wait_lua("return vim.fn.expand('<cword>')", "drop")
        self.keys(*key)
        self.wait_lua(f"return #{get})", len(kept))
        self.assertEqual(kept, self.lua(
            "local l={}; for _, i in ipairs(" + get + ")) do l[#l+1]=i.lnum end; return l"))
        self.assertEqual(kept.index(expected) + 1, self.lua(f"return {get}{what}).idx"))
        self.assertEqual(1, self.lua("return vim.api.nvim_win_get_cursor(0)[1]"))
        self.keys("C-w", "p")
        self.wait_lua("return vim.bo.buftype", "")
        self.command("normal! gg")
        self.wait_lua("return vim.fn.line('.')", 1)
        self.command("ll" if loclist else "cc")
        self.wait_lua("return vim.fn.line('.')", expected)
        self.assertEqual("sample.txt", self.lua("return vim.fn.expand('%:t')"))
        self.assert_no_errors()

    def test_diw_keeps_current_quickfix_entry(self):
        self.check_word_delete_moves_current_entry(
            ["drop", "b", "c", "d"], 3, "diw", [2, 3, 4], 3, loclist=False)

    def test_diw_keeps_current_loclist_entry(self):
        self.check_word_delete_moves_current_entry(
            ["drop", "b", "c", "d"], 3, "diw", [2, 3, 4], 3, loclist=True)

    def test_daw_on_current_quickfix_entry_moves_to_next_result(self):
        self.check_word_delete_moves_current_entry(
            ["drop", "b", "drop", "drop", "e"], 3, "daw", [2, 5], 5, loclist=False)

    def test_diw_on_last_current_loclist_entry_moves_to_last_result(self):
        self.check_word_delete_moves_current_entry(
            ["drop", "b", "c", "drop"], 4, "diw", [2, 3], 3, loclist=True)
