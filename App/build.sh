#!/bin/bash
set -euo pipefail
export MAC_HISTORY_DISTRIBUTION=1

app_dir="$(cd "$(dirname "$0")" && pwd -P)"
if (( $# > 1 )); then
    echo "用法：App/build.sh [已有输出目录]" >&2
    exit 2
fi
output="${1:-$(mktemp -d /private/tmp/ch-release.XXXXXXXX)}"
output="$(cd "$output" && pwd -P)"
version="$(plutil -extract CFBundleShortVersionString raw "$app_dir/Info.plist")"
bundle="$output/Mac History $version.app"
if [[ -e "$bundle" || -L "$bundle" ]]; then
    echo "同名应用已存在，请换一个空目录。" >&2
    exit 1
fi

scratch="$(mktemp -d /private/tmp/ch-swift.XXXXXXXX)"
trap 'rm -rf -- "$scratch"' EXIT
build=(swift build --package-path "$app_dir/.." --scratch-path "$scratch/build" -c release -Xswiftc -suppress-warnings)
echo "正在从源码编译，要几分钟。" >&2
"${build[@]}" --quiet --product MacHistory >&2
bin="$("${build[@]}" --show-bin-path)"
/bin/bash "$app_dir/assemble.sh" "$bin/MacHistory" "$bundle"
# Signs itself with the identity of this Mac, which it makes the first time.
where=()
[[ -z "${CH_CHECK_HOME:-}" ]] || where=(--in "$CH_CHECK_HOME")
"$bin/MacHistory" --sign ${where[@]+"${where[@]}"} "$bundle" >&2
printf '%s\n' "$bundle"
