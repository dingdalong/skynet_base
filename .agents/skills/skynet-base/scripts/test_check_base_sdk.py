#!/usr/bin/env python3
"""Unit tests for check_base_sdk.py Lua comment stripping and redline checks."""

from __future__ import annotations

import os
import stat
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import mock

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
            'local fn = require "client.crypt"["randomkey"]\n',
            'local fn = require [[client.crypt]]["randomkey"]\n',
            'local k = crypt[("randomkey")]()\n',
            'local k = crypt[(("randomkey"))]()\n',
            'local k = require "client.crypt"[("randomkey")]()\n',
            'local k = load_mod { a = 1 }["randomkey"]()\n',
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
local tbl = { ["randomkey"] = 1, [("randomkey")] = 2, randomkey = 3 }
local other_key = crypt[("randomkey") .. "_suffix"]
return message1, message2, message3, message4, result, tbl, other_key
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

    def test_check_lessons_catches_multi_space_duplicate_and_invalid_calendar_date(self) -> None:
        with TemporaryDirectory() as tmp_dir:
            root = Path(tmp_dir).resolve()
            lessons = root / "LESSONS.md"
            lessons.write_text(
                "# Skynet Base 通用运行经验\n\n"
                "下一编号：SB-002\n\n"
                '<a id="sb-001"></a>\n\n'
                "### SB-001 第一条\n\n"
                "正文一。\n\n"
                "Verified · Seen: 1× (2026-02-31)\n\n"
                "###  SB-001 第二条（多空格）\n\n"
                "正文二。\n\n"
                "Verified · Seen: 1× (2026-12-26)\n",
                encoding="utf-8",
            )
            errors: list[str] = []
            with (
                mock.patch.object(checker, "BASE_ROOT", root),
                mock.patch.object(checker, "LESSONS_DOC", lessons),
            ):
                checker.check_lessons({}, errors)
            self.assertTrue(any("重复编号 SB-001" in err for err in errors), errors)
            self.assertTrue(any("2026-02-31" in err for err in errors), errors)

    def test_env_images_export_fails_closed_on_docker_save_error(self) -> None:
        env_script = checker.BASE_ROOT / "deploy" / "env-images.sh"
        with TemporaryDirectory() as tmp_dir:
            tmp = Path(tmp_dir)
            mock_bin = tmp / "bin"
            mock_bin.mkdir()
            mock_docker = mock_bin / "docker"
            mock_docker.write_text(
                "#!/bin/sh\n"
                'if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then\n'
                '  case "$*" in\n'
                '    *"{{.Os}}/{{.Architecture}}"*) echo "linux/amd64" ;;\n'
                '    *"{{.Id}}"*)\n'
                '      if [ "${MOCK_INSPECT_ID_FAIL:-0}" = "1" ]; then\n'
                '        echo "inspect id failed" >&2\n'
                '        exit 1\n'
                '      fi\n'
                '      echo "sha256:deadbeef" ;;\n'
                '  esac\n'
                '  exit 0\n'
                'fi\n'
                'if [ "$1" = "save" ]; then\n'
                '  out=""\n'
                '  if [ "$2" = "-o" ]; then out="$3"; fi\n'
                '  if [ "${MOCK_SAVE_FAIL:-0}" = "1" ]; then\n'
                '    if [ -n "$out" ]; then printf "partial" > "$out"; else printf "partial"; fi\n'
                '    exit 42\n'
                '  fi\n'
                '  payload="${MOCK_SAVE_PAYLOAD:-fake-tar-content}"\n'
                '  if [ -n "$out" ]; then printf "%s" "$payload" > "$out"; else printf "%s" "$payload"; fi\n'
                '  exit 0\n'
                'fi\n'
                'exit 1\n',
                encoding="utf-8",
            )
            mock_docker.chmod(mock_docker.stat().st_mode | stat.S_IXUSR)

            base_env = os.environ.copy()
            base_env.pop("BASE_IMAGE_MODE", None)
            base_env.pop("BASE_IMAGE_REGISTRY", None)
            base_env.pop("EXPORT_PLATFORM", None)
            base_env["PATH"] = f"{mock_bin}:{base_env.get('PATH', '')}"
            base_env["OFFLINE"] = "1"
            base_env["BASE_IMAGE_TAG"] = "v0.11.1"
            base_env["ENV_BASE_TARGETS"] = "runtime"

            # 1. docker save 返回 42 时必须非 0 退出且不残留归档、临时文件或清单
            bad_out = tmp / "fail.tar.gz"
            fail_env = dict(base_env, MOCK_SAVE_FAIL="1")
            res_fail = subprocess.run(
                ["sh", str(env_script), "export", str(bad_out)],
                env=fail_env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_fail.returncode, 0, res_fail.stdout + res_fail.stderr)
            self.assertFalse(bad_out.exists())
            self.assertFalse(Path(f"{bad_out}.manifest.txt").exists())
            self.assertEqual(list(tmp.glob("fail.tar.gz*")), [])

            # 2. docker save 成功时生成合法 gzip 归档与清单
            ok_out = tmp / "ok.tar.gz"
            res_ok = subprocess.run(
                ["sh", str(env_script), "export", str(ok_out)],
                env=base_env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(res_ok.returncode, 0, res_ok.stdout + res_ok.stderr)
            self.assertTrue(ok_out.is_file())
            manifest = Path(f"{ok_out}.manifest.txt")
            self.assertTrue(manifest.is_file())
            self.assertIn("base_tag=v0.11.1", manifest.read_text(encoding="utf-8"))
            self.assertEqual(
                subprocess.run(["gzip", "-t", str(ok_out)]).returncode,
                0,
            )

            # 3. 清单阶段 docker image inspect 失败时，既有归档与既有清单均须原样保留且不留临时文件
            orig_archive_bytes = ok_out.read_bytes()
            orig_manifest_text = manifest.read_text(encoding="utf-8")
            inspect_fail_env = dict(
                base_env,
                MOCK_INSPECT_ID_FAIL="1",
                MOCK_SAVE_PAYLOAD="new-tar-payload-should-not-replace",
            )
            res_inspect_fail = subprocess.run(
                ["sh", str(env_script), "export", str(ok_out)],
                env=inspect_fail_env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(
                res_inspect_fail.returncode,
                0,
                res_inspect_fail.stdout + res_inspect_fail.stderr,
            )
            self.assertEqual(ok_out.read_bytes(), orig_archive_bytes)
            self.assertEqual(manifest.read_text(encoding="utf-8"), orig_manifest_text)
            self.assertEqual(sorted(p.name for p in tmp.glob("ok.tar.gz*")), ["ok.tar.gz", "ok.tar.gz.manifest.txt"])

    def test_check_agents_doc_requires_file_and_validates_links(self) -> None:
        with TemporaryDirectory() as tmp_dir:
            root = Path(tmp_dir).resolve()
            agents = root / "AGENTS.md"
            readme = root / "README.md"
            readme.write_text("# Base\n", encoding="utf-8")

            missing_errs: list[str] = []
            with (
                mock.patch.object(checker, "BASE_ROOT", root),
                mock.patch.object(checker, "AGENTS_DOC", agents),
            ):
                checker.check_agents_doc({}, missing_errs)
            self.assertEqual(len(missing_errs), 1)
            self.assertIn("AGENTS.md", missing_errs[0])

            agents.write_text(
                "# Base\n\n[ok](README.md) [broken](missing.md) [escape](../outside.md)\n",
                encoding="utf-8",
            )
            bad_errs: list[str] = []
            with (
                mock.patch.object(checker, "BASE_ROOT", root),
                mock.patch.object(checker, "AGENTS_DOC", agents),
            ):
                checker.check_agents_doc({}, bad_errs)
            joined = "\n".join(bad_errs)
            self.assertIn("悬空链接 (missing.md)", joined)
            self.assertIn("禁止外链到仓外 (../outside.md)", joined)

            agents.write_text("# Base\n\n[ok](README.md)\n", encoding="utf-8")
            ok_errs: list[str] = []
            with (
                mock.patch.object(checker, "BASE_ROOT", root),
                mock.patch.object(checker, "AGENTS_DOC", agents),
            ):
                checker.check_agents_doc({}, ok_errs)
            self.assertEqual(ok_errs, [])

    def test_env_images_local_tag_remote_tag_and_offline_fingerprint(self) -> None:
        env_script = checker.BASE_ROOT / "deploy" / "env-images.sh"
        clean_env = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith("BASE_IMAGE_") and k not in {"OFFLINE", "BUILD_PLATFORM", "EXPORT_PLATFORM"}
        }

        # 1. 本地模式统一固定 :local，不生成版本 tag
        local_res = subprocess.run(
            ["sh", str(env_script), "resolve"],
            env=clean_env,
            capture_output=True,
            text=True,
            check=True,
        )
        local_kv = dict(line.split("=", 1) for line in local_res.stdout.strip().splitlines() if "=" in line)
        self.assertEqual(local_kv["BASE_MODE"], "auto-cached")
        self.assertEqual(local_kv["BASE_TAG"], "local")
        self.assertEqual(local_kv["BASE_BUILD_IMAGE"], "skynet-base-build:local")
        self.assertEqual(local_kv["BASE_RUNTIME_IMAGE"], "skynet-base-runtime:local")
        self.assertEqual(local_kv["BASE_DEV_IMAGE"], "skynet-base-dev:local")
        self.assertEqual(local_kv["BASE_FORMATTER_IMAGE"], "skynet-base-formatter:local")
        self.assertRegex(local_kv["BASE_NATIVE_HASH"], r"^[0-9a-f]{8}$")
        self.assertRegex(local_kv["BASE_SRC_HASH"], r"^[0-9a-f]{8}$")

        # 2. 远程模式 + 显式 tag 拼出仓库前缀与版本标签
        remote_env = dict(clean_env, BASE_IMAGE_REGISTRY="reg.internal/base/", BASE_IMAGE_TAG="v0.12.0")
        remote_res = subprocess.run(
            ["sh", str(env_script), "resolve"],
            env=remote_env,
            capture_output=True,
            text=True,
            check=True,
        )
        remote_kv = dict(line.split("=", 1) for line in remote_res.stdout.strip().splitlines() if "=" in line)
        self.assertEqual(remote_kv["BASE_RUNTIME_IMAGE"], "reg.internal/base/skynet-base-runtime:v0.12.0")

        # 3. OFFLINE=1 严格核对 LABEL skynet.base.fingerprint，不匹配必须报错
        with TemporaryDirectory() as tmp_dir:
            tmp = Path(tmp_dir)
            mock_bin = tmp / "bin"
            mock_bin.mkdir()
            mock_docker = mock_bin / "docker"
            mock_docker.write_text(
                "#!/bin/sh\n"
                'if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then\n'
                '  case "$*" in\n'
                '    *"skynet.base.fingerprint"*) echo "${MOCK_FP:-stale000}" ;;\n'
                '    *"{{.Os}}/{{.Architecture}}"*) echo "linux/amd64" ;;\n'
                "  esac\n"
                "  exit 0\n"
                "fi\n"
                "exit 1\n",
                encoding="utf-8",
            )
            mock_docker.chmod(mock_docker.stat().st_mode | stat.S_IXUSR)

            offline_env = dict(clean_env, PATH=f"{mock_bin}:{clean_env.get('PATH', '')}", OFFLINE="1")
            bad = subprocess.run(
                ["sh", str(env_script), "ensure", "runtime"],
                env=dict(offline_env, MOCK_FP="stale000"),
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("指纹不匹配", bad.stderr)

            good = subprocess.run(
                ["sh", str(env_script), "ensure", "runtime"],
                env=dict(offline_env, MOCK_FP=local_kv["BASE_SRC_HASH"]),
                capture_output=True,
                text=True,
            )
            self.assertEqual(good.returncode, 0, good.stderr)

    def test_docker_build_reclaims_only_untagged_displaced_id(self) -> None:
        build_script = checker.BASE_ROOT / "deploy" / "docker-build.sh"
        with TemporaryDirectory() as tmp_dir:
            tmp = Path(tmp_dir)
            mock_bin = tmp / "bin"
            mock_bin.mkdir()
            state_file = tmp / "state.txt"
            rm_log = tmp / "rm.log"
            state_file.write_text(
                "demo-dangling:local=sha256:old-dangling\n"
                "demo-shared:local=sha256:old-shared\n"
                "demo-shared:keep=sha256:old-shared\n",
                encoding="utf-8",
            )
            mock_docker = mock_bin / "docker"
            mock_docker.write_text(
                "#!/usr/bin/env python3\n"
                "import os, pathlib, sys\n"
                "args = sys.argv[1:]\n"
                "state_path = pathlib.Path(os.environ['STUB_STATE'])\n"
                "rm_path = pathlib.Path(os.environ['STUB_RM_LOG'])\n"
                "tags = dict(line.split('=', 1) for line in state_path.read_text().splitlines() if '=' in line)\n"
                "if args[:2] == ['buildx', 'build']:\n"
                "    i = 2\n"
                "    while i < len(args):\n"
                "        if args[i] in ('-t', '--tag') and i + 1 < len(args):\n"
                "            tags[args[i + 1]] = 'sha256:new-' + args[i + 1].replace(':', '_')\n"
                "            i += 2\n"
                "        else:\n"
                "            i += 1\n"
                "    state_path.write_text('\\n'.join(f'{k}={v}' for k, v in tags.items()) + '\\n')\n"
                "    sys.exit(0)\n"
                "if args[:2] == ['image', 'inspect']:\n"
                "    fmt, target = args[3], args[4]\n"
                "    if fmt == '{{.Id}}':\n"
                "        if target not in tags:\n"
                "            sys.exit(1)\n"
                "        print(tags[target])\n"
                "        sys.exit(0)\n"
                "    if fmt == '{{len .RepoTags}}':\n"
                "        print(sum(1 for v in tags.values() if v == target))\n"
                "        sys.exit(0)\n"
                "if args[:2] == ['image', 'rm']:\n"
                "    with rm_path.open('a') as f:\n"
                "        f.write(' '.join(args[2:]) + '\\n')\n"
                "    sys.exit(0)\n"
                "sys.exit(0)\n",
                encoding="utf-8",
            )
            mock_docker.chmod(mock_docker.stat().st_mode | stat.S_IXUSR)

            env = dict(
                os.environ,
                PATH=f"{mock_bin}:{os.environ.get('PATH', '')}",
                BUILD_PROXY="off",
                STUB_STATE=str(state_file),
                STUB_RM_LOG=str(rm_log),
            )
            res = subprocess.run(
                ["sh", str(build_script), "--load", "-t", "demo-dangling:local", "-t", "demo-shared:local", "."],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(rm_log.read_text(encoding="utf-8").splitlines(), ["sha256:old-dangling"])


if __name__ == "__main__":
    unittest.main()
