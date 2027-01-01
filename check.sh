#!/bin/bash
# Run all synthetic checks by default, or name groups to rerun just those.
# No invocation here reads personal records, sends input or calls a model.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
unset MAC_HISTORY_DISTRIBUTION

groups=(store capture e2e daily-update daily-scope bounds summaries mvp system settings agents query statistics desktop install package)
# Focused subsets. The default groups already include these checks.
choices="${groups[*]} ui refresh reader lists audit"
if [[ $# == 1 && "$1" == --help ]]; then
    echo "Run all checks with ./check.sh or select one or more groups."
    echo "${groups[*]}"
    echo "For focused checks, use ui (window, setup and settings), refresh (live updates and scrolling) or audit (capture boundaries)."
    echo "Select part of refresh with reader (summaries and reading) or lists (records, search, statistics and background updates)."
    exit 0
fi
if (( $# == 0 )); then set -- "${groups[@]}"; fi
products=()
for group in "$@"; do
    if [[ -z "$group" || "$group" == *[!a-z0-9-]* || " $choices " != *" $group "* ]]; then
        echo "Usage: ./check.sh [$choices] ..." >&2
        exit 2
    fi
    case "$group" in
        store) product=recorder-store-checks ;;
        capture|audit) product=recorder-capture-checks ;;
        e2e) product=recorder-e2e ;;
        *) product=MacHistory ;;
    esac
    if (( ${#products[@]} == 0 )) || [[ " ${products[*]} " != *" $product "* ]]; then
        products+=("$product")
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
if (( ${#products[@]} == 4 )); then
    swift build >&2
else
    for product in "${products[@]}"; do swift build --product "$product" >&2; done
fi
bin="$(swift build --show-bin-path)"

for group in "$@"; do
    printf '\n== %s\n' "$group"
    began=$SECONDS
    case "$group" in
        store|capture) "$bin/recorder-$group-checks" ;;
        audit) "$bin/recorder-capture-checks" --audit ;;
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
