#!/usr/bin/env bash
set -euo pipefail

tools_dir=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
scan_root=$(CDPATH= cd -P "$tools_dir/.." && pwd)
git_root=""
extra_dirs=()
exclude_dirs=()

while [ $# -gt 0 ]; do
	case "$1" in
		--root)
			shift
			[ $# -gt 0 ] || { printf '%s\n' "缺少 --root 参数" >&2; exit 2; }
			scan_root=$(CDPATH= cd -P "$1" && pwd)
			;;
		--git-root)
			shift
			[ $# -gt 0 ] || { printf '%s\n' "缺少 --git-root 参数" >&2; exit 2; }
			git_root=$(CDPATH= cd -P "$1" && pwd)
			;;
		--extra-dir)
			shift
			[ $# -gt 0 ] || { printf '%s\n' "缺少 --extra-dir 参数" >&2; exit 2; }
			extra_dirs+=("$(CDPATH= cd -P "$1" && pwd)")
			;;
		--exclude-dir)
			shift
			[ $# -gt 0 ] || { printf '%s\n' "缺少 --exclude-dir 参数" >&2; exit 2; }
			exclude_dirs+=("$(CDPATH= cd -P "$1" && pwd)")
			;;
		*)
			printf '未知参数: %s\n' "$1" >&2
			exit 2
			;;
	esac
	shift
done

if [ -z "$git_root" ]; then
	git_root="$scan_root"
fi

failed=0

report() {
	printf '%s\n' "$1" >&2
	failed=1
}

final_byte() {
	if [ ! -s "$1" ]; then
		printf '%s' ""
		return
	fi
	tail -c 1 "$1" | od -An -t u1 | tr -d ' \n'
}

last_two_bytes() {
	if [ ! -s "$1" ]; then
		printf '%s' ""
		return
	fi
	tail -c 2 "$1" | od -An -t u1 | tr -d ' \n'
}

check_file() {
	file=$1
	if [ -z "$file" ] || [ ! -s "$file" ]; then
		return
	fi

	if [ "$(final_byte "$file")" != "10" ]; then
		report "$file: 文件末尾缺少换行"
	fi
	if [ "$(last_two_bytes "$file")" = "1010" ]; then
		report "$file: 文件末尾存在多个换行"
	fi

	if LC_ALL=C grep -n "$(printf '\r')$" "$file" >/dev/null 2>&1; then
		report "$file: 禁止 CRLF 行尾"
	fi

	case "$file" in
		*.md)
			;;
		*)
			if LC_ALL=C grep -n '[[:blank:]]$' "$file" >/dev/null 2>&1; then
				report "$file: 存在行尾空白"
			fi
			;;
	esac
}

exclude_expr=()
if [ "${#exclude_dirs[@]}" -gt 0 ]; then
	for exclude_dir in "${exclude_dirs[@]}"; do
		exclude_expr+=(-o -path "$exclude_dir")
	done
fi

while IFS= read -r file; do
	check_file "$file"
done <<EOF
$(find "$scan_root" \
	\( -name .git \
		-o -name 3rd -o -name luaclib -o -name bin \
		-o -name cservice -o -name logs \
		-o -name work_dir \
		-o -name build -o -name coverage \
		${exclude_expr[@]+"${exclude_expr[@]}"} \) -prune -o \
	-type f ! -name '._*' \( -name '*.c' -o -name '*.h' -o -name '*.sh' -o -name '*.json' \
		-o -name '*.md' -o -name '*.config' -o -name '*.path' -o -name '*.yml' -o -name '*.yaml' \
		-o -name '*.alloy' -o -name '*.env' \
		-o -name '*.py' -o -name 'makefile' -o -name 'Makefile' -o -name '*.mk' \
		-o -name 'Dockerfile' -o -name 'Dockerfile.dockerignore' \
		-o -name '.editorconfig' -o -name '.gitignore' -o -name '.gitmodules' -o -name 'LICENSE' \) -print | sort)
EOF

if [ "${#extra_dirs[@]}" -gt 0 ]; then
	for extra_dir in "${extra_dirs[@]}"; do
		while IFS= read -r file; do
			check_file "$file"
		done <<EOF
$(find "$extra_dir" -type f ! -name '._*' -name '*.json' -print | sort)
EOF
	done
fi

lua "$tools_dir/format_sources.lua" --root "$git_root" --scope all --list0 | (
	while IFS= read -r -d '' file; do
		check_file "$file"
	done
	exit "$failed"
)

printf '%s\n' "格式检查通过"
