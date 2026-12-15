import os
import re
import statistics
import time
import unittest

from tmux_case import TmuxCase


ROWS = 36000
STRIDE = 2000


def lua_rows(value):
    return "".join(
        f'local row{i:05} = "{value if i % STRIDE == STRIDE // 2 else "same"}" -- marker {i:05}\n'
        for i in range(1, ROWS + 1))


def markers(screen, side):
    # Split the vertical diff at the window separator; keep each side's markers.
    found = []
    for line in screen.splitlines():
        if "row" not in line or "│" not in line:
            continue
        part = line.split("│")[side]
        found.extend(re.findall(r"marker (\d+)", part))
    return found


class FirstPageDelayCase(TmuxCase):
    # Not a test* method: DiffFirstPageTest runs it once per fresh TUI.
    def measure_first_ctrl_f(self):
        self.file("left.lua", lua_rows("old"))
        self.file("right.lua", lua_rows("new"))
        self.command("edit left.lua")
        self.command("vertical diffsplit right.lua")
        self.keys("-l", "gg")
        self.wait_lua("return vim.fn.line('w0') == 1 and vim.fn.mode() == 'n'", True)
        deadline = time.monotonic() + self.timeout
        while True:
            screen = self.screen()
            left, right = markers(screen, 0), markers(screen, 1)
            if left[:1] == ["00001"] and right[:1] == ["00001"]:
                break
            self.assertLess(time.monotonic(), deadline, screen)
            time.sleep(0.005)
        before = (left, right)
        start = time.monotonic_ns()
        self.keys("C-f")
        while True:
            screen = self.screen()
            left, right = markers(screen, 0), markers(screen, 1)
            if left and right and left != before[0] and right != before[1]:
                self.elapsed = (time.monotonic_ns() - start) / 1e6
                break
            self.assertLess(time.monotonic_ns() - start, self.timeout * 1e9, screen)
            time.sleep(0.005)
        # Both windows scrolled together and show the same changed hunk.
        self.wait_lua("local t = {} for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do "
                      "t[#t+1] = vim.fn.getwininfo(w)[1].topline end "
                      "return t[1] == t[2] and t[1] > 1", True)
        screen = self.screen()
        changed = [line for line in screen.splitlines() if '"old"' in line or '"new"' in line]
        self.assertTrue(changed, screen)
        for line in changed:
            left_part, right_part = line.split("│")[:2]
            self.assertIn('"old"', left_part)
            self.assertIn('"new"', right_part)
            self.assertEqual(re.findall(r"marker (\d+)", left_part),
                             re.findall(r"marker (\d+)", right_part))


class DiffFirstPageTest(unittest.TestCase):
    def test_first_ctrl_f_in_large_folded_lua_diff(self):
        # Measure the first scroll in a fresh TUI for every sample.
        samples = []
        for _ in range(3):
            case = FirstPageDelayCase("measure_first_ctrl_f")
            result = unittest.TestResult()
            case.run(result)
            for _, failure in result.errors + result.failures:
                self.fail(failure)
            samples.append(case.elapsed)
        if os.environ.get("NVIM_PERF_VERBOSE"):
            print(f"\nfirst Ctrl-F ms: {samples}", flush=True)
        self.assertLessEqual(statistics.median(samples), 100, samples)


class DiffHighlightTest(TmuxCase):
    def test_large_lua_diff_highlights_long_comments_and_strings(self):
        for name, value in (("left.lua", "old"), ("right.lua", "new")):
            lines = ["--[=[\n"] + ["comment body\n"] * 1498 + ["]=]\n"]
            lines += ["local text = [=[\n"] + ["string body\n"] * 1498 + ["]=]\n"]
            lines[1199] = f"{value} comment\n"
            lines[2699] = f"{value} string\n"
            self.file(name, "".join(lines))
        self.command("edit left.lua")
        self.command("vertical diffsplit right.lua")
        for row, capture in ((1200, "comment"), (2700, "string")):
            self.command(str(row))
            self.wait_screen(f"old {capture}")
            self.wait_screen(f"new {capture}")
            self.assertTrue(self.lua(f"""
                for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
                    local buf = vim.api.nvim_win_get_buf(win)
                    local highlights = vim.inspect_pos(buf, {row - 1}, 0).treesitter
                    if not vim.iter(highlights):any(function(hl)
                        return hl.capture == '{capture}'
                    end) then
                        return false
                    end
                end
                return true
            """), capture)


if __name__ == "__main__":
    unittest.main()
