#!/bin/bash
# Exercise the release planner on fixtures only. No build, signing, credentials or network.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
source "$root/scripts/release-notes.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
RELEASE_NOTES_FILE="$work/Release Notes.md"
original="$work/original"
cat > "$original" <<'NOTES'
# Release Notes

## Version 6.10

### New
-

### Fixes
- Draft change

---

## Version 6.9

### Fixes
- Published change

---

## Version 6.1

### Fixes
- Older change

---
NOTES

fail() { echo "FAIL: $*" >&2; exit 1; }

# Bash disables errexit in an if condition. Propagate both failures explicitly.
run_plan() (
  version="$1"
  shift
  parse_release_options "$@" || exit 1
  prepare_release_notes "$version" || exit 1
  printf '%s\n' "$RELEASE_NOTES"
  finish_release_notes
)

reject() {
  cp "$RELEASE_NOTES_FILE" "$work/before"
  if run_plan "$@" > "$work/out" 2>&1; then fail "accepted $*"; fi
  cmp "$work/before" "$RELEASE_NOTES_FILE"
}

# The update window shows commands as code and keeps their placeholders.
html="$(convert_markdown_to_html '### New
- Run `rapto space <number>` or drag & drop
- **Bold** text

### Fixes
- Plain text')"
cat > "$work/expected.html" <<'HTML'
        <h2>New</h2>
        <ul>
          <li>Run <code>rapto space &lt;number&gt;</code> or drag &amp; drop</li>
          <li><strong>Bold</strong> text</li>
        </ul>
        <h2>Fixes</h2>
        <ul>
          <li>Plain text</li>
        </ul>
HTML
printf '%s\n' "$html" | diff "$work/expected.html" - || fail "update window notes"

cp "$original" "$RELEASE_NOTES_FILE"
for version in 6.9 6.9.1 6.10 7.0; do
  preview="$(run_plan "$version" --dry-run)"
  cmp "$original" "$RELEASE_NOTES_FILE"
  if [ "$version" = 6.9 ]; then
    [ "$preview" = $'### Fixes\n- Published change' ] || fail "wrong existing notes"
  else
    [ "$preview" = $'### Fixes\n- Draft change' ] || fail "wrong draft for $version"
  fi
done

[ "$(run_plan 6.9 --dry-run --publish-public)" = $'### Fixes\n- Published change' ] || fail "public selection"
[ "$(run_plan 6.9.1 --notes 'Manual text' --dry-run)" = "Manual text" ] || fail "manual text"
cmp "$original" "$RELEASE_NOTES_FILE"
reject 6.9.1 --notes --dry-run
reject 6.9.1 --notes
reject 6.9.1 --publish-public
reject 6.9.1 --dry-run --publish-public
# An older build must not displace the most recent release in Sparkle or Homebrew.
reject 6.1
reject 6.1 --publish-public
reject 6.8 --notes "Manual text"
for version in '' 6 6. .9 6..1 6.9. 6.9.1.2 6.9-beta v6.9 '6.9 ' '6x9'; do
  reject "$version" --notes "Manual text"
  reject "$version" --publish-public --dry-run
done

# Both normal and public retries must leave the next draft intact.
run_plan 6.9 > "$work/out"
run_plan 6.9 --publish-public > "$work/out"
cmp "$original" "$RELEASE_NOTES_FILE"

for pair in 6.9:6.10 6.9.1:6.10 6.10:6.11 7.0:7.1 6.09.2:6.10; do
  version="${pair%:*}"
  next="${pair#*:}"
  sed '/^## Version 6.9$/,$d' "$original" > "$RELEASE_NOTES_FILE"
  run_plan "$version" > "$work/out"
  grep '^## Version ' "$RELEASE_NOTES_FILE" > "$work/headings"
  printf '## Version %s\n## Version %s\n' "$next" "$version" | cmp - "$work/headings"
  cp "$RELEASE_NOTES_FILE" "$work/after"
  run_plan "$version" --publish-public > "$work/public"
  cmp "$work/out" "$work/public"
  run_plan "$version" > "$work/retry"
  cmp "$work/out" "$work/retry"
  cmp "$work/after" "$RELEASE_NOTES_FILE"
done

# A blank or missing block cannot borrow a different version's notes.
sed 's/- Published change/-/' "$original" > "$RELEASE_NOTES_FILE"
reject 6.9 --publish-public
reject 6.9
cp "$original" "$RELEASE_NOTES_FILE"
printf '\n## Version 6.9\n\n---\n' >> "$RELEASE_NOTES_FILE"
reject 6.9 --dry-run
reject 6.9 --publish-public
reject 6.10 --notes "Manual text"
sed 's/## Version 6.10/## Version 6.9-beta/' "$original" > "$RELEASE_NOTES_FILE"
reject 7.0
sed 's/## Version 6.1$/## Version 6.09/' "$original" > "$RELEASE_NOTES_FILE"
reject 6.9

# Simulate an interrupted upload and an edit made between preparation and completion.
cp "$original" "$RELEASE_NOTES_FILE"
(
  parse_release_options
  prepare_release_notes 6.9.1
  cmp "$original" "$RELEASE_NOTES_FILE"
)
cmp "$original" "$RELEASE_NOTES_FILE"
(
  parse_release_options
  prepare_release_notes 6.9.1
  echo "Concurrent edit" >> "$RELEASE_NOTES_FILE"
  if finish_release_notes 2>/dev/null; then fail "overwrote a concurrent edit"; fi
  grep -q '^Concurrent edit$' "$RELEASE_NOTES_FILE"
)

# A patch or major bump must be reflected in the file bundled by Xcode.
for pair in patch:6.9.1 minor:6.10 major:7.0 none:6.9; do
  cp "$original" "$RELEASE_NOTES_FILE"
  version="$(prepare_build_notes 6.9 "${pair%:*}")"
  [ "$version" = "${pair#*:}" ] || fail "wrong version for $pair"
  if [ "$version" = 6.9 ]; then
    cmp "$original" "$RELEASE_NOTES_FILE"
  else
    sed "s/^## Version 6.10$/## Version $version/" "$original" | cmp - "$RELEASE_NOTES_FILE"
  fi
done
awk '{printf "%s\r\n", $0}' "$original" > "$RELEASE_NOTES_FILE"
cp "$RELEASE_NOTES_FILE" "$work/before"
prepare_build_notes 6.9 minor > "$work/out"
cmp "$work/before" "$RELEASE_NOTES_FILE"
if prepare_build_notes 6.9-beta patch > "$work/out" 2>&1; then fail "accepted an invalid build version"; fi
cmp "$work/before" "$RELEASE_NOTES_FILE"
echo "Release notes checks passed"
