#!/bin/bash
# Regenerates docs/screenshots/ from the made-up projects in make-demo.sh, so no real project shows up.
# The pictures are saved as lossless WebP, a fifth the size of PNG, so it needs cwebp (brew install webp).
#
#   ./scripts/screenshots.sh          # overview, editor, compare, repeated, skills
#   ./scripts/screenshots.sh --audit  # also runs one real audit for audit.webp (needs claude or codex, uses ~1 min of usage)
#
# Add app arguments after a --, and OUT to save somewhere else. The Chinese set the website uses:
#   OUT=docs/screenshots/zh ./scripts/screenshots.sh -- -AppleLanguages '(zh-Hans)'
# Set ONLY to some of the names to take just those, as in ONLY=git.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v cwebp >/dev/null || { echo "Needs cwebp: brew install webp" >&2; exit 1; }

xcodebuild -project Rulebook.xcodeproj -scheme Rulebook -configuration Release -derivedDataPath build -quiet build
APP=build/Build/Products/Release/Rulebook.app/Contents/MacOS/Rulebook
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# A stand-in home, so paths in the UI read ~/Projects/...
DEMO="$WORK/home/Projects"
STORE="$WORK/store"
# The stand-in home gets global skills, which only the skills picture shows.
./scripts/make-demo.sh "$DEMO" "$WORK/home" >/dev/null
OUT="${OUT:-docs/screenshots}"
mkdir -p "$STORE" "$OUT"

AUDIT=""
if [ "${1:-}" = "--audit" ]; then AUDIT=1; shift; fi
if [ "${1:-}" = "--" ]; then shift; fi
EXTRA=("$@")

if [ -n "$AUDIT" ]; then
  "$APP" ${EXTRA[@]+"${EXTRA[@]}"} --root "$DEMO" --no-global --store "$STORE" --audit "$DEMO/aurora/AGENTS.md"
fi

shot() {
  local name=$1; shift
  if [ -n "${ONLY:-}" ] && [[ " $ONLY " != *" $name "* ]]; then return; fi
  local global=(--no-global)
  if [ "${1:-}" = "--global" ]; then global=(); shift; fi
  # The stand-in home also keeps this Mac's own settings and saved window size out of the pictures.
  HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" "$APP" ${EXTRA[@]+"${EXTRA[@]}"} --root "$DEMO" ${global[@]+"${global[@]}"} --store "$STORE" "$@" --snapshot "$WORK/shots/$name" >/dev/null 2>&1 &
  local pid=$!
  # Started from a shell while you're using another app, it isn't let to come to the front, and its window is
  # drawn as an inactive one. System Events can bring it forward (the terminal may ask to control it), and asks
  # until the app has taken its pictures and quit: an early ask can come before the app is there to hear it.
  # It runs from here rather than through `open`, so its screencapture keeps the terminal's Screen Recording access.
  while kill -0 "$pid" 2>/dev/null; do
    sleep 0.5
    osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $pid) to true" >/dev/null 2>&1 || true
  done
  wait "$pid" || true
  # With a sheet open, the sheet is the last window.
  cwebp -quiet -lossless -z 9 -metadata none "$(ls "$WORK/shots/$name"/window-*.png | sort | tail -1)" -o "$OUT/$name.webp"
  echo "$OUT/$name.webp"
}

shot overview
shot editor --select "$DEMO/harbor-api/CLAUDE.md"
shot compare --select "$DEMO/harbor-api/CLAUDE.md" --compare
shot repeated --repeated-rules
shot skills --global --skills
if [ -n "$AUDIT" ]; then shot audit --select "$DEMO/aurora/AGENTS.md"; fi

# The Git picture needs history: every project committed and pushed to a stand-in remote, then an afternoon's
# edits. Git runs without this Mac's own settings, so no signing key or hook of yours takes part.
if [ -z "${ONLY:-}" ] || [[ " $ONLY " == *" git "* ]]; then
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=Demo GIT_AUTHOR_EMAIL=demo@example.com GIT_COMMITTER_NAME=Demo GIT_COMMITTER_EMAIL=demo@example.com
  for dir in "$DEMO"/*/; do
    [ -d "$dir.git" ] || continue
    name=$(basename "$dir")
    git -C "$dir" add -A && git -C "$dir" commit -qm "Start" --allow-empty
    git init -q --bare "$WORK/remotes/$name.git"
    git -C "$dir" remote add origin "$WORK/remotes/$name.git"
    git -C "$dir" push -q -u origin HEAD 2>/dev/null
  done
  # harbor-api's CLAUDE.md catches up with its AGENTS.md, next to a note that isn't an agent file.
  sed -i '' 's/Go 1.23, Postgres 16/Go 1.24, Postgres 16/' "$DEMO/harbor-api/CLAUDE.md"
  echo "- Seed data lives in \`db/seed.sql\`; run \`make seed\` after a reset." >> "$DEMO/harbor-api/CLAUDE.md"
  echo "Ask about the berth API rate limits" > "$DEMO/harbor-api/notes.txt"
  echo "- Check the changelog section is in the same order as the last release." >> "$DEMO/aurora/.agents/skills/release-notes/SKILL.md"
  echo "- Amounts are integers in cents. Never use floats for money." >> "$DEMO/ledger/AGENTS.md"
  mkdir -p "$DEMO/kiln/.agents/skills/glaze-log"
  printf -- '---\nname: glaze-log\ndescription: Log a glaze test with its cone, clay body and photos.\n---\n\nRecord each test in tests/glazes.csv.\n' > "$DEMO/kiln/.agents/skills/glaze-log/SKILL.md"
  echo "- Run \`npm run lint\` before you push." >> "$DEMO/willow/AGENTS.md"
  git -C "$DEMO/willow" commit -qam "Ask for a lint run before pushing"
  shot git --git-repo "$DEMO/harbor-api"
fi
