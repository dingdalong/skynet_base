#!/usr/bin/env python3
"""Validate skynet-base docs coverage, SB-* lessons integrity, and base purity."""

from __future__ import annotations

import datetime
import re
import sys
from pathlib import Path

SELF_PATH = Path(__file__).resolve()
IGNORED_SELF_SCRIPTS = {
    SELF_PATH,
    SELF_PATH.with_name("test_check_base_sdk.py"),
}
BASE_ROOT = SELF_PATH.parents[4]
DOCS_DIR = BASE_ROOT / "docs"
EXAMPLES_DIR = BASE_ROOT / "examples"
AGENTS_DOC = BASE_ROOT / "AGENTS.md"
README_DOC = BASE_ROOT / "README.md"
LESSONS_DOC = BASE_ROOT / "LESSONS.md"
SKILL_DOC = SELF_PATH.parents[1] / "SKILL.md"

LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")
HEADING_RE = re.compile(r"^#{1,6}\s+(.+?)\s*$")
ANCHOR_RE = re.compile(r'<a\s+id="([^"]+)"\s*>')
SOCKET_BIND_RE = re.compile(r"\bsocket\.bind\b")
GETENV_RE = re.compile(r"\b(?:os|skynet)\.getenv\b")
GETENV_ALLOWED_FILES = {"src/lualib/config/loader.lua"}
REQUIRE_RE = re.compile(r"""(?:require|package\.loaded)\s*(?:\(\s*|\[\s*)["']([^"']+)["']""")
LUAOPEN_RE = re.compile(r"\bluaopen_([A-Za-z0-9_]+)\b")
SO_TARGET_RE = re.compile(r"luaclib/([A-Za-z0-9_]+)\.so")

SB_SPLIT_RE = re.compile(r"(?=^###\s+SB-\d{3,}\b)", re.M)
SB_SECTION_RE = re.compile(
    r"^###\s+(SB-\d{3,})\s+([^\n]+)\n\n(.+?)\n\n(Verified|Promoted)\s+·\s+Seen:\s+(\d+)×\s+\(([^)]+)\)\s*$",
    re.S,
)
SB_NEXT_RE = re.compile(r"^下一编号：SB-(\d{3,})$", re.M)
SB_REF_RE = re.compile(r"(?<![A-Za-z0-9_-])SB-\d{3,}(?![A-Za-z0-9_-])")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")

FORBIDDEN_STRUCTURAL_TOKENS = (
    "common/",
    "agent_",
    "gateway",
    "app_center",
    "sandbox_manager",
    "platform_sdk",
)
FORBIDDEN_REQUIRE_PREFIXES = (
    "platform.",
    "agent_",
    "gateway",
    "app_center",
    "sandbox_manager",
)
FORBIDDEN_LITERALS = (
    "skynet" + "_agent",
    "skynet" + "-agent",
    "skynet" + "-registry",
    "_app" + "_center",
)

IGNORED_DIRS = {".git", "3rd", "bin", "build", "luaclib", "logs", "__pycache__"}
TEXT_SUFFIXES = {
    ".lua",
    ".c",
    ".h",
    ".sh",
    ".md",
    ".mk",
    ".json",
    ".yaml",
    ".yml",
    ".env",
    ".py",
    ".config",
    ".path",
    ".proto",
    ".dockerignore",
    ".editorconfig",
    ".gitignore",
}
TEXT_NAMES = {"Dockerfile", "makefile", "Makefile", "LICENSE"}


def rel_str(path: Path) -> str:
    try:
        return path.relative_to(BASE_ROOT).as_posix()
    except ValueError:
        return str(path)


def collect_anchors(md_path: Path) -> set[str]:
    text = md_path.read_text(encoding="utf-8")
    anchors = {a.lower() for a in ANCHOR_RE.findall(text)}
    in_code = False
    for line in text.splitlines():
        if line.strip().startswith("```"):
            in_code = not in_code
            continue
        if in_code:
            continue
        match = HEADING_RE.match(line)
        if not match:
            continue
        heading = match.group(1).strip().lower()
        clean = re.sub(r"`([^`]*)`", r"\1", heading)
        slug1 = re.sub(r"[^\w\u4e00-\u9fff\s-]", "", clean)
        slug1 = re.sub(r"\s+", "-", slug1).strip("-")
        anchors.add(slug1)
        slug2 = re.sub(r"[`*_~()（）【】「」、，。：:；;？！?!./\\]", "", heading)
        anchors.add(re.sub(r"\s+", "-", slug2).strip("-"))
    return anchors


def strip_code_blocks(text: str) -> str:
    out: list[str] = []
    in_code = False
    for line in text.splitlines():
        if line.strip().startswith("```"):
            in_code = not in_code
            continue
        if not in_code:
            out.append(line)
    return "\n".join(out)


def _match_long_bracket(text: str, pos: int) -> int | None:
    """If text[pos:] begins with `[=*[` return number of `=` signs, else None."""
    if pos >= len(text) or text[pos] != "[":
        return None
    j = pos + 1
    while j < len(text) and text[j] == "=":
        j += 1
    if j < len(text) and text[j] == "[":
        return j - pos - 1
    return None


def strip_lua_comments(text: str) -> str:
    """Strip Lua line and block comments while preserving line count and string literals."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch in ("'", '"'):
            quote = ch
            out.append(ch)
            i += 1
            while i < n:
                c = text[i]
                out.append(c)
                i += 1
                if c == "\\" and i < n:
                    out.append(text[i])
                    i += 1
                elif c == quote:
                    break
            continue

        if ch == "[":
            eq = _match_long_bracket(text, i)
            if eq is not None:
                close_seq = "]" + ("=" * eq) + "]"
                end = text.find(close_seq, i + eq + 2)
                if end == -1:
                    out.append(text[i:])
                    break
                out.append(text[i : end + len(close_seq)])
                i = end + len(close_seq)
                continue

        if ch == "-" and i + 1 < n and text[i + 1] == "-":
            eq = _match_long_bracket(text, i + 2)
            if eq is not None:
                close_seq = "]" + ("=" * eq) + "]"
                end = text.find(close_seq, i + 2 + eq + 2)
                if end == -1:
                    comment_slice = text[i:]
                    out.append("\n" * comment_slice.count("\n"))
                    break
                comment_slice = text[i : end + len(close_seq)]
                out.append("\n" * comment_slice.count("\n"))
                i = end + len(close_seq)
                continue
            end = text.find("\n", i + 2)
            if end == -1:
                break
            i = end
            continue

        out.append(ch)
        i += 1
    return "".join(out)


def tokenize_lua(text: str) -> list[tuple[str, str, int]]:
    """Tokenize Lua source into (kind, value, lineno), skipping comments and whitespace."""
    tokens: list[tuple[str, str, int]] = []
    i = 0
    n = len(text)
    lineno = 1

    while i < n:
        ch = text[i]
        if ch in " \t\r\f\v":
            i += 1
            continue
        if ch == "\n":
            lineno += 1
            i += 1
            continue

        if ch == "-" and i + 1 < n and text[i + 1] == "-":
            eq = _match_long_bracket(text, i + 2)
            if eq is not None:
                close_seq = "]" + ("=" * eq) + "]"
                end = text.find(close_seq, i + 2 + eq + 2)
                if end == -1:
                    break
                lineno += text.count("\n", i, end + len(close_seq))
                i = end + len(close_seq)
                continue
            end = text.find("\n", i + 2)
            if end == -1:
                break
            i = end
            continue

        if ch in ("'", '"'):
            quote = ch
            start_line = lineno
            i += 1
            chars: list[str] = []
            while i < n:
                c = text[i]
                i += 1
                if c == "\n":
                    lineno += 1
                if c == "\\" and i < n:
                    esc = text[i]
                    i += 1
                    if esc == "\n":
                        lineno += 1
                    chars.append(esc)
                elif c == quote:
                    break
                else:
                    chars.append(c)
            tokens.append(("string", "".join(chars), start_line))
            continue

        if ch == "[":
            eq = _match_long_bracket(text, i)
            if eq is not None:
                start_line = lineno
                body_start = i + eq + 2
                close_seq = "]" + ("=" * eq) + "]"
                end = text.find(close_seq, body_start)
                if end == -1:
                    raw_val = text[body_start:]
                    lineno += raw_val.count("\n")
                    if raw_val.startswith("\n"):
                        raw_val = raw_val[1:]
                    tokens.append(("string", raw_val, start_line))
                    break
                raw_val = text[body_start:end]
                lineno += text.count("\n", i, end + len(close_seq))
                if raw_val.startswith("\r\n"):
                    raw_val = raw_val[2:]
                elif raw_val.startswith("\n"):
                    raw_val = raw_val[1:]
                tokens.append(("string", raw_val, start_line))
                i = end + len(close_seq)
                continue

        if ch.isalpha() or ch == "_":
            start = i
            i += 1
            while i < n and (text[i].isalnum() or text[i] == "_"):
                i += 1
            tokens.append(("ident", text[start:i], lineno))
            continue

        if ch.isdigit():
            start = i
            i += 1
            while i < n and (text[i].isalnum() or text[i] in "._"):
                i += 1
            tokens.append(("number", text[start:i], lineno))
            continue

        if ch == ".":
            if i + 2 < n and text[i : i + 3] == "...":
                tokens.append(("punct", "...", lineno))
                i += 3
            elif i + 1 < n and text[i + 1] == ".":
                tokens.append(("punct", "..", lineno))
                i += 2
            else:
                tokens.append(("punct", ".", lineno))
                i += 1
            continue

        if ch == ":" and i + 1 < n and text[i + 1] == ":":
            tokens.append(("punct", "::", lineno))
            i += 2
            continue

        tokens.append(("punct", ch, lineno))
        i += 1

    return tokens


def find_randomkey_violations(text: str) -> list[int]:
    """Return 1-based line numbers where code accesses `.randomkey`, `:randomkey`, or `['randomkey']`."""
    tokens = tokenize_lua(text)
    hit_lines: list[int] = []
    n = len(tokens)
    for idx, (kind, val, lineno) in enumerate(tokens):
        if kind == "ident" and val == "randomkey" and idx >= 1:
            prev_kind, prev_val, _ = tokens[idx - 1]
            if prev_kind == "punct" and prev_val in (".", ":"):
                hit_lines.append(lineno)
        elif kind == "punct" and val == "[" and idx >= 1:
            before_kind, before_val, _ = tokens[idx - 1]
            is_prefix_end = (
                before_kind in ("ident", "string")
                or (before_kind == "punct" and before_val in (")", "]", "}"))
            )
            if not is_prefix_end:
                continue
            j = idx + 1
            paren_depth = 0
            while j < n and tokens[j][0] == "punct" and tokens[j][1] == "(":
                paren_depth += 1
                j += 1
            if j >= n or tokens[j][0] != "string" or tokens[j][1] != "randomkey":
                continue
            str_lineno = tokens[j][2]
            j += 1
            matched_parens = 0
            while matched_parens < paren_depth and j < n and tokens[j][0] == "punct" and tokens[j][1] == ")":
                matched_parens += 1
                j += 1
            if matched_parens == paren_depth and j < n and tokens[j][0] == "punct" and tokens[j][1] == "]":
                hit_lines.append(str_lineno)
    return hit_lines


def is_valid_iso_date(value: str) -> bool:
    if not DATE_RE.match(value):
        return False
    try:
        datetime.date.fromisoformat(value)
    except ValueError:
        return False
    return True


def check_lua_source_redlines(rel: str, raw_text: str, errors: list[str]) -> None:
    lines = raw_text.splitlines()
    code_text = strip_lua_comments(raw_text)
    code_lines = code_text.splitlines()
    in_runtime = rel.startswith(("src/", "tests/testkit/"))

    for lineno, code_line in enumerate(code_lines, start=1):
        raw_line = lines[lineno - 1].strip() if lineno - 1 < len(lines) else code_line.strip()
        if in_runtime and SOCKET_BIND_RE.search(code_line):
            errors.append(
                f"禁止在 Skynet 服务或测试工具中对管道使用 socket.bind (SB-004): "
                f"{rel}:{lineno}: {raw_line}"
            )
        if rel.startswith("src/") and rel not in GETENV_ALLOWED_FILES and GETENV_RE.search(code_line):
            errors.append(
                f"禁止在 config/loader.lua 之外的底座源码直接调用 os.getenv / skynet.getenv: "
                f"{rel}:{lineno}: {raw_line}"
            )
        for target in REQUIRE_RE.findall(code_line):
            t_lower = target.lower()
            if any(tok in t_lower for tok in FORBIDDEN_STRUCTURAL_TOKENS) or any(
                t_lower.startswith(pref) for pref in FORBIDDEN_REQUIRE_PREFIXES
            ):
                errors.append(
                    f"底座 Lua require 纯净度违规：{rel}:{lineno} -> require('{target}')"
                )

    if in_runtime:
        for lineno in find_randomkey_violations(raw_text):
            raw_line = lines[lineno - 1].strip() if lineno - 1 < len(lines) else ""
            errors.append(
                f"禁止使用弱随机 randomkey（二进制随机字节改用 helper.crypto.random_bytes，文本令牌改用 helper.crypto.random_hex）: "
                f"{rel}:{lineno}: {raw_line}"
            )


def check_trailing_newline(path: Path, errors: list[str]) -> str:
    raw = path.read_bytes()
    rel = rel_str(path)
    if b"\r\n" in raw:
        errors.append(f"{rel}: 换行符必须为 LF")
    if not raw.endswith(b"\n") or raw.endswith(b"\n\n"):
        errors.append(f"{rel}: 文件末尾必须有且仅有一个换行符")
    return raw.decode("utf-8")


def check_links(
    md_path: Path,
    anchor_cache: dict[Path, set[str]],
    errors: list[str],
) -> set[Path]:
    resolved_targets: set[Path] = set()
    text = strip_code_blocks(md_path.read_text(encoding="utf-8"))
    for target in LINK_RE.findall(text):
        if target.startswith(("http://", "https://", "mailto:")):
            continue
        path_part, _, anchor = target.partition("#")
        dest = (md_path.parent / path_part).resolve() if path_part else md_path.resolve()
        try:
            dest.relative_to(BASE_ROOT.resolve())
        except ValueError:
            errors.append(f"{rel_str(md_path)}: 底座文档禁止外链到仓外 ({target})")
            continue
        if not dest.exists():
            errors.append(f"{rel_str(md_path)}: 悬空链接 ({target})")
            continue
        resolved_targets.add(dest)
        if anchor and dest.is_file() and dest.suffix == ".md":
            if dest not in anchor_cache:
                anchor_cache[dest] = collect_anchors(dest)
            if anchor.lower() not in anchor_cache[dest]:
                errors.append(
                    f"{rel_str(md_path)}: 找不到锚点 #{anchor} (目标 {rel_str(dest)})"
                )
    return resolved_targets


def iter_base_files() -> list[Path]:
    files: list[Path] = []
    for path in sorted(BASE_ROOT.rglob("*")):
        if not path.is_file():
            continue
        parts = path.relative_to(BASE_ROOT).parts
        if any(part in IGNORED_DIRS for part in parts):
            continue
        files.append(path)
    return files


def check_lessons(anchor_cache: dict[Path, set[str]], errors: list[str]) -> int:
    if not LESSONS_DOC.is_file():
        errors.append("缺少底座经验库 LESSONS.md")
        return 0

    text = check_trailing_newline(LESSONS_DOC, errors)
    check_links(LESSONS_DOC, anchor_cache, errors)

    anchors = {a.lower() for a in ANCHOR_RE.findall(text)}
    sections = [s for s in SB_SPLIT_RE.split(text) if SB_SPLIT_RE.match(s)]
    entries: set[str] = set()

    for raw_section in sections:
        section = re.sub(r'\n+<a\s+id="[^"]+"\s*></a>\s*$', "", raw_section.strip())
        match = SB_SECTION_RE.match(section)
        if not match:
            first_line = section.splitlines()[0]
            errors.append(f"LESSONS.md: 条目格式不符合模板 -> {first_line}")
            continue
        sbid, _title, _body, status, count_str, dates_raw = match.groups()
        if sbid in entries:
            errors.append(f"LESSONS.md: 重复编号 {sbid}")
        entries.add(sbid)

        dates = [d.strip() for d in dates_raw.split(",") if d.strip()]
        seen_count = int(count_str)
        if sbid.lower() not in anchors:
            errors.append(f'LESSONS.md: 缺少小写锚点 <a id="{sbid.lower()}"></a> ({sbid})')
        if any(not is_valid_iso_date(d) for d in dates):
            errors.append(f"LESSONS.md: 日期无效或格式不是 YYYY-MM-DD ({sbid}: {dates})")
        if seen_count != len(dates):
            errors.append(f"LESSONS.md: Seen 次数与日期数不一致 ({sbid}: {seen_count}× vs {dates})")
        if len(set(dates)) != len(dates):
            errors.append(f"LESSONS.md: 存在重复日期 ({sbid}: {dates})")
        if status == "Promoted" and seen_count < 3:
            errors.append(f"LESSONS.md: Promoted 条目复现日期不足 3 个 ({sbid})")

    max_id = max((int(k.split("-")[1]) for k in entries), default=0)
    next_match = SB_NEXT_RE.search(text)
    if not next_match:
        errors.append("LESSONS.md: 缺少顶部「下一编号：SB-NNN」游标")
    else:
        next_num = int(next_match.group(1))
        if next_num <= max_id:
            errors.append(
                f"LESSONS.md: 下一编号（SB-{next_num:03d}）必须大于当前最大编号（SB-{max_id:03d}）"
            )

    for path in iter_base_files():
        if path.resolve() in (LESSONS_DOC.resolve(), *IGNORED_SELF_SCRIPTS):
            continue
        if path.suffix not in TEXT_SUFFIXES and path.name not in TEXT_NAMES:
            continue
        content = path.read_text(encoding="utf-8", errors="ignore")
        for lineno, line in enumerate(content.splitlines(), start=1):
            for ref in SB_REF_RE.findall(line):
                if ref not in entries:
                    errors.append(f"存在失效的底座经验引用：{rel_str(path)}:{lineno}（缺少 {ref}）")

    return len(entries)


def check_purity_and_redlines(errors: list[str]) -> tuple[int, int]:
    scanned_files = 0
    scanned_lua = 0

    for path in iter_base_files():
        if path.resolve() in IGNORED_SELF_SCRIPTS:
            continue
        rel = rel_str(path)
        lower_rel = rel.lower()
        for token in FORBIDDEN_STRUCTURAL_TOKENS:
            if token in lower_rel:
                errors.append(f"底座路径纯净度违规（含 {token}）：{rel}")

        if path.suffix not in TEXT_SUFFIXES and path.name not in TEXT_NAMES:
            continue

        scanned_files += 1
        content = path.read_text(encoding="utf-8", errors="ignore")
        lines = content.splitlines()

        for lineno, line in enumerate(lines, start=1):
            for literal in FORBIDDEN_LITERALS:
                if literal in line:
                    errors.append(f"底座全文纯净度违规（含专有字面量 {literal}）：{rel}:{lineno}")

        if path.suffix == ".lua":
            in_runtime = rel.startswith(("src/", "tests/testkit/"))
            if in_runtime:
                scanned_lua += 1
            check_lua_source_redlines(rel, content, errors)

        if rel.startswith("native/") and path.suffix == ".c":
            for lineno, line in enumerate(lines, start=1):
                for mod in LUAOPEN_RE.findall(line):
                    if any(tok in mod.lower() for tok in ("agent_", "gateway", "app_center", "sandbox_manager")):
                        errors.append(f"底座 C 模块导出名纯净度违规：{rel}:{lineno} -> luaopen_{mod}")

        if rel == "toolchain.mk":
            for lineno, line in enumerate(lines, start=1):
                for mod in SO_TARGET_RE.findall(line):
                    if any(tok in mod.lower() for tok in ("agent_", "gateway", "app_center", "sandbox_manager")):
                        errors.append(f"底座编译产物名纯净度违规：{rel}:{lineno} -> {mod}.so")

    return scanned_files, scanned_lua


def check_agents_doc(anchor_cache: dict[Path, set[str]], errors: list[str]) -> None:
    if not AGENTS_DOC.is_file():
        errors.append(f"缺少必要文档: {rel_str(AGENTS_DOC)}")
        return
    check_trailing_newline(AGENTS_DOC, errors)
    check_links(AGENTS_DOC, anchor_cache, errors)


def main() -> int:
    errors: list[str] = []
    anchor_cache: dict[Path, set[str]] = {}

    check_agents_doc(anchor_cache, errors)

    required_ok = True
    for doc in (README_DOC, SKILL_DOC):
        if not doc.is_file():
            errors.append(f"缺少必要文档: {rel_str(doc)}")
            required_ok = False
            continue
        check_trailing_newline(doc, errors)

    if not DOCS_DIR.is_dir():
        errors.append("缺少主题手册目录: docs/")
        required_ok = False

    topic_docs = sorted(DOCS_DIR.glob("*.md")) if DOCS_DIR.is_dir() else []
    if not topic_docs:
        errors.append("主题手册目录为空: docs/")
        required_ok = False

    if required_ok:
        readme_targets = check_links(README_DOC, anchor_cache, errors)
        skill_targets = check_links(SKILL_DOC, anchor_cache, errors)

        doc_targets: set[Path] = set()
        for topic in topic_docs:
            check_trailing_newline(topic, errors)
            doc_targets |= check_links(topic, anchor_cache, errors)
            resolved = topic.resolve()
            if resolved not in readme_targets:
                errors.append(f"README.md 未导航到主题手册: {rel_str(topic)}")
            if resolved not in skill_targets:
                errors.append(f"SKILL.md 未导航到主题手册: {rel_str(topic)}")

        lua_files = sorted(BASE_ROOT.joinpath("src").rglob("*.lua"))
        native_files = sorted(BASE_ROOT.joinpath("native").glob("*.c"))
        testkit_files = sorted(BASE_ROOT.joinpath("tests", "testkit").glob("*.lua"))
        for path in lua_files + native_files + testkit_files:
            if path.resolve() not in doc_targets:
                errors.append(f"docs/*.md 未登记底座模块: {rel_str(path)}")

        if EXAMPLES_DIR.is_dir():
            for example_doc in sorted(EXAMPLES_DIR.rglob("*.md")):
                check_trailing_newline(example_doc, errors)
                check_links(example_doc, anchor_cache, errors)

        lesson_count = check_lessons(anchor_cache, errors)
        scanned_files, scanned_lua = check_purity_and_redlines(errors)
    else:
        lua_files, native_files, testkit_files = [], [], []
        lesson_count, scanned_files, scanned_lua = 0, 0, 0

    if errors:
        print(f"skynet-base 自检失败（共 {len(errors)} 项）：", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(
        f"skynet-base 自检通过：{len(topic_docs)} 份主题手册均已接入 README 与 Skill，"
        f"覆盖 {len(lua_files)} 个 Lua 模块、{len(native_files)} 个 C 模块、{len(testkit_files)} 个测试工具，"
        f"{lesson_count} 条 SB-* 经验有效，扫描 {scanned_files} 个文件（{scanned_lua} 个运行期 Lua）"
        f"纯净度、getenv、socket.bind 与 randomkey 红线全部通过。"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
