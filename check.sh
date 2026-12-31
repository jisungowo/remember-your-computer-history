#!/bin/bash
# Run every synthetic check. Never reads personal records or posts input to other apps.
set -euo pipefail
cd "$(dirname "$0")"
umask 077

step() { printf '\n== %s\n' "$1"; }

step "build"
swift build >&2
bin="$(swift build --show-bin-path)"

step "what each check verifies"
python3 -B Tests/spec_index.py

step "store"
"$bin/recorder-store-checks"

step "capture"
"$bin/recorder-capture-checks"

step "from a window to the files and back"
"$bin/recorder-e2e"

step "app"
for test in daily-update daily-scope bounds summaries mvp system settings agents query statistics desktop; do
    dir="$(mktemp -d /private/tmp/ch-trial-XXXXXXXX)"
    (cd "$dir" && "$bin/MacHistory" --check-session "$test")
    rm -rf -- "$dir"
    echo "PASS app $test"
done

if [[ -d App/Acceptance ]]; then
    step "acceptance"
    for check in App/Acceptance/*check*.py; do
        [[ -f "$check" ]] || continue
        (cd App/Acceptance && python3 -B "$(basename "$check")")
    done
fi

step "install"
dir="$(mktemp -d /private/tmp/ch-trial-XXXXXXXX)"
(cd "$dir" && "$bin/MacHistory" --check-session install)
rm -rf -- "$dir"

step "the app as it is given out"
dir="$(mktemp -d /private/tmp/ch-release.XXXXXXXX)"
/bin/bash App/release.sh --from "$bin/MacHistory" "$dir"
rm -rf -- "$dir"

printf '\nAll checks passed.\n'
