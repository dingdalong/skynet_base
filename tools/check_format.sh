#!/usr/bin/env bash
set -euo pipefail

tools_dir=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
server_root=$(CDPATH= cd -P "$tools_dir/../.." && pwd)
common_root=$(CDPATH= cd -P "$server_root/../common" && pwd)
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
	if [ ! -s "$file" ]; then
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

while IFS= read -r file; do
	check_file "$file"
done <<EOF
$(find "$server_root" \
	\( -name .git \
		-o -name 3rd -o -name luaclib -o -name bin \
		-o -name cservice -o -name logs \
		-o -name work_dir \
		-o -name build -o -name coverage \) -prune -o \
	-type f ! -name '._*' \( -name '*.c' -o -name '*.h' -o -name '*.sh' -o -name '*.json' \
		-o -name '*.md' -o -name '*.config' -o -name 'makefile' \
		-o -name 'Makefile' -o -name '*.mk' -o -name 'Dockerfile' -o -name 'Dockerfile.dockerignore' \
		-o -name '.editorconfig' -o -name '.gitignore' \) -print | sort)
EOF

while IFS= read -r file; do
	check_file "$file"
done <<EOF
$(find "$common_root/proto" -type f ! -name '._*' -name '*.json' -print | sort)
EOF

cd "$server_root"
lua "$tools_dir/format_sources.lua" --scope all --list0 | (
	while IFS= read -r -d '' file; do
		check_file "$file"
	done
	exit "$failed"
)

printf '%s\n' "格式检查通过"
