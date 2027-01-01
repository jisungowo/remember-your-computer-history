#!/bin/bash
# Run all synthetic checks by default, or name groups to rerun just those.
# No invocation here reads personal records, sends input or calls a model.
set -euo pipefail
cd "$(dirname "$0")"
umask 077

groups=(store capture e2e daily-update daily-scope bounds summaries mvp system settings agents query statistics desktop install package)
if [[ $# == 1 && "$1" == --help ]]; then
    echo "Run all checks with ./check.sh or select one or more groups from: ${groups[*]}"
    exit 0
fi
if (( $# == 0 )); then set -- "${groups[@]}"; fi
for group in "$@"; do
    if [[ -z "$group" || "$group" == *[!a-z0-9-]* || " ${groups[*]} " != *" $group "* ]]; then
        echo "Usage: ./check.sh [${groups[*]}] ..." >&2
        exit 2
    fi
done

# Preserve failure status and remove even a failed test's temporary keychain.
trial() (
    dir="$(mktemp -d /private/tmp/ch-trial-XXXXXXXX)"
    trap 'rm -rf -- "$dir"' EXIT
    cd "$dir"
    "$bin/MacHistory" --check-session "$1"
)
package() (
    dir="$(mktemp -d /private/tmp/ch-release.XXXXXXXX)"
    trap 'rm -rf -- "$dir"' EXIT
    echo "Testing the local build as a package. Run App/release.sh separately for a universal release."
    /bin/bash App/release.sh --from "$bin/MacHistory" "$dir"
    (cd "$dir" && shasum -a 256 -c Mac-History.zip.sha256)
)

echo "== what each check verifies"
python3 -B Tests/spec_index.py
echo "== build"
swift build >&2
bin="$(swift build --show-bin-path)"

for group in "$@"; do
    printf '\n== %s\n' "$group"
    began=$SECONDS
    case "$group" in
        store|capture) "$bin/recorder-$group-checks" ;;
        e2e) "$bin/recorder-e2e" ;;
        package) package ;;
        *) trial "$group" ;;
    esac
    printf 'PASS group %s (%ds)\n' "$group" "$((SECONDS-began))"
done
if [[ "$*" == "${groups[*]}" ]]; then
    printf '\nAll checks passed.\n'
else
    printf '\nSelected checks passed: %s\n' "$*"
fi
