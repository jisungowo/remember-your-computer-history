#!/bin/bash
# App/release.sh [FOLDER]: the app to give out, for both kinds of Mac, and
# checked by installing it into a home of its own. It carries no identity:
# every Mac signs its own copy. `--from PROGRAM` packs a program that is built
# already, for the checks.
set -euo pipefail
export MAC_HISTORY_DISTRIBUTION=1
umask 022
app_dir="$(cd "$(dirname "$0")" && pwd -P)" from=""
release_usage() {
    echo "用法为 /bin/bash App/release.sh [--from 已编译的可执行文件] [已有输出目录]"
}
if [[ "${1:-}" == --help ]]; then release_usage; exit 0; fi
if [[ "${1:-}" == --from ]]; then
    if [[ ! -f "${2:-}" || ! -x "${2:-}" ]]; then release_usage >&2; exit 2; fi
    from="$2"
    shift 2
fi
if (( $# > 1 )); then release_usage >&2; exit 2; fi
output="${1:-$(mktemp -d /private/tmp/ch-release.XXXXXXXX)}"
output="$(cd "$output" && pwd -P)"
zip="$output/Mac-History.zip"
if [[ -e "$zip" || -L "$zip" || -e "$zip.sha256" || -L "$zip.sha256" ]]; then
    echo "目标压缩包或校验文件已存在，请换一个空目录。" >&2
    exit 1
fi
scratch="$(mktemp -d /private/tmp/ch-package.XXXXXXXX)"
trial="$(mktemp -d /private/tmp/ch-trial-XXXXXXXX)"
trap 'rm -rf -- "$scratch" "$trial"' EXIT

program="$scratch/MacHistory"
if [[ -n "$from" ]]; then cp "$from" "$program"; else
    if [[ -n "$(git -C "$app_dir/.." status --porcelain 2>/dev/null)" ]]; then echo "注意：有没提交的改动，会一起打进去。" >&2; fi
    # Built from a copy, because the program remembers where its source was.
    mkdir "$scratch/source"
    for part in Package.swift Sources Tests App; do ditto --noextattr --norsrc "$app_dir/../$part" "$scratch/source/$part"; done
    programs=()
    for arch in arm64 x86_64; do
        echo "正在编译 ${arch}，要几分钟。" >&2
        build=(swift build --package-path "$scratch/source" --scratch-path "$scratch/$arch" -c release --triple "$arch-apple-macosx14.0" -Xswiftc -suppress-warnings)
        "${build[@]}" --quiet --product MacHistory >&2
        programs+=("$("${build[@]}" --show-bin-path)/MacHistory")
    done
    lipo -create "${programs[@]}" -output "$program"
    strip -x "$program" 2>/dev/null
    lipo "$program" -verify_arch arm64 x86_64
    # Exercise only the files that ship. A missing resource must not fall
    # back to the compiler's source location during the package check.
    mv "$scratch/source" "$scratch/build-source"
fi
bundle="$scratch/Mac History.app"
/bin/bash "$app_dir/assemble.sh" "$program" "$bundle"
codesign --force --sign - --timestamp=none "$bundle" 2>/dev/null
codesign --verify --deep --strict "$bundle"
if [[ -z "$from" ]]; then
    if LC_ALL=C grep -rlF -e "$HOME" -e "$(id -un)" -e "$(scutil --get LocalHostName 2>/dev/null || hostname -s)" "$bundle" >&2; then
        echo "包里有这台 Mac 的用户名、主目录或电脑名，没有打出来。" >&2
        exit 1
    elif [[ $? != 1 ]]; then
        echo "无法检查包里有没有本机信息，已停止打包。" >&2
        exit 1
    fi
fi
ditto -c -k --norsrc --noextattr --noacl --keepParent "$bundle" "$scratch/Mac-History.zip"

# The very file that goes out, as somebody would get it.
ditto -x -k "$scratch/Mac-History.zip" "$trial"
(cd "$trial" && "$trial/Mac History.app/Contents/MacOS/MacHistory" --check-session package) >&2
(cd "$scratch" && shasum -a 256 Mac-History.zip > Mac-History.zip.sha256)
mv "$scratch/Mac-History.zip" "$zip"
mv "$scratch/Mac-History.zip.sha256" "$zip.sha256"
printf '%s\n' "$zip"
