"""Reading and moving through rendered Markdown: wrapping, tables, details."""

import os
import re
import shutil
import time
from unittest import mock

from tmux_case import ROOT, TmuxCase

DETAILS = ('top\n\n<details>\n<summary>S</summary>\nalpha one\n\nbeta two\n\ngamma\n</details>\n\n'
           'after one\nafter two\n\nend\n')
SMALL_DETAILS = 'top\n\n<details>\n<summary>S</summary>\nbeta\n</details>\n\nend\n'


def words(count, prefix='w'):
    return ' '.join(f'{prefix}{i:02d}' for i in range(count))


def cells(line):
    """[(char, background)] of one `capture-pane -e` row; reverse video is a background."""
    out, background, reverse = [], None, False
    for sgr, char in re.findall(r'\x1b\[([\d;:]*)m|([^\x1b])', line):
        if char:
            out.append((char, 'reverse' if reverse else background))
            continue
        codes = re.split('[;:]', sgr or '0')
        while codes:
            code = codes.pop(0) or '0'
            if code in ('38', '48'):
                size = 4 if codes[0] == '2' else 2
                if code == '48':
                    background = ','.join(codes[:size])
                del codes[:size]
            elif code == '0':
                background, reverse = None, False
            elif code == '49':
                background = None
            elif code in ('7', '27'):
                reverse = code == '7'
            elif 40 <= int(code) <= 47 or 100 <= int(code) <= 107:
                background = code
    return out


class MarkdownLayout(TmuxCase):
    def setUp(self):
        with mock.patch.dict(os.environ, RENDERMARK_IMG_STUB='1'):
            super().setUp()

    def show(self, text, columns, rows, *keys):
        self.tmux('resize-window', '-t', 'test', '-x', str(columns), '-y', str(rows))
        self.wait_lua('return vim.o.columns', columns)
        self.file('t.md', text)
        self.command('edit t.md')
        self.press(*keys)

    def press(self, *keys):
        for key in keys:
            self.keys(key)
        self.settle()

    def ex(self, command):
        self.command(command)
        self.settle()

    def settle(self):
        """Wait until the screen stops changing."""
        last, same = None, 0
        deadline = time.monotonic() + self.timeout
        while same < 5:
            screen = self.screen()
            last, same = screen, same + 1 if screen == last else 0
            self.assertLess(time.monotonic(), deadline, 'screen never settled')
            time.sleep(0.05)

    def click(self, column, row):
        """1-based screen cell."""
        for end in 'Mm':
            self.tmux('send-keys', '-t', 'test:0.0', '-l', f'\x1b[<0;{column};{row}{end}')
        self.settle()

    def rows(self):
        return self.screen().splitlines()

    def row_of(self, text):
        return next((i for i, row in enumerate(self.rows()) if text in row), None)

    def line_of(self, text):
        """Row containing `text`, without the number column."""
        return self.rows()[self.row_of(text)][6:].strip()

    def top(self, count):
        """First text rows below the winbar, without the number column."""
        return [row[6:].strip() for row in self.rows()[1:count + 1]]

    def cursor(self):
        return self.lua('return vim.api.nvim_win_get_cursor(0)')

    def winline(self):
        return self.lua('return vim.fn.winline()')

    def buffer(self):
        return self.lua('return vim.api.nvim_buf_get_lines(0, 0, -1, false)')

    def styled(self):
        screen = self.tmux('capture-pane', '-p', '-e', '-t', 'test:0.0')
        return [cells(line) for line in screen.splitlines()]

    def backgrounds(self, text):
        """Backgrounds of each occurrence of `text` above the status line."""
        found = []
        for row in self.styled()[:-2]:
            plain = ''.join(char for char, _ in row)
            for match in re.finditer(re.escape(text), plain):
                found.append({background for _, background in row[match.start():match.end()]})
        return found

    # Quotes, rules and code

    def test_rule_keeps_the_quote_bar_and_list_indent(self):
        self.show('> above\n>\n> ---\n>\n> below\n\n- item\n\n  ---\n\nend\n', 60, 30, 'G')
        rules = [row[6:] for row in self.rows() if '────' in row]
        self.assertEqual(2, len(rules))
        self.assertRegex(rules[0], '^▎ ─')
        self.assertRegex(rules[1], '^  ─')

    def test_quoted_code_keeps_the_bar_on_every_row(self):
        self.show('> intro\n> ```lua\n> local a = 1\n> ```\n> outro\n\nend\n', 60, 30, 'G')
        self.assertTrue(all(row[6:7] == '▎' for row in self.rows()[1:6]), self.screen())
        self.assertIn('lua', self.rows()[2])
        self.assertNotIn('>', self.screen())

    # <br>

    def test_br_continuation_keeps_list_indent_and_quote_bar(self):
        self.show('- item one<br>second line\n\n> quoted<br>next\n\nend\n', 60, 30, 'G')
        first, second = self.rows()[1:3]
        self.assertEqual(first.index('item'), second.index('second'))
        self.assertRegex(self.rows()[self.row_of('next')], '▎ next')

    def test_br_right_after_quoted_code(self):
        self.show('> ```lua\n> x\n> ```\n> first<br>second\n\nend\n', 60, 30, 'G')
        self.assertNotIn('<br>', self.screen())
        self.assertEqual(self.row_of('first') + 1, self.row_of('second'))

    def test_br_tail_renders_inline_markup(self):
        self.show('start<br>**bold** tail *it*\n\nend\n', 60, 30, 'G')
        self.assertEqual('bold tail it', self.rows()[2].strip())

    def test_br_tail_wraps_to_its_last_word(self):
        self.show('start<br>' + 'word ' * 32 + 'LASTWORD\n\nend\n', 50, 30, 'G')
        self.assertIn('LASTWORD', self.screen())
        self.assertEqual(32, len(re.findall(r'\bword\b', self.screen())))

    # Tables

    def test_table_on_the_first_line_has_a_top_border(self):
        self.show('| a | b |\n|---|---|\n| 1 | 2 |\n\nend\n', 60, 30, 'G')
        self.assertIn('┌───┬───┐', self.screen())

    def test_table_cell_with_a_tab_stays_on_one_row(self):
        self.show('x\n\n| a\tz | b |\n|---|---|\n| 1 | q\tr |\n\nend\n', 60, 30, 'G')
        self.assertRegex(self.screen(), r'│ a +z +│ b')
        self.assertRegex(self.screen(), r'│ q +r +│')
        bars = {tuple(m.start() for m in re.finditer('│', row)) for row in self.rows()[:-2] if '│' in row}
        self.assertEqual(1, len(bars))

    def test_table_shows_search_matches(self):
        self.show('x\n\n| a | b |\n|---|---|\n| NEEDLE | 2 |\n\nplain NEEDLE\n\nend\n', 60, 30)
        self.ex('set hlsearch')
        self.press('/', 'NEEDLE', 'Enter', 'G')
        cell, plain = self.backgrounds('NEEDLE')
        self.assertEqual(plain, cell)
        self.assertNotEqual(self.backgrounds('end')[0], cell)

    def test_table_shows_the_visual_selection(self):
        self.show('x\n\n| aa | bb |\n|---|---|\n| cc | dd |\n| ee | ff |\n\nend\n', 60, 30, '3G', 'V', '3j')
        normal = self.backgrounds('end')[0]
        for text in ('aa', 'cc', 'dd', 'ee'):
            self.assertNotEqual(normal, self.backgrounds(text)[0], text)

    def test_wrapped_table_cell_shows_search_and_selection(self):
        text = 'x\n\n| a | b |\n|---|---|\n| ' + 'long words ' * 12 + 'NEEDLE | 2 |\n\nplain NEEDLE\n\nend\n'
        self.show(text, 60, 30)
        self.ex('set hlsearch')
        self.press('/', 'NEEDLE', 'Enter', 'G')
        cell, plain = self.backgrounds('NEEDLE')
        self.assertEqual(plain, cell)
        self.ex('nohlsearch')
        self.press('5G', 'V')
        normal = self.backgrounds('end')[0]
        self.assertTrue(all(b != normal for b in self.backgrounds('words')), self.backgrounds('words'))

    def test_table_keeps_its_height_under_the_cursor(self):
        self.show('intro\n\n| name | desc |\n|---|---|\n| a | ' + 'long words here ' * 5
                  + '|\n| b | x |\n\nTAIL\n', 60, 20)
        before = self.rows()
        self.press('5G')
        self.assertEqual(before.index(next(r for r in before if 'TAIL' in r)), self.row_of('TAIL'))
        self.assertNotIn('| a |', self.screen())

    def test_click_enters_the_clicked_table_character(self):
        self.show('x\n\n| alpha | bravo |\n|---|---|\n| c | d |\n\nend\n', 60, 16, 'G')
        row = self.row_of('bravo')
        self.click(self.rows()[row].index('bravo') + 1, row + 1)
        self.assertEqual([3, 10], self.cursor())

    def test_click_enters_a_wrapped_table_cell_row(self):
        line = '| a | ' + ' '.join(f'x{i:02d}' for i in range(30)) + ' |'
        self.show(f'x\n\n| h | i |\n|---|---|\n{line}\n\nend\n', 60, 20, 'G')
        row = self.row_of('x25')
        self.assertGreater(row, self.row_of('x00'))
        self.click(self.rows()[row].index('x25') + 1, row + 1)
        self.assertEqual([5, line.index('x25')], self.cursor())

    # Wrapped prose

    def test_wrapped_rows_show_search_matches(self):
        self.show('alpha ' * 7 + 'NEEDLE beta beta\n\nplain NEEDLE\n\nend\n', 50, 30)
        self.ex('set hlsearch')
        self.press('/', 'NEEDLE', 'Enter', 'G')
        self.assertNotIn('NEEDLE', self.rows()[1])
        wrapped, plain = self.backgrounds('NEEDLE')
        self.assertEqual(plain, wrapped)
        self.assertNotEqual(self.backgrounds('end')[0], wrapped)

    def test_wrapped_rows_show_the_visual_selection(self):
        self.show('# H\n' + 'alpha ' * 25 + '\n\nend\n', 50, 30, '2G', 'V', 'j')
        normal = self.backgrounds('end')[0]
        found = self.backgrounds('alpha')
        self.assertGreaterEqual(len(found), 24)
        self.assertTrue(all(b != normal for b in found), found)

    def test_windows_of_different_width_wrap_separately(self):
        self.show(words(60) + '\n\nend\n', 130, 30, 'G')
        self.ex('vsplit')
        self.ex('vertical resize 90')
        edge = self.rows()[1].index('│')
        for side in ('\n'.join(r[:edge] for r in self.rows()), '\n'.join(r[edge:] for r in self.rows())):
            self.assertEqual(words(60).split(), re.findall(r'w\d\d', side))

    def test_click_on_a_wrapped_row_moves_to_that_character(self):
        line = 'one two three four five six seven eight nine ten ' * 3
        self.show(line + '\n\nend\n', 50, 30, 'G')
        rows = self.rows()
        self.click(20, 3)
        lnum, column = self.cursor()
        self.assertEqual(1, lnum)
        first = rows[1][5:].strip()
        expected = line.index(rows[2].strip(), len(first)) + 19 - (len(rows[2]) - len(rows[2].lstrip()))
        self.assertEqual(expected, column)

    def test_wrapped_row_keeps_diagnostic_text(self):
        self.show('x\n\n' + 'one two three four five six seven eight nine ten ' * 3
                  + '\n\nshort line\n\nend\n', 50, 30, 'G')
        self.ex('lua local ns=vim.api.nvim_create_namespace("d"); vim.diagnostic.config({virtual_text=true}); '
                'vim.diagnostic.set(ns,0,{{lnum=2,col=0,message="BROKEN"},{lnum=4,col=0,message="CONTROL"}})')
        self.assertIn('CONTROL', self.screen())
        self.assertIn('BROKEN', self.screen())

    def test_paragraph_with_an_image_wraps(self):
        self.show('see a very long sentence with several words in it and ![i](x.png) '
                  'then more words until ENDWORD\n\nend\n', 50, 30, 'G')
        self.assertIn('ENDWORD', self.screen())

    def test_scrolling_reaches_the_end_of_a_tall_paragraph(self):
        self.show('top\n\n' + words(150) + '\n\nafter\n', 40, 14)
        seen = set()
        for _ in range(30):
            seen.update(re.findall(r'w\d+', self.screen()))
            self.press('C-e')
        self.assertEqual(set(words(150).split()), seen)

    def test_zb_moves_the_cursor_row_to_the_bottom(self):
        text = '\n\n'.join(' '.join(f'p{p}_{i:02d}' for i in range(24)) for p in range(8)) + '\n'
        self.show(text, 40, 16, '13G', 'z', 'z')
        middle = self.winline()
        self.press('z', 'b')
        self.assertGreater(self.winline(), middle)
        # The whole cursor line fits above the bottom edge.
        self.assertIn('p6_23', self.screen())
        self.assertNotIn('p7_00', self.screen())

    def test_paragraph_stays_wrapped_under_the_cursor(self):
        self.show('top\n\n' + words(60) + '\n\nafter\n', 40, 16)
        after = self.row_of('after')
        self.press('3G')
        self.assertIn('w59', self.screen())
        self.assertEqual(after, self.row_of('after'))

    def test_gj_and_j_step_through_wrapped_rows(self):
        self.show('top\n\n' + words(60) + '\n\nafter\n', 40, 16, '3G')
        for key in ('gj', 'j'):
            line = self.winline()
            self.press(key)
            self.assertEqual(3, self.cursor()[0])
            self.assertEqual(line + 1, self.winline())
        self.press('gk', 'k')
        self.assertEqual([3, 0], self.cursor())

    def test_setext_heading_keeps_its_height_under_the_cursor(self):
        self.show('Title\n=====\n\nbody\n\nmore\n', 40, 14)
        body = self.row_of('body')
        for _ in range(3):
            self.press('j')
            self.assertEqual(body, self.row_of('body'))

    def test_cursor_in_one_window_leaves_the_other_wrapped(self):
        self.show(words(40) + '\n\nx\n\nend\n', 50, 30, 'G')
        self.ex('split')
        self.press('gg')
        self.assertEqual(2, self.screen().count('w39'))

    def test_line_end_keeps_the_document_in_view(self):
        self.show('# Head\n\n' + words(40) + '\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nend\n', 40, 16, '3G', '$')
        self.assertEqual(0, self.lua('return vim.fn.winsaveview().leftcol'))
        self.assertIn('Head', self.screen())
        self.assertIn('┌───┬───┐', self.screen())

    def test_scrolloff_keeps_a_context_row(self):
        self.show(''.join(f'line{i}\n' for i in range(30)), 50, 16, 'gg', '14j')
        height = self.lua('return vim.api.nvim_win_get_height(0)')
        self.assertEqual(15, self.cursor()[0])
        self.assertEqual(height - 1, self.winline())

    def test_substitute_confirm_shows_the_match_once(self):
        self.show('# H\n\n' + 'alpha ' * 14 + 'NEEDLE tail\n\nend\n', 50, 14)
        self.command('%s/NEEDLE/X/gc', wait=False)
        self.wait_screen('replace with')
        self.settle()
        shown = [row for row in self.rows() if 'NEEDLE' in row and 'replace' not in row and '%s/' not in row]
        self.assertEqual(1, len(shown), self.screen())
        self.press('y')
        self.assertIn('X tail', self.buffer()[2])

    def test_split_renders_both_positions(self):
        text = '\n\n'.join(f'## Sec{i}\n\n**bold{i}** ' + words(20, f'p{i}_') for i in range(20)) + '\n'
        self.show(text, 50, 30, 'gg')
        self.ex('split')
        self.press('G')
        self.assertIn('Sec0', self.screen())
        self.assertIn('Sec19', self.screen())
        self.assertNotIn('## Sec', self.screen())
        self.assertIn('p19_19', self.screen())

    # <details>

    def test_jump_into_details_reveals_the_target(self):
        self.show(DETAILS, 50, 16)
        self.ex('7')
        self.assertEqual(7, self.cursor()[0])
        self.assertIn('beta two', self.screen())

    def test_mark_into_details_reveals_the_target(self):
        self.show(DETAILS, 50, 16)
        self.ex('lua vim.api.nvim_buf_set_mark(0, "a", 9, 0, {})')
        self.press("'", 'a')
        self.assertEqual(9, self.cursor()[0])
        self.assertIn('gamma', self.screen())

    def test_counted_j_and_k_count_details_as_one_row(self):
        self.show(DETAILS, 50, 16, 'gg', '5j')
        self.assertEqual(13, self.cursor()[0])
        self.press('5k')
        self.assertEqual(1, self.cursor()[0])

    def test_j_keeps_the_column_across_details(self):
        self.show('top line abcdef\nsecond abcdefgh\n\n<details>\n<summary>S</summary>\nbody abcdefgh\n'
                  '</details>\nafter abcdefgh\n', 50, 16, '1G', '0', '8l', 'j', 'j', 'j', 'j')
        self.assertEqual([8, 8], self.cursor())

    def test_cursor_row_shows_the_details_source(self):
        self.show(SMALL_DETAILS, 50, 16, '3G', 'w')
        self.assertIn('<details>', self.screen())
        self.assertIn('▶ S', self.screen())

    def test_undo_inside_details_reveals_the_change(self):
        self.show(SMALL_DETAILS, 50, 16, '3G', 'za', '5G', 'A', ' EDIT', 'Escape')
        self.press('3G', 'za')
        self.assertNotIn('EDIT', self.screen())
        self.press('G', 'u')
        self.assertEqual('beta', self.buffer()[4])
        self.assertIn('beta', self.screen())

    def test_click_on_the_marker_toggles_details(self):
        self.show(SMALL_DETAILS, 50, 12)
        row = self.row_of('▶')
        self.click(self.rows()[row].index('▶') + 1, row + 1)
        self.assertIn('beta', self.screen())
        time.sleep(0.6)  # past 'mousetime', so this is not a double click
        self.press('gg')
        row = self.row_of('▼')
        self.click(self.rows()[row].index('▼') + 1, row + 1)
        self.assertNotIn('beta', self.screen())

    def test_nested_details_on_one_row_open_separately(self):
        self.show('<details><summary>Outer</summary><details><summary>Inner</summary>BODY</details></details>'
                  '\n\nEND\n', 120, 40)
        self.ex('MarkdownDetailsToggle')
        self.press('G')
        self.assertEqual('▼ Outer ▶ Inner', self.line_of('Outer'))
        self.press('gg', '0', 'fB')
        self.ex('MarkdownDetailsToggle')
        self.press('G')
        self.assertEqual('▼ Outer ▼ InnerBODY', self.line_of('Outer'))
        self.press('gg', '0')
        self.ex('MarkdownDetailsToggle')
        self.press('G')
        self.assertEqual('▶ Outer', self.line_of('Outer'))

    def test_text_after_one_row_details_stays_visible(self):
        self.show('<details><summary>Notes</summary>HIDDEN</details> VISIBLE\n\nEND\n', 120, 40, 'G')
        self.assertEqual('▶ Notes VISIBLE', self.line_of('Notes'))
        self.press('gg')
        self.ex('MarkdownDetailsToggle')
        self.press('G')
        self.assertEqual('▼ NotesHIDDEN VISIBLE', self.line_of('Notes'))

    def test_text_after_multiline_details_stays_visible(self):
        self.show('<details>\n<summary>S</summary>\nbody\n</details> TRAIL\n\nEND\n', 120, 14, 'G')
        self.assertEqual(['▶ S', 'TRAIL', '', 'END'], self.top(4))
        self.press('gg', 'j')
        self.assertEqual([4, 0], self.cursor())
        self.press('k')
        self.assertEqual([1, 0], self.cursor())
        self.ex('MarkdownDetailsToggle')
        self.press('G')
        self.assertIn('body', self.screen())
        self.assertEqual('TRAIL', self.line_of('TRAIL'))
        self.press('4G')
        self.ex('MarkdownDetailsToggle')
        self.press('G')
        self.assertEqual(['▶ S', 'TRAIL', '', 'END'], self.top(4))

    def test_multiline_details_without_text_after_fold_to_one_row(self):
        self.show('<details>\n<summary>S</summary>\nbody\n</details>  \n\nEND\n', 120, 14, 'G')
        self.assertEqual(['▶ S', '', 'END'], self.top(3))

    def test_body_before_the_closing_tag_stays_hidden(self):
        for body in ('body', '- item', '- [ ] item', '### head', '1. item', '> quote', '[l](u) `c` <u>x</u><br>y',
                     '<details><summary>I</summary>x</details>'):
            with self.subTest(body):
                self.show('<details>\n<summary>S</summary>\n\ntext\n\n' + body
                          + '</details> TRAIL\n\nEND\n', 120, 14, 'G')
                self.assertEqual(['▶ S', 'TRAIL', '', 'END'], self.top(4))

    def test_nested_details_keep_their_own_text_after(self):
        self.show('<details>\n<summary>Outer</summary>\n<details>\n<summary>Inner</summary>\nbody\n'
                  '</details> ONE</details> TWO\n\nEND\n', 120, 14, 'G')
        self.assertEqual(['▶ Outer', 'TWO', '', 'END'], self.top(4))
        self.press('6G')
        self.ex('MarkdownDetailsToggle')
        self.press('G')
        self.assertEqual(['▼', 'Outer', '▶ Inner', 'ONE TWO', '', 'END'],
                         self.top(6))

    def test_details_closed_right_after_opening_hide_the_body(self):
        self.show(SMALL_DETAILS, 50, 16, '3G', 'z', 'o', 'z', 'c')
        self.assertNotIn('beta', self.screen())

    def test_text_after_details_keeps_its_quote_and_indent(self):
        self.show('> <details>\n> <summary>Q</summary>\n> body\n> </details> QUOTED\n\n'
                  '- <details>\n  <summary>L</summary>\n  body\n  </details> LISTED\n\nEND\n', 120, 16, 'G')
        self.assertEqual('▎  QUOTED', self.rows()[2][6:].rstrip())
        self.assertEqual('   LISTED', self.rows()[5][6:].rstrip())
        self.assertNotIn('body', self.screen())

    def test_details_right_after_a_closing_tag_fold_on_their_own(self):
        self.show('<details>\n<summary>A</summary>\na\n</details><details>\n<summary>B</summary>\nb\n'
                  '</details>\n\nEND\n', 120, 14, 'G')
        self.assertEqual(['▶ A', '▶ B', '', 'END'], self.top(4))
        self.press('4G', 'z', 'a', 'G')
        self.assertEqual(['▶ A', '▼', 'B', 'b', '', '', 'END'], self.top(7))
        self.press('4G', 'z', 'a', 'gg', 'z', 'a', 'G')
        self.assertEqual(['▼', 'A', 'a', '▶ B', '', 'END'], self.top(6))
        row = self.row_of('▶ B')
        self.click(self.rows()[row].index('▶') + 1, row + 1)
        self.press('G')
        self.assertEqual(['▼', 'A', 'a', '▼', 'B', 'b', '', '', 'END'], self.top(9))
        self.press('gg', 'z', 'a', 'G')
        self.assertEqual(['▶ A', '▼', 'B', 'b', '', '', 'END'], self.top(7))

    def test_adjacent_details_on_one_row_fold_on_their_own(self):
        self.show('<details><summary>A</summary>a</details><details><summary>B</summary>b</details>\n\nEND\n',
                  120, 14, 'G')
        self.assertEqual(['▶ A ▶ B', '', 'END'], self.top(3))
        self.press('gg', '$', 'z', 'a', 'G')
        self.assertEqual('▶ A ▼ Bb', self.top(1)[0])
        self.press('gg', '0', 'z', 'a', 'G')
        self.assertEqual('▼ Aa ▼ Bb', self.top(1)[0])
        self.press('gg', '$', 'z', 'a', 'G')
        self.assertEqual('▼ Aa ▶ B', self.top(1)[0])
        self.press('gg', '0', 'z', 'a', 'G')
        self.assertEqual('▶ A ▶ B', self.top(1)[0])

    def test_collapsed_details_in_a_list_have_no_bullet_on_first_draw(self):
        self.show('> <details>\n> <summary>Q</summary>\n> body\n> </details> QUOTED\n\n'
                  '- <details>\n  <summary>L</summary>\n  body\n  </details> LISTED\n\nEND\n', 120, 14, 'G')
        self.assertEqual('▶ L', self.line_of('▶ L'))
        self.assertNotIn('●', self.screen())
        self.press('6G', 'z', 'o', 'G')
        self.assertEqual('▼', self.line_of('▼'))
        self.assertNotIn('●', self.screen())

    def test_details_after_a_checkbox_fold_and_keep_the_box(self):
        self.show('- [ ] <details><summary>B</summary>b</details>\n\nEND\n', 120, 16, 'G')
        self.assertEqual(['\uf630  ▶ B', '', 'END'], self.top(3))
        self.assertNotIn('details>', self.screen())
        self.press('gg', 'z', 'a', 'G')
        self.assertEqual('\uf630  ▼ Bb', self.top(1)[0])

    def test_click_on_the_marker_after_a_checkbox(self):
        self.show('> 1. [x] <details>\n>    <summary>M</summary>\n>    body\n>    </details>\n\n'
                  '- [ ] <details><summary>B</summary>b</details>\n\nEND\n', 120, 16, 'G')
        self.assertEqual(['▎ 1. \uf634  ▶ M', '', '\uf630  ▶ B', '', 'END'], self.top(5))
        for closed, opened in (('▶ B', '▼ Bb'), ('▶ M', '▼')):
            row = self.row_of(closed)
            self.click(self.rows()[row].index('▶') + 1, row + 1)
            self.press('G')
            self.assertIn(opened, self.rows()[row])

    def test_long_details_title_after_a_checkbox_wraps_under_itself(self):
        self.show('- [ ] <details><summary>' + 'title ' * 15 + '</summary>b</details>\n\nEND\n', 50, 16, 'G')
        rows = [row[6:].rstrip() for row in self.rows()[1:6]]
        self.assertEqual('\uf630  ▶ title title title title title title', rows[0])
        self.assertEqual('     title title title title title title', rows[1])
        self.assertEqual(['     title title title', '', 'END'], rows[2:])

    def test_moving_and_toggling_on_the_row_after_details(self):
        self.show('top\n\n<details>\n<summary>S</summary>\nbody\nmore</details> TRAIL\n\nEND\n', 120, 14, 'gg')
        for key, line in (('2j', 3), ('j', 6), ('j', 7), ('3k', 2), ('}', 7), ('{', 2)):
            self.press(*key)
            self.assertEqual(line, self.cursor()[0], key)
        self.press('6G')
        self.assertIn('more</details> TRAIL', self.screen())
        self.assertNotIn('body', self.screen())
        self.press('z', 'o')
        self.assertIn('body', self.screen())
        self.press('6G', 'z', 'c', 'G')
        self.assertEqual(['top', '', '▶ S', 'TRAIL', '', 'END'], self.top(6))

    def test_read_mode_opens_the_details_in_view(self):
        self.show('a\nb\nc\n\n<details>\n<summary>S</summary>\nbeta\n</details>\n\nend\n', 50, 14, ' r')
        self.wait_lua('return vim.w.read_mode_active == true', True)
        self.press('za')
        self.assertIn('beta', self.screen())

    def test_next_heading_skips_details(self):
        self.show('# A\n\ntext\n\n<details>\n<summary>S</summary>\n\n## Hidden\n\n</details>\n\n## B\n',
                  50, 16, 'gg', ']]')
        self.assertEqual('## B', self.lua('return vim.api.nvim_get_current_line()'))
        self.press('[[')
        self.assertEqual('# A', self.lua('return vim.api.nvim_get_current_line()'))

    def test_paragraph_delete_treats_details_as_one_piece(self):
        self.show(DETAILS, 50, 16, '2G', 'd}')
        self.assertEqual(['top', '', 'after one', 'after two', '', 'end'], self.buffer())

    def test_closing_the_source_window_closes_its_diagram_preview(self):
        self.file('keep.txt', 'KEEP FILE\n')
        self.file('case.md', 'Start\n```plantuml\n@startuml\nAlice -> Bob\n@enduml\n```\nAfter\n')
        shutil.copy(ROOT / 'tests/manual/rendermark_manual_assets/rm_green.png', self.project / 'image.png')
        self.command('edit keep.txt')
        self.command('leftabove vsplit case.md')
        self.command('lua local im = require("nvim_config.rendermark.image"); '
                     'im.setup({diagram={preview={mode="split"}}}); '
                     'im.set_diagram_source({items=function(b) '
                     'if vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] ~= "Start" then return {} end; '
                     'return {{start_row=1, end_row=5, key="d", lang="plantuml", status="ready", '
                     'path=vim.fn.fnamemodify("image.png", ":p")}} end})')
        self.keys('3', 'G')
        self.wait_lua('return vim.fn.winnr("$")', 3)
        self.command('close', wait=False)
        self.wait_lua('return vim.tbl_map(function(w) return vim.fn.bufname(vim.api.nvim_win_get_buf(w)) end, '
                      'vim.api.nvim_list_wins())', ['keep.txt'])
        self.keys('x')
        self.wait_lua('return vim.api.nvim_get_current_line()', 'EEP FILE')
        self.assertEqual('', self.lua('return vim.api.nvim_exec2("messages", {output=true}).output'))
