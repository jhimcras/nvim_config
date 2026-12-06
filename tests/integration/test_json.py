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
