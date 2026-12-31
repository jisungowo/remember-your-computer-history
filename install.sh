#!/bin/bash
# Same entry point for a clean checkout, a downloaded copy of the source and a later upgrade.
# Only what comes with macOS and the Command Line Tools is used.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
if [[ "$(uname -s)" != Darwin || "$EUID" == 0 ]]; then
    echo "请在 macOS 上使用自己的普通账户安装，无需 sudo。" >&2
    exit 2
fi
if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find swiftc >/dev/null 2>&1; then
    echo "需要 Apple 命令行工具。请运行 xcode-select --install，完成系统安装后再试。" >&2
    exit 2
fi
os="$(sw_vers -productVersion)"
swift_version="$(xcrun swiftc --version 2>&1)"
if [[ "${os%%.*}" -lt 14 || ! "$swift_version" =~ Swift\ version\ ([0-9]+) || "${BASH_REMATCH[1]}" -lt 6 ]]; then
    echo "需要 macOS 14 或以上和 Swift 6 工具链。" >&2
    exit 2
fi

# The checks install into a home of their own, never into this one.
home="$HOME" where=()
if [[ -n "${CH_CHECK_HOME:-}" ]]; then
    home="$CH_CHECK_HOME" where=(--in "$CH_CHECK_HOME")
fi
app="$home/Applications/Mac History.app"
number() {
    local found
    found="$(plutil -extract CFBundleVersion raw "$1" 2>/dev/null)" || found=""
    if [[ ! "$found" =~ ^[1-9][0-9]{0,8}$ ]]; then
        echo "读不出 $1 里的构建号，没有改动。" >&2
        return 1
    fi
    printf '%s\n' "$found"
}
# Nothing that is there runs before it is known to be whole and from this Mac.
trusted() {
    local certificate same=1
    [[ -d "$app" && ! -L "$app" ]] && codesign --verify --deep --strict "$app" 2>/dev/null || return 1
    certificate="$(mktemp -d /private/tmp/ch-public.XXXXXXXX)"
    codesign -d --extract-certificates="$certificate/leaf" "$app" 2>/dev/null &&
        cmp -s "$certificate/leaf0" "$home/Library/Application Support/Mac History/Signing/release.cer" || same=0
    rm -rf -- "$certificate"
    (( same ))
}
new="$(number App/Info.plist)"
if [[ -e "$app" || -L "$app" ]]; then
    if ! trusted; then
        echo "$app 没有通过签名校验，或者不是用这台 Mac 的签名身份签的。没有运行它，也没有改动。" >&2
        exit 1
    fi
    old="$(number "$app/Contents/Info.plist")"
    if (( old == new )); then
        # Nothing to build. It only looks at itself, and at who may look things up.
        exec "$app/Contents/MacOS/MacHistory" --install ${where[@]+"${where[@]}"} "$@"
    fi
    if (( old > new )); then
        echo "已经装了更新的版本（构建 ${old}），这份源码是构建 ${new}，没有改动。" >&2
        exit 1
    fi
fi

stage="$(mktemp -d /private/tmp/ch-release.XXXXXXXX)"
trap 'rm -rf -- "$stage"' EXIT
bundle="$(/bin/bash App/build.sh "$stage")"
"$bundle/Contents/MacOS/MacHistory" --install ${where[@]+"${where[@]}"} "$@"
