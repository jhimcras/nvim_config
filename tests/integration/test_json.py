from decimal import Decimal
import json

from tmux_case import TmuxCase


def values(text):
    return json.loads(text, parse_float=Decimal, parse_int=Decimal)


class JsonPretty(TmuxCase):
    def test_nul_byte_keeps_buffer_and_warns_for_both_commands(self):
        (self.project / "sample.json").write_bytes(b'{"a":"x\x00y"}\n')
        self.command("edit sample.json")
        self.wait_lua("return vim.bo.filetype", "json")
        for modified in (False, True):
            self.lua(f"vim.bo.modified = {str(modified).lower()} return true")
            for command in ("JsonPretty", "JsonOneline"):
                with self.subTest(command=command, modified=modified):
                    self.command("messages clear")
                    self.command(command)
                    self.assertEqual(['{"a":"x\x00y"}'],
                                     self.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))
                    self.assertEqual(modified, self.lua("return vim.bo.modified"))
                    self.assertIn("NUL byte in JSON: buffer left unchanged",
                                  self.lua("return vim.api.nvim_exec2('messages', {output=true}).output"))

    def pretty(self, content):
        self.file("sample.json", content + "\n")
        self.command("edit sample.json")
        self.wait_lua("return vim.bo.filetype", "json")
        self.command("JsonPretty")
        return "\n".join(self.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))

    def test_unrepresentable_exponent_keeps_buffer_and_warns(self):
        text = self.pretty('{"sample":1e10000000000}')
        self.assertEqual('{"sample":1e10000000000}', text)
        self.assertFalse(self.lua("return vim.bo.modified"))
        self.assertIn("JSON number 1e10000000000 cannot be preserved by jq: buffer left unchanged",
                      self.lua("return vim.api.nvim_exec2('messages', {output=true}).output"))

    def test_small_exponent_value_kept_and_indented(self):
        text = self.pretty('{"sample":1e3}')
        self.assertEqual(Decimal("1e3"), values(text)["sample"])
        self.assertEqual("{", text.splitlines()[0])
        self.assertRegex(text.splitlines()[1], r'^  "sample": ')
        self.assertTrue(self.lua("return vim.bo.modified"))

    def test_invalid_utf8_keeps_bytes_and_warns(self):
        (self.project / "sample.json").write_bytes(b'{"label":"A\xffZ"}\n')
        self.command("edit ++enc=utf-8 ++bad=keep sample.json")
        self.wait_lua("return vim.bo.filetype", "json")
        self.command("JsonPretty")
        self.assertEqual(["7b226c6162656c223a2241ff5a227d"],
                         self.lua("return vim.tbl_map(function(line) return "
                                  "(line:gsub('.', function(c) return ('%02x'):format(c:byte()) end)) "
                                  "end, vim.api.nvim_buf_get_lines(0, 0, -1, false))"))
        self.assertFalse(self.lua("return vim.bo.modified"))
        self.assertIn("Invalid UTF-8 in JSON: buffer left unchanged",
                      self.lua("return vim.api.nvim_exec2('messages', {output=true}).output"))

    def test_valid_korean_string_kept_and_indented(self):
        text = self.pretty('{"label":"A한Z"}')
        self.assertEqual("A한Z", json.loads(text)["label"])
        self.assertEqual(["{", '  "label": "A한Z"', "}"], text.splitlines())
        self.assertTrue(self.lua("return vim.bo.modified"))

    def test_lone_low_surrogate_keeps_buffer_and_warns(self):
        text = self.pretty('{"v":"\\uDC00"}')
        self.assertEqual('{"v":"\\uDC00"}', text)
        self.assertFalse(self.lua("return vim.bo.modified"))
        self.assertIn("Unpaired surrogate \\uDC00 in JSON: buffer left unchanged",
                      self.lua("return vim.api.nvim_exec2('messages', {output=true}).output"))

    def test_lone_high_surrogate_keeps_buffer_and_warns(self):
        text = self.pretty('{"v":"\\uD83Dx","w":"\\\\uDC00"}')
        self.assertEqual('{"v":"\\uD83Dx","w":"\\\\uDC00"}', text)
        self.assertFalse(self.lua("return vim.bo.modified"))
        self.assertIn("Unpaired surrogate \\uD83D in JSON: buffer left unchanged",
                      self.lua("return vim.api.nvim_exec2('messages', {output=true}).output"))

    def test_surrogate_pair_kept_and_indented(self):
        text = self.pretty('{"v":"\\uD83D\\uDE00","w":"\\\\uDC00"}')
        self.assertEqual({"v": "\U0001F600", "w": "\\uDC00"}, json.loads(text))
        self.assertTrue(self.lua("return vim.bo.modified"))

    def test_leading_zero_number_keeps_buffer_and_warns(self):
        for content, literal in (('{"account":01}', "01"), ("[1, -01]", "-01"), ("[00.5]", "00.5")):
            with self.subTest(content=content):
                self.command("messages clear")
                self.assertEqual(content, self.pretty(content))
                self.assertFalse(self.lua("return vim.bo.modified"))
                self.assertIn(f"JSON number {literal} has a leading zero: buffer left unchanged",
                              self.lua("return vim.api.nvim_exec2('messages', {output=true}).output"))

    def test_valid_zeros_kept_and_indented(self):
        content = '{"account":1,"v":[0,-0,0.5,1.01,1e01,1E+01,10,"01"]}'
        text = self.pretty(content)
        self.assertEqual(values(content), values(text))
        self.assertEqual('  "account": 1,', text.splitlines()[1])
        self.assertTrue(self.lua("return vim.bo.modified"))

    def test_empty_fraction_keeps_buffer_and_warns(self):
        for content, literal in (('{"rate":1.}', "1."), ("[1, -2.]", "-2."), ("[0.e5]", "0.e5")):
            with self.subTest(content=content):
                self.command("messages clear")
                self.assertEqual(content, self.pretty(content))
                self.assertFalse(self.lua("return vim.bo.modified"))
                self.assertIn(f"JSON number {literal} has no digits after the decimal point: buffer left unchanged",
                              self.lua("return vim.api.nvim_exec2('messages', {output=true}).output"))

    def test_valid_fraction_kept_and_indented(self):
        text = self.pretty('{"rate":1.0}')
        self.assertEqual(values('{"rate":1.0}'), values(text))
        self.assertEqual("{", text.splitlines()[0])
        self.assertTrue(self.lua("return vim.bo.modified"))

    def test_whitespace_only_buffer_is_kept_and_warns_for_both_commands(self):
        self.file("draft.json", "  \n\t\n")
        self.command("edit draft.json")
        self.wait_lua("return vim.bo.filetype", "json")
        for command in ("JsonPretty", "JsonOneline"):
            with self.subTest(command=command):
                self.command("messages clear")
                self.command(command)
                self.assertEqual(["  ", "\t"],
                                 self.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))
                self.assertFalse(self.lua("return vim.bo.modified"))
                self.assertIn("No JSON value: buffer left unchanged",
                              self.lua("return vim.api.nvim_exec2('messages', {output=true}).output"))

    def test_extra_top_level_value_keeps_buffer_and_warns(self):
        for content in ('{"a":1} {"b":2}', "1 2", "[1][2]", '"a" "b"', "{} []"):
            with self.subTest(content=content):
                self.command("messages clear")
                self.assertEqual(content, self.pretty(content))
                self.assertFalse(self.lua("return vim.bo.modified"))
                self.assertIn("Extra top-level JSON value: buffer left unchanged",
                              self.lua("return vim.api.nvim_exec2('messages', {output=true}).output"))

    def test_single_top_level_value_is_indented(self):
        self.assertEqual(["{", '  "a": 1', "}"], self.pretty('{"a":1}').splitlines())
        self.assertTrue(self.lua("return vim.bo.modified"))

    def test_syntax_error_after_first_value_reports_jq_error(self):
        self.assertEqual('{"a":1} }', self.pretty('{"a":1} }'))
        self.assertFalse(self.lua("return vim.bo.modified"))
        errors = self.lua("return vim.g.integration_errors")
        self.assertEqual(1, len(errors))
        self.assertIn("jq: parse error: Unmatched '}'", errors[0])
        self.lua("vim.g.integration_errors = {} vim.v.errmsg = '' return true")

    def test_extra_top_level_value_keeps_buffer_on_oneline(self):
        self.file("sample.json", '{"a": 1}\n{"b": 2}\n')
        self.command("edit sample.json")
        self.wait_lua("return vim.bo.filetype", "json")
        self.command("JsonOneline")
        self.assertEqual(['{"a": 1}', '{"b": 2}'],
                         self.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))
        self.assertFalse(self.lua("return vim.bo.modified"))

    def test_jsonl_accepts_multiple_values(self):
        self.file("sample.jsonl", '{"a": 1}\n{"b": 2}\n')
        self.command("edit sample.jsonl")
        self.wait_lua("return vim.bo.filetype", "jsonl")
        self.command("JsonOneline")
        self.assertEqual(['{"a":1}', '{"b":2}'],
                         self.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))
        self.command("JsonPretty")
        self.assertEqual(["{", '  "a": 1', "}", "{", '  "b": 2', "}"],
                         self.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))
