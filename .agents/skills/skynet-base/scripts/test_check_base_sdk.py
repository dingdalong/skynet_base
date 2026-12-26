#!/usr/bin/env python3
"""Unit tests for check_base_sdk.py Lua comment stripping and redline checks."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import check_base_sdk as checker  # noqa: E402


class CheckBaseSdkTests(unittest.TestCase):
    def test_randomkey_blocks_member_and_bracket_access(self) -> None:
        samples = [
            "local k = crypt.randomkey()\n",
            "local k = client_crypt.randomkey()\n",
            "local fn = client_crypt.randomkey\n",
            "local k = obj:randomkey()\n",
            'local k = client_crypt["randomkey"]()\n',
            "local k = client_crypt['randomkey']()\n",
            "local k = client_crypt[ [[randomkey]] ]()\n",
            'local k = require("client.crypt")["randomkey"]()\n',
            "local k = crypt\n    .randomkey()\n",
        ]
        for code in samples:
            with self.subTest(code=code):
                errors: list[str] = []
                checker.check_lua_source_redlines("src/lualib/helper/sample.lua", code, errors)
                self.assertEqual(len(errors), 1, f"expected 1 error for {code!r}, got {errors}")
                self.assertIn("helper.crypto.random_bytes", errors[0])
                self.assertIn("helper.crypto.random_hex", errors[0])

    def test_randomkey_allows_strings_comments_concat_and_plain_locals(self) -> None:
        code = """
-- crypt.randomkey()
--[[
    client_crypt.randomkey()
    client_crypt["randomkey"]()
]]
local message1 = "crypt.randomkey()"
local message2 = 'client_crypt.randomkey()'
local message3 = [[crypt.randomkey]]
local message4 = [=[client_crypt["randomkey"]()]=]
local randomkey = "safe_var"
local result = "prefix:" .. randomkey
local tbl = { ["randomkey"] = 1, randomkey = 2 }
return message1, message2, message3, message4, result, tbl
"""
        errors: list[str] = []
        checker.check_lua_source_redlines("src/lualib/helper/sample.lua", code, errors)
        self.assertEqual(errors, [])

    def test_strip_lua_comments_handles_block_comments_and_dashes_in_strings(self) -> None:
        code = """
--[[
    socket.bind(fd)
    os.getenv("FOO")
]]
local flag = "--not-a-comment" ; local v = os.getenv("BAR")
"""
        errors: list[str] = []
        checker.check_lua_source_redlines("src/lualib/helper/sample.lua", code, errors)
        self.assertEqual(len(errors), 1)
        self.assertIn("os.getenv", errors[0])
        self.assertIn(":6:", errors[0])

    def test_getenv_allowed_only_in_config_loader(self) -> None:
        code = 'local v = os.getenv("FOO")\n'
        errors_allowed: list[str] = []
        checker.check_lua_source_redlines("src/lualib/config/loader.lua", code, errors_allowed)
        self.assertEqual(errors_allowed, [])

        errors_denied: list[str] = []
        checker.check_lua_source_redlines("src/lualib/helper/other.lua", code, errors_denied)
        self.assertEqual(len(errors_denied), 1)
        self.assertIn("os.getenv", errors_denied[0])


if __name__ == "__main__":
    unittest.main()
