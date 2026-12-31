#!/bin/bash
# App/assemble.sh PROGRAM BUNDLE: the app around a program, not signed yet.
# The same for one that is built here and one that is given out.
set -euo pipefail
app_dir="$(cd "$(dirname "$0")" && pwd -P)" bundle="$2"
mkdir "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$1" "$bundle/Contents/MacOS/MacHistory"
cp "$app_dir/Resources/History.icns" "$bundle/Contents/Resources/"
for locale in en zh-Hans; do
    mkdir "$bundle/Contents/Resources/$locale.lproj"
    cp "$app_dir/Resources/$locale.lproj/InfoPlist.strings" "$bundle/Contents/Resources/$locale.lproj/"
done
cp "$app_dir/Agent/Summarizer.md" "$app_dir/Agent/WorkItems.md" "$app_dir/Agent/SuggestionDecision.md" "$app_dir/Agent/Everywhere.md" "$bundle/Contents/Resources/"
cp "$app_dir/../docs/installed-zh.md" "$app_dir/../docs/installed-en.md" "$bundle/Contents/Resources/"
cp "$app_dir/Info.plist" "$bundle/Contents/"
plutil -lint -s "$bundle/Contents/Info.plist" >&2
