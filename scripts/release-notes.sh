#!/bin/bash
# Shared by the build and publishing steps. Sourcing this file never loads release credentials.
notes_planner="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/release-notes.py"

parse_release_options() {
  DRY_RUN=false
  PUBLISH_PUBLIC=false
  MANUAL_NOTES=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --notes)
        # A missing value must never swallow the safety flag in "--notes --dry-run".
        if [ -z "${2:-}" ] || [[ "$2" == --* || "$2" == -h ]]; then
          echo "Expected text after --notes" >&2
          return 1
        fi
        MANUAL_NOTES="$2"
        shift 2 ;;
      --publish-public) PUBLISH_PUBLIC=true; shift ;;
      --dry-run) DRY_RUN=true; shift ;;
      -h|--help) show_help; exit 0 ;;
      *) echo "Unknown argument: $1" >&2; return 1 ;;
    esac
  done
}

# Stage next to the original for atomic replacement. Keep a snapshot so an edit
# made during signing or upload cannot be silently overwritten.
stage_release_notes() {
  notes_stage="$(mktemp -d "$RELEASE_NOTES_FILE.XXXXXXXX")" || return 1
  trap 'rm -rf "$notes_stage"' EXIT
  cp -p "$RELEASE_NOTES_FILE" "$notes_stage/original" || return 1
  cp -p "$notes_stage/original" "$notes_stage/next"
}

finish_release_notes() {
  [ -n "${notes_stage:-}" ] || return 0
  if ! cmp -s "$RELEASE_NOTES_FILE" "$notes_stage/original"; then
    echo "RELEASE_NOTES.md changed during the release. Review it before retrying." >&2
    return 1
  fi
  if ! cmp -s "$notes_stage/original" "$notes_stage/next"; then
    mv "$notes_stage/next" "$RELEASE_NOTES_FILE"
  fi
}

prepare_build_notes() (
  stage_release_notes || exit 1
  /usr/bin/python3 "$notes_planner" build "$notes_stage/next" "$1" "$2" || exit 1
  finish_release_notes
)

prepare_release_notes() {
  local mode=preview file="$RELEASE_NOTES_FILE"
  notes_stage=""
  if [ "$PUBLISH_PUBLIC" = true ]; then
    mode=public
  elif [ "$DRY_RUN" = false ]; then
    stage_release_notes || return 1
    file="$notes_stage/next"
    mode=release
  fi
  RELEASE_NOTES="$(/usr/bin/python3 "$notes_planner" "$mode" "$file" "$1" "$MANUAL_NOTES")" || return 1
}

# Sparkle's update window shows the notes as HTML.
convert_markdown_to_html() {
  local markdown="$1"
  local html=""
  local in_list=false
  
  while IFS= read -r line; do
    # Skip empty lines
    [ -z "$line" ] && continue
    
    # Escape HTML first, so `rapto space <number>` keeps its placeholder. Then convert
    # **bold** to <strong>bold</strong> and `command` to <code>command</code>
    line="$(echo "$line" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
      -e 's/\*\*\([^*]*\)\*\*/<strong>\1<\/strong>/g' -e 's/`\([^`]*\)`/<code>\1<\/code>/g')"
    
    # Convert ### Heading to <h2>Heading</h2>
    if [[ "$line" =~ ^###[[:space:]](.+)$ ]]; then
      local heading="${BASH_REMATCH[1]}"
      # Close list if open
      if [ "$in_list" = true ]; then
        html+="        </ul>"$'\n'
        in_list=false
      fi
      html+="        <h2>$heading</h2>"$'\n'
    # Convert - List item to <li>List item</li>
    elif [[ "$line" =~ ^-[[:space:]](.+)$ ]]; then
      local item="${BASH_REMATCH[1]}"
      # Convert **bold** in item text (already done above, but ensure)
      item="$(echo "$item" | sed 's/\*\*\([^*]*\)\*\*/<strong>\1<\/strong>/g')"
      # Open list if not open
      if [ "$in_list" = false ]; then
        html+="        <ul>"$'\n'
        in_list=true
      fi
      html+="          <li>$item</li>"$'\n'
    fi
  done <<< "$markdown"
  
  # Close list if still open
  if [ "$in_list" = true ]; then
    html+="        </ul>"$'\n'
  fi
  
  echo "$html"
}
