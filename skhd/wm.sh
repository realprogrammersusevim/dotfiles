# Shared helpers for the skhd → OmniWM scripts. Sourced, not executed.
# All state lives in OmniWM itself (scratchpad slots and window marks).

export PATH="/opt/homebrew/bin:$PATH"
WM_DIR=$(dirname "${BASH_SOURCE[0]}")

# Window ids for a bundle id, most recently used first.
# Pass --scratchpad or --no-scratchpad to filter.
wm_windows() {
  local bundle_id=$1 filter=${2:-}
  local select='.'
  case $filter in
    --scratchpad) select='select(.isScratchpad)' ;;
    --no-scratchpad) select='select(.isScratchpad | not)' ;;
  esac
  omniwmctl query windows --bundle-id "$bundle_id" --sort mru \
    --fields id,is-scratchpad --format json |
    jq -r ".result.payload.windows[] | $select | .id"
}

wm_focused_id() {
  omniwmctl query focused-window --format json | jq -r '.result.payload.window.id // empty'
}

wm_active_workspace() {
  omniwmctl query active-workspace --format json | jq -r '.result.payload.workspace.rawName'
}

# Ids of windows with a mark starting with $1, as "<window id> <rest of mark name>".
wm_marked() {
  omniwmctl window mark list --json | jq -r --arg p "$1" \
    '.result.payload.marks[] | select(.name | startswith($p)) | "\(.id) \(.name | ltrimstr($p))"'
}

# Focus the most recent window in the list, or cycle to the least recent one if
# a window from the list is already focused (repeated presses walk through all).
wm_focus_or_cycle() {
  local ids=("$@") focused
  ((${#ids[@]})) || return 1
  focused=$(wm_focused_id)
  if [[ ${ids[0]} == "$focused" ]]; then
    ((${#ids[@]} > 1)) && omniwmctl window focus "${ids[${#ids[@]}-1]}" >/dev/null
  else
    omniwmctl window focus "${ids[0]}" >/dev/null
  fi
  return 0
}

# Wait for OmniWM to report some state, without polling: follow event stream $2
# (it opens with the current state, so something that already happened counts)
# until jq filter $3, run on each event's payload, outputs something, and print
# that. Gives up after $1 seconds. Extra arguments go to jq (--arg, --argjson).
# usage: wm_await <seconds> <channel> <filter> [jq args...]
wm_await() {
  local limit=$1 channel=$2 filter=$3 pid out
  local fifo=${TMPDIR:-/tmp}/wm_await.$$.$RANDOM
  shift 3
  mkfifo "$fifo" || return 1
  timeout "$limit" omniwmctl subscribe "$channel" --format ndjson >"$fifo" &
  pid=$!
  out=$(jq -nr "$@" "first(inputs | select(.kind == \"event\") | .result.payload | $filter)" <"$fifo")
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  rm -f "$fifo"
  [[ -n $out ]] && echo "$out"
}

# Wait for a window id for $1 that is not in the newline-separated list $2.
wm_wait_new_window() {
  local new_id
  new_id=$(wm_await 6 windows-changed '($before | split("\n")) as $old
    | first(.windows[] | select(.app.bundleId == $bundle and (.id | IN($old[]) | not)) | .id)' \
    --arg bundle "$1" --arg before "$2")
  [[ -n $new_id ]] && echo "$new_id"
}

# Show scratchpad slot $1 holding window $2. When another scratchpad is showing,
# OmniWM's first toggle sometimes only hides that one, so toggle again if needed.
wm_scratchpad_show() {
  for _ in 1 2; do
    omniwmctl command scratchpad toggle "$1" >/dev/null
    wm_await 0.5 windows-changed '.windows[] | select(.id == $id and .isVisible) | .id' \
      --arg id "$2" >/dev/null && return 0
  done
  return 1
}

# Put window $1 into scratchpad slot $2 and show it centered.
# OmniWM shows a slot's window at the spot it saved when the window joined, and
# saves a new spot only from a move while the window is shown. So show it, and
# center it the moment OmniWM has put it there: a brief glimpse of the old spot
# on the first show, then it opens centered every time. (Centering it before it
# joins can't be done reliably: right after floating a window, OmniWM puts back
# its own frame over ours.)
wm_scratchpad_adopt() {
  local id=$1 slot=$2 pid number x y w h
  read -r x y w h < <(wm_overlay_geometry) || return 1
  read -r pid number < <(omniwmctl query windows --window "$id" --fields pid,window-id --format json |
    jq -r '.result.payload.windows[0] | "\(.pid) \(.windowId)"')
  omniwmctl window assign-to-scratchpad "$id" "$slot" >/dev/null
  wm_set_frame "$pid" "$number" "$x" "$y" "$w" "$h" \
    bash -c 'source "$1" && wm_scratchpad_show "$2" "$3"' _ "$WM_DIR/wm.sh" "$slot" "$id"
  omniwmctl window focus "$id" >/dev/null
}

# The frame for a quick-check overlay: a fixed fraction of the current display's
# usable area, centered. Prints "x y width height" in Accessibility coordinates.
# usage: wm_overlay_geometry [width-fraction] [height-fraction]
wm_overlay_geometry() {
  local wf=${1:-0.6} hf=${2:-0.75}
  # OmniWM reports Cocoa coordinates (origin bottom-left of the main display);
  # Accessibility wants top-left, so flip y using the main display's height.
  omniwmctl query displays --fields is-main,is-current,frame,visible-frame --format json |
    jq -r --argjson wf "$wf" --argjson hf "$hf" '
      .result.payload.displays as $d
      | ($d[] | select(.isMain) | .frame.height) as $mainH
      | ($d[] | select(.isCurrent) | .visibleFrame) as $v
      | ($v.width * $wf | floor) as $w | ($v.height * $hf | floor) as $h
      | [($v.x + ($v.width - $w) / 2 | floor),
         ($mainH - ($v.y + ($v.height - $h) / 2) - $h | floor), $w, $h]
      | @tsv'
}

# Move and resize a window through Accessibility, with set_frame.swift (built on
# first use and after edits; it takes milliseconds where AppleScript took ~200).
# Given a command that makes OmniWM move the window, it places the window once
# OmniWM is done (see there).
# usage: wm_set_frame <pid> <window-number> <x> <y> <width> <height> [command...]
WM_SET_FRAME=${XDG_CACHE_HOME:-$HOME/.cache}/skhd/set_frame
wm_set_frame() {
  local src=$WM_DIR/set_frame.swift
  if [[ ! -x $WM_SET_FRAME || $src -nt $WM_SET_FRAME ]]; then
    mkdir -p "${WM_SET_FRAME%/*}" &&
      swiftc -O -o "$WM_SET_FRAME.$$" "$src" &&
      mv -f "$WM_SET_FRAME.$$" "$WM_SET_FRAME" || return 1
  fi
  "$WM_SET_FRAME" "$@"
}
