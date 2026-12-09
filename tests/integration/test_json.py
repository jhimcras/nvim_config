from decimal import Decimal
import json

from tmux_case import TmuxCase


def values(text):
    return json.loads(text, parse_float=Decimal, parse_int=Decimal)


class JsonPretty(TmuxCase):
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
