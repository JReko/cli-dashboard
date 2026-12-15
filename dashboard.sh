#!/usr/bin/env bash
# dashboard.sh — entry point. Validates requirements, then renders enabled
# components on a refresh loop.
#
# Refreshes run in the background: every component is fetched+rendered in its
# own subprocess while the previous frame stays on screen with a spinner in the
# status bar. The frame is swapped in one repaint once all of them are in, so
# the dashboard is never half-updated and never blank.
#
# Components publish numbers with ui_metric; the pulse strip on top is drawn
# from them in the foreground once every worker is in.
#
# Each body component is drawn in a rounded panel, stacked full width top to
# bottom in registry order. When that stack can't fit the terminal height and
# the terminal is wide enough, GitHub keeps a left column and the rest stack on
# the right (DASHBOARD_COLUMNS). What still doesn't fit is squeezed: optional
# lines go, then the pulse strip folds to one line, then table rows are
# trimmed ("+N more"). A resize triggers a refresh at the new size.

set -euo pipefail

DASHBOARD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/ui.sh
source "${DASHBOARD_DIR}/lib/ui.sh"
# shellcheck source=lib/log.sh
source "${DASHBOARD_DIR}/lib/log.sh"
# shellcheck source=config.sh
source "${DASHBOARD_DIR}/config.sh"
# shellcheck source=lib/refresh.sh
source "${DASHBOARD_DIR}/lib/refresh.sh"
# shellcheck source=lib/demo.sh
source "${DASHBOARD_DIR}/lib/demo.sh"
# shellcheck source=requirements.sh
source "${DASHBOARD_DIR}/requirements.sh"
# shellcheck source=components/brew/brew.sh
source "${DASHBOARD_DIR}/components/brew/brew.sh"
# shellcheck source=components/github/github.sh
source "${DASHBOARD_DIR}/components/github/github.sh"
# shellcheck source=components/pulse/pulse.sh
source "${DASHBOARD_DIR}/components/pulse/pulse.sh"
# shellcheck source=components/jira/jira.sh
source "${DASHBOARD_DIR}/components/jira/jira.sh"
# shellcheck source=components/ssh/ssh.sh
source "${DASHBOARD_DIR}/components/ssh/ssh.sh"
# shellcheck source=components/version/version.sh
source "${DASHBOARD_DIR}/components/version/version.sh"

# --- Frame state -------------------------------------------------------------
# What is currently on screen. Held across cycles so a refresh in flight can
# keep showing the last good frame.
DASHBOARD_FRAME=''            # body: every section, concatenated
DASHBOARD_VERSION=''          # version component's inline status-bar fragment
DASHBOARD_UPDATED_AT=''       # clock of the last completed refresh
DASHBOARD_FAILED=()           # component names that failed last cycle
DASHBOARD_TOTAL=0             # components in the last cycle
DASHBOARD_SHUTDOWN=false
DASHBOARD_SLEEP_PID=''
DASHBOARD_WAKE=false          # set by SIGWINCH to cut the interactive sleep short
DASHBOARD_KEYS=false          # stdin is a tty: `r` triggers a refresh
DASHBOARD_STTY=''             # tty settings to restore on exit

DASHBOARD_COLS=80             # terminal width the current layout was built for
DASHBOARD_LINES=0             # terminal height; 0 = unknown, nothing is trimmed

# Registry. Order here is priority order on screen: what needs me first. Body
# components render a panel; status components render inline into the status
# bar. DASHBOARD_COLUMN says which column a panel goes to when the layout
# splits in two: 1 main (left), 2 side (right).
DASHBOARD_BODY=()
DASHBOARD_STATUS=()
DASHBOARD_PULSE=false         # pulse strip on top, rendered in the foreground
declare -A DASHBOARD_COLUMN=()

dashboard_register_components() {
  DASHBOARD_BODY=()
  DASHBOARD_STATUS=()
  DASHBOARD_COLUMN=()
  DASHBOARD_PULSE=false
  if config_enabled COMPONENT_PULSE;   then DASHBOARD_PULSE=true; fi
  if config_enabled COMPONENT_GITHUB;  then DASHBOARD_BODY+=(github:github_render); DASHBOARD_COLUMN[github]=1; fi
  if config_enabled COMPONENT_JIRA;    then DASHBOARD_BODY+=(jira:jira_render);     DASHBOARD_COLUMN[jira]=2;   fi
  if config_enabled COMPONENT_SSH;     then DASHBOARD_BODY+=(ssh:ssh_render);       DASHBOARD_COLUMN[ssh]=2;    fi
  if config_enabled COMPONENT_BREW;    then DASHBOARD_BODY+=(brew:brew_render);     DASHBOARD_COLUMN[brew]=2;   fi
  if config_enabled COMPONENT_VERSION; then DASHBOARD_STATUS+=(version:version_render); fi
  DASHBOARD_MODE=stack
  if [[ $DASHBOARD_COLUMNS == always ]]; then DASHBOARD_MODE=columns; fi
}

# --- Layout ------------------------------------------------------------------

# dashboard_measure — terminal size. Asked of /dev/tty with stty: tput inside
# $(...) has no tty on stdout and silently answers 80x24. Off a tty (pipes,
# screenshots) COLUMNS/LINES are used if set, else 100 wide and no height cap.
dashboard_measure() {
  local cols='' lines='' size=''
  if [[ -t 1 ]]; then
    size=$(stty size </dev/tty) || size=''
    read -r lines cols <<<"$size" || true
  fi
  if [[ ! $cols =~ ^[0-9]+$ ]] || (( cols < 40 )); then cols=${COLUMNS:-}; fi
  if [[ ! $cols =~ ^[0-9]+$ ]] || (( cols < 40 )); then cols=100; fi
  if [[ ! $lines =~ ^[0-9]+$ ]] || (( lines < 10 )); then lines=${LINES:-}; fi
  if [[ ! $lines =~ ^[0-9]+$ ]] || (( lines < 10 )); then lines=0; fi
  DASHBOARD_COLS=$cols
  DASHBOARD_LINES=$lines
}

# The layout is a full-width stack, or two columns: main (GitHub) on the left,
# the rest stacked on the right. DASHBOARD_MODE is the one wanted; the layout
# falls back to the stack when the terminal is too narrow for two columns.
DASHBOARD_MODE=stack          # stack|columns, wanted
DASHBOARD_LAYOUT=()           # one entry per screen column: space-separated panels
DASHBOARD_LAYOUT_WIDTH=()     # outer width of each screen column

# dashboard_columns_possible — two columns fit the terminal and both have
# something in them.
dashboard_columns_possible() {
  local entry has_main=false has_side=false
  if [[ $DASHBOARD_COLUMNS == never ]]; then return 1; fi
  if (( DASHBOARD_COLS - DASHBOARD_SIDE_WIDTH - 1 < DASHBOARD_MAIN_MIN_WIDTH )); then return 1; fi
  for entry in ${DASHBOARD_BODY[@]+"${DASHBOARD_BODY[@]}"}; do
    if [[ ${DASHBOARD_COLUMN[${entry%%:*}]:-1} == 2 ]]; then has_side=true; else has_main=true; fi
  done
  [[ $has_main == true && $has_side == true ]]
}

# dashboard_layout — fill DASHBOARD_LAYOUT / DASHBOARD_LAYOUT_WIDTH for the
# wanted mode, and REFRESH_WIDTH with each panel's content width. The pulse
# strip always spans the full width.
dashboard_layout() {
  local entry name main='' side='' all='' i
  local -a panels=()
  for entry in ${DASHBOARD_BODY[@]+"${DASHBOARD_BODY[@]}"}; do
    name="${entry%%:*}"
    all+="${all:+ }$name"
    if [[ ${DASHBOARD_COLUMN[$name]:-1} == 2 ]]; then side+="${side:+ }$name"; else main+="${main:+ }$name"; fi
  done
  DASHBOARD_LAYOUT=()
  DASHBOARD_LAYOUT_WIDTH=()
  REFRESH_WIDTH=()
  if [[ $DASHBOARD_MODE == columns ]] && dashboard_columns_possible; then
    DASHBOARD_LAYOUT=("$main" "$side")
    DASHBOARD_LAYOUT_WIDTH=($(( DASHBOARD_COLS - DASHBOARD_SIDE_WIDTH - 1 )) "$DASHBOARD_SIDE_WIDTH")
  elif [[ -n $all ]]; then
    DASHBOARD_LAYOUT=("$all")
    DASHBOARD_LAYOUT_WIDTH=("$DASHBOARD_COLS")
  fi
  for i in "${!DASHBOARD_LAYOUT[@]}"; do
    read -ra panels <<<"${DASHBOARD_LAYOUT[i]}"
    for name in "${panels[@]}"; do REFRESH_WIDTH[$name]=$(( DASHBOARD_LAYOUT_WIDTH[i] - 4 )); done
  done
  REFRESH_WIDTH[pulse]=$(( DASHBOARD_COLS - 4 ))
}

# dashboard_layout_mode — UI_REPLY: the mode the current layout was built in.
dashboard_layout_mode() {
  if (( ${#DASHBOARD_LAYOUT[@]} > 1 )); then UI_REPLY=columns; else UI_REPLY=stack; fi
}

# dashboard_budget — UI_REPLY: lines the frame (pulse + body) may take, or -1
# when nothing is trimmed. Leaves room for the status bar, the blank line under
# it and the line the cursor rests on (plus the shell prompt in single-render
# mode).
dashboard_budget() {
  UI_REPLY=-1
  if [[ $DASHBOARD_FIT_HEIGHT != true ]] || (( DASHBOARD_LINES <= 0 )); then return 0; fi
  UI_REPLY=$(( DASHBOARD_LINES - 3 ))
  if (( DASHBOARD_REFRESH_MINUTES == 0 )); then UI_REPLY=$(( UI_REPLY - 1 )); fi
}

# --- Panels ------------------------------------------------------------------
# A component's output parsed for the frame: title/badge lifted out, metrics
# dropped, body kept with its marks (UI_ROW_MARK / UI_HEAD_MARK on table lines,
# UI_OPT_MARK on optional ones, UI_EMPTY_MARK on empty features). A section is
# one table: a run of marked rows plus its header row if it has one. KEEP is
# how many rows of each section survive the fit; SQUEEZE drops the optional
# lines. A panel whose only content is empty features is COLLAPSED to a rule
# line carrying their panels.
declare -A PANEL_TITLE=() PANEL_BADGE=() PANEL_BODY=() PANEL_FIXED=() PANEL_OPT=()
declare -A PANEL_SECTIONS=() PANEL_HEADS=() PANEL_KEEP=() PANEL_SQUEEZE=() PANEL_COLLAPSED=()

# dashboard_parse_panel <name> — read the component's spool output.
dashboard_parse_panel() {
  local name="$1" line title="$1" badge='' fixed=0 opt=0 run=0 head=0 sections='' heads=''
  local empties='' collapse=true text
  local -a body=()
  while IFS= read -r line; do
    case $line in
      "$UI_PANEL_MARK"T*) title="${line#"$UI_PANEL_MARK"T}"; continue ;;
      "$UI_PANEL_MARK"B*) badge+="${badge:+ }${line#"$UI_PANEL_MARK"B}"; continue ;;
      "$UI_ROW_MARK"* | "$UI_HEAD_MARK"* | "$UI_OPT_MARK"* | "$UI_EMPTY_MARK"*) ;;
      "$UI_PANEL_MARK"*) continue ;;
    esac
    body+=("$line")
  done < <(refresh_output "$name")
  # Drop trailing blank lines so panels don't grow empty bottoms.
  while (( ${#body[@]} > 0 )) && [[ -z ${body[-1]} ]]; do unset 'body[-1]'; done

  for line in ${body[@]+"${body[@]}"}; do
    if [[ $line == "$UI_ROW_MARK"* ]]; then
      run=$(( run + 1 ))
      continue
    fi
    if (( run > 0 )); then
      sections+="${sections:+ }$run" heads+="${heads:+ }$head" run=0 head=0
    fi
    # A header with no rows under it is just a line.
    fixed=$(( fixed + head )) head=0
    case $line in
      "$UI_HEAD_MARK"*) head=1; collapse=false ;;
      "$UI_OPT_MARK"*)
        opt=$(( opt + 1 ))
        ui_strip "${line#"$UI_OPT_MARK"}"
        if [[ -n ${UI_REPLY// /} ]]; then collapse=false; fi
        ;;
      "$UI_EMPTY_MARK"*)
        fixed=$(( fixed + 1 ))
        # "<icon> Title · none" → "Title"
        ui_strip "${line#"$UI_EMPTY_MARK"}"
        text="${UI_REPLY% · none}"
        if [[ $text == *' '* ]]; then text="${text#* }"; fi
        empties+="${empties:+, }$text"
        ;;
      *)
        fixed=$(( fixed + 1 ))
        if [[ -n ${line// /} ]]; then collapse=false; fi
        ;;
    esac
  done
  if (( run > 0 )); then
    sections+="${sections:+ }$run" heads+="${heads:+ }$head"
    collapse=false
  else
    fixed=$(( fixed + head ))
  fi

  PANEL_TITLE[$name]="$title"
  PANEL_BADGE[$name]="$badge"
  PANEL_FIXED[$name]=$fixed
  PANEL_OPT[$name]=$opt
  PANEL_SECTIONS[$name]="$sections"
  PANEL_HEADS[$name]="$heads"
  PANEL_KEEP[$name]="$sections"
  PANEL_SQUEEZE[$name]=false
  PANEL_COLLAPSED[$name]=''
  if [[ $collapse == true && -n $empties ]]; then PANEL_COLLAPSED[$name]="$empties · none"; fi
  if (( ${#body[@]} > 0 )); then PANEL_BODY[$name]=$(printf '%s\n' "${body[@]}"); else PANEL_BODY[$name]=''; fi
}

# _dashboard_section_lines <keep> <rows> <has_head> — UI_REPLY: lines a table
# takes cut to keep rows. A cut adds a "+N more" line; cut to nothing, only
# that line is left (no column header).
_dashboard_section_lines() {
  if (( $1 >= $2 )); then
    UI_REPLY=$(( $2 + $3 ))
  elif (( $1 == 0 )); then
    UI_REPLY=1
  else
    UI_REPLY=$(( $1 + 1 + $3 ))
  fi
}

# dashboard_panel_base <name> — UI_REPLY: outer lines of the panel besides its
# tables: borders, fixed lines and (unless squeezed) optional ones. A
# collapsed panel is its one rule line.
dashboard_panel_base() {
  local name="$1"
  if [[ -n ${PANEL_COLLAPSED[$name]} ]]; then UI_REPLY=1; return 0; fi
  UI_REPLY=$(( PANEL_FIXED[$name] + 2 ))
  if [[ ${PANEL_SQUEEZE[$name]} != true ]]; then UI_REPLY=$(( UI_REPLY + PANEL_OPT[$name] )); fi
}

# dashboard_panel_outer <name> — UI_REPLY: outer height after the fit.
dashboard_panel_outer() {
  local name="$1" total i
  local -a rows keep heads
  dashboard_panel_base "$name"
  total=$UI_REPLY
  read -ra rows <<<"${PANEL_SECTIONS[$name]}"
  read -ra keep <<<"${PANEL_KEEP[$name]}"
  read -ra heads <<<"${PANEL_HEADS[$name]}"
  for i in "${!rows[@]}"; do
    _dashboard_section_lines "${keep[i]}" "${rows[i]}" "${heads[i]}"
    total=$(( total + UI_REPLY ))
  done
  UI_REPLY=$total
}

# dashboard_stack_height <panels...> — UI_REPLY: outer height of the stack.
dashboard_stack_height() {
  local name total=0
  for name in "$@"; do
    dashboard_panel_outer "$name"
    total=$(( total + UI_REPLY ))
  done
  UI_REPLY=$total
}

# dashboard_squeeze <true|false> <panels...> — drop (or bring back) the
# optional lines of these panels.
dashboard_squeeze() {
  local on="$1" name; shift
  for name in "$@"; do PANEL_SQUEEZE[$name]=$on; done
}

# _dashboard_fit_used — sets the caller's `used`: lines the stack takes at the
# current keeps. Reads dashboard_fit_stack's locals (bash dynamic scope).
_dashboard_fit_used() {
  local i
  used=$base
  for i in "${!sec_keep[@]}"; do
    _dashboard_section_lines "${sec_keep[i]}" "${sec_rows[i]}" "${sec_head[i]}"
    used=$(( used + UI_REPLY ))
  done
}

# dashboard_fit_stack <height> <panels...> — trim table rows until the stack
# fits height. Every table is capped at the same row count, the largest cap
# that fits, so long lists shrink first and short ones keep everything. Lines
# left over go back one row at a time, in priority (registry) order.
dashboard_fit_stack() {
  local height="$1"; shift
  local name i cap=0 total used grown cost
  local -a sec_name=() sec_rows=() sec_head=() sec_keep=() rows heads keep
  for name in "$@"; do
    read -ra rows <<<"${PANEL_SECTIONS[$name]}"
    read -ra heads <<<"${PANEL_HEADS[$name]}"
    for i in "${!rows[@]}"; do
      sec_name+=("$name") sec_rows+=("${rows[i]}") sec_head+=("${heads[i]}") sec_keep+=("${rows[i]}")
      if (( rows[i] > cap )); then cap=${rows[i]}; fi
    done
  done
  dashboard_stack_height "$@"
  total=$UI_REPLY
  if (( total <= height || ${#sec_rows[@]} == 0 )); then return 0; fi

  # Everything but the tables.
  local base=0
  for name in "$@"; do
    dashboard_panel_base "$name"
    base=$(( base + UI_REPLY ))
  done

  while (( cap > 0 )); do
    cap=$(( cap - 1 ))
    for i in "${!sec_rows[@]}"; do
      sec_keep[i]=$(( sec_rows[i] < cap ? sec_rows[i] : cap ))
    done
    _dashboard_fit_used
    if (( used <= height )); then break; fi
  done

  grown=true
  while [[ $grown == true ]]; do
    grown=false
    for i in "${!sec_keep[@]}"; do
      if (( sec_keep[i] >= sec_rows[i] )); then continue; fi
      _dashboard_section_lines "${sec_keep[i]}" "${sec_rows[i]}" "${sec_head[i]}"
      cost=$UI_REPLY
      _dashboard_section_lines $(( sec_keep[i] + 1 )) "${sec_rows[i]}" "${sec_head[i]}"
      cost=$(( UI_REPLY - cost ))
      if (( used + cost <= height )); then
        sec_keep[i]=$(( sec_keep[i] + 1 ))
        used=$(( used + cost ))
        grown=true
      fi
    done
  done

  for name in "$@"; do
    keep=()
    for i in "${!sec_name[@]}"; do
      if [[ ${sec_name[i]} == "$name" ]]; then keep+=("${sec_keep[i]}"); fi
    done
    PANEL_KEEP[$name]="${keep[*]}"
  done
}

# dashboard_panel_lines <name> — the body as it will be boxed: marks stripped,
# optional lines dropped when squeezed, each table cut to its KEEP with a
# "+N more" line in place of the rest.
dashboard_panel_lines() {
  local name="$1" line run=-1 seen=0 hidden=0 indent='' in_run=false head=''
  local -a keep
  if [[ -z ${PANEL_BODY[$name]} ]]; then return 0; fi
  read -ra keep <<<"${PANEL_KEEP[$name]}"
  while IFS= read -r line; do
    if [[ $line == "$UI_ROW_MARK"* ]]; then
      line="${line#"$UI_ROW_MARK"}"
      if [[ $in_run == false ]]; then
        in_run=true run=$(( run + 1 )) seen=0 hidden=0 indent="${line%%[! ]*}"
        if [[ -n $head ]] && (( keep[run] > 0 )); then printf '%s\n' "$head"; fi
        head=''
      fi
      seen=$(( seen + 1 ))
      if (( seen <= keep[run] )); then printf '%s\n' "$line"; else hidden=$(( hidden + 1 )); fi
      continue
    fi
    if [[ $in_run == true ]]; then _dashboard_more "$indent" "$hidden"; in_run=false; fi
    if [[ -n $head ]]; then printf '%s\n' "$head"; head=''; fi
    case $line in
      "$UI_HEAD_MARK"*) head="${line#"$UI_HEAD_MARK"}"; continue ;;
      "$UI_OPT_MARK"*)
        if [[ ${PANEL_SQUEEZE[$name]} == true ]]; then continue; fi
        line="${line#"$UI_OPT_MARK"}"
        ;;
      "$UI_EMPTY_MARK"*) line="${line#"$UI_EMPTY_MARK"}" ;;
    esac
    printf '%s\n' "$line"
  done <<<"${PANEL_BODY[$name]}"
  if [[ $in_run == true ]]; then _dashboard_more "$indent" "$hidden"; fi
  if [[ -n $head ]]; then printf '%s\n' "$head"; fi
}

# _dashboard_more <indent> <hidden> — the "+N more" line of a cut table.
_dashboard_more() {
  if (( $2 == 0 )); then return 0; fi
  printf '%s%s+%s more%s\n' "$1" "$UI_MUTED" "$2" "$UI_RESET"
}

# dashboard_box <name> <width> <height> — the panel, boxed, height lines tall;
# a collapsed panel is its rule line.
dashboard_box() {
  local name="$1" width="$2" height="$3"
  local -a body=()
  if [[ -n ${PANEL_COLLAPSED[$name]} ]]; then
    ui_panel_rule "$width" "${PANEL_TITLE[$name]}" "${PANEL_BADGE[$name]}" "${PANEL_COLLAPSED[$name]}"
    return 0
  fi
  mapfile -t body < <(dashboard_panel_lines "$name")
  ui_panel "$width" "$height" "${PANEL_TITLE[$name]}" "${PANEL_BADGE[$name]}" \
    ${body[@]+"${body[@]}"}
}

# dashboard_parse_all — parse every body panel and both pulse variants.
dashboard_parse_all() {
  local col name
  local -a panels
  for col in ${DASHBOARD_LAYOUT[@]+"${DASHBOARD_LAYOUT[@]}"}; do
    read -ra panels <<<"$col"
    for name in "${panels[@]}"; do dashboard_parse_panel "$name"; done
  done
  if [[ $DASHBOARD_PULSE == true ]]; then
    dashboard_parse_panel pulse
    dashboard_parse_panel pulse-compact
  fi
}

# dashboard_fit <budget> — make the frame fit budget lines, least valuable
# first: optional lines of a column that overflows, then the one-line pulse
# strip, then table rows. Sets DASHBOARD_PULSE_PANEL to the pulse variant to
# draw.
DASHBOARD_PULSE_PANEL=pulse
dashboard_fit() {
  local budget="$1" col pulse_h=0 avail over=false
  local -a panels
  DASHBOARD_PULSE_PANEL=pulse
  if (( budget < 0 )); then return 0; fi
  if [[ $DASHBOARD_PULSE == true ]]; then dashboard_panel_outer pulse; pulse_h=$UI_REPLY; fi
  avail=$(( budget - pulse_h ))
  for col in ${DASHBOARD_LAYOUT[@]+"${DASHBOARD_LAYOUT[@]}"}; do
    read -ra panels <<<"$col"
    dashboard_stack_height "${panels[@]}"
    if (( UI_REPLY <= avail )); then continue; fi
    dashboard_squeeze true "${panels[@]}"
    dashboard_stack_height "${panels[@]}"
    if (( UI_REPLY > avail )); then over=true; fi
  done
  if [[ $over == true && $DASHBOARD_PULSE == true ]]; then
    DASHBOARD_PULSE_PANEL=pulse-compact
    dashboard_panel_outer pulse-compact
    avail=$(( budget - UI_REPLY ))
  fi
  if [[ $over == false ]]; then return 0; fi
  for col in ${DASHBOARD_LAYOUT[@]+"${DASHBOARD_LAYOUT[@]}"}; do
    read -ra panels <<<"$col"
    dashboard_fit_stack "$avail" "${panels[@]}"
  done
}

# dashboard_want_mode — UI_REPLY: the mode the panels parsed this cycle call
# for. auto stays a full-width stack (titles get the room) as long as it fits
# without cutting a row, optional lines and the full pulse strip given up; past
# that, GitHub keeps the left column and everything else moves right.
dashboard_want_mode() {
  local name h=0 col
  local -a panels=()
  UI_REPLY=stack
  case $DASHBOARD_COLUMNS in
    always) UI_REPLY=columns; return 0 ;;
    auto) ;;
    *) return 0 ;;
  esac
  if ! dashboard_columns_possible; then return 0; fi
  dashboard_budget
  if (( UI_REPLY < 0 )); then UI_REPLY=stack; return 0; fi
  local budget=$UI_REPLY
  for col in ${DASHBOARD_LAYOUT[@]+"${DASHBOARD_LAYOUT[@]}"}; do
    read -ra panels <<<"$col"
    dashboard_squeeze true "${panels[@]}"
    dashboard_stack_height "${panels[@]}"
    h=$(( h + UI_REPLY ))
    dashboard_squeeze false "${panels[@]}"
  done
  if [[ $DASHBOARD_PULSE == true ]]; then
    dashboard_panel_outer pulse-compact
    h=$(( h + UI_REPLY ))
  fi
  if (( h <= budget )); then UI_REPLY=stack; else UI_REPLY=columns; fi
}

# dashboard_build_frame — the whole body: pulse on top, then the layout's
# columns side by side, fitted to the terminal height. In two columns, the
# last boxed panel of the shorter one stretches so both end on the same line.
dashboard_build_frame() {
  local name i j col_h tallest=0 outer last width blank
  local -a panels=() lines=() column=() col_text=()

  dashboard_parse_all
  dashboard_budget
  dashboard_fit "$UI_REPLY"

  if [[ $DASHBOARD_PULSE == true ]]; then
    dashboard_panel_outer "$DASHBOARD_PULSE_PANEL"
    dashboard_box "$DASHBOARD_PULSE_PANEL" "$DASHBOARD_COLS" "$UI_REPLY"
  fi
  if (( ${#DASHBOARD_LAYOUT[@]} == 0 )); then return 0; fi

  if (( ${#DASHBOARD_LAYOUT[@]} == 1 )); then
    read -ra panels <<<"${DASHBOARD_LAYOUT[0]}"
    for name in "${panels[@]}"; do
      dashboard_panel_outer "$name"
      dashboard_box "$name" "$DASHBOARD_COLS" "$UI_REPLY"
    done
    return 0
  fi

  for i in "${!DASHBOARD_LAYOUT[@]}"; do
    read -ra panels <<<"${DASHBOARD_LAYOUT[i]}"
    dashboard_stack_height "${panels[@]}"
    if (( UI_REPLY > tallest )); then tallest=$UI_REPLY; fi
  done

  for i in "${!DASHBOARD_LAYOUT[@]}"; do
    read -ra panels <<<"${DASHBOARD_LAYOUT[i]}"
    width=${DASHBOARD_LAYOUT_WIDTH[i]}
    dashboard_stack_height "${panels[@]}"
    col_h=$UI_REPLY
    last=-1
    for j in "${!panels[@]}"; do
      if [[ -z ${PANEL_COLLAPSED[${panels[j]}]} ]]; then last=$j; fi
    done
    column=()
    for j in "${!panels[@]}"; do
      dashboard_panel_outer "${panels[j]}"
      outer=$UI_REPLY
      if (( j == last )); then outer=$(( outer + tallest - col_h )); fi
      mapfile -t lines < <(dashboard_box "${panels[j]}" "$width" "$outer")
      column+=("${lines[@]}")
    done
    col_text+=("$(printf '%s\n' "${column[@]}")")
  done

  # A column of nothing but rule lines can't stretch: pad it with blanks.
  local -a grid=()
  for i in "${!col_text[@]}"; do
    mapfile -t column <<<"${col_text[i]}"
    printf -v blank '%*s' "${DASHBOARD_LAYOUT_WIDTH[i]}" ''
    for (( j = 0; j < tallest; j++ )); do
      if (( i > 0 )); then grid[j]+=' '; fi
      grid[j]+="${column[j]:-$blank}"
    done
  done
  printf '%s\n' "${grid[@]}"
}

# --- Status bar --------------------------------------------------------------

# dashboard_failure_segment — nothing when the last cycle was clean, otherwise
# names the sources that failed and points at the log.
dashboard_failure_segment() {
  local failed=${#DASHBOARD_FAILED[@]} names='' name
  if (( failed == 0 )); then return 0; fi
  for name in "${DASHBOARD_FAILED[@]}"; do
    if [[ -n $names ]]; then names+=', '; fi
    names+="$name"
  done
  if (( failed >= DASHBOARD_TOTAL )); then
    printf '%s %s' \
      "$(ui_paint "$UI_KO" "$UI_ICON_KO")" \
      "$(ui_paint "$UI_KO" "all ${failed} sources failed")"
  else
    printf '%s %s' \
      "$(ui_paint "$UI_WARN" "$UI_ICON_WARN")" \
      "$(ui_paint "$UI_WARN" "${names} failed")"
  fi
}

# dashboard_status_line [<spinner> <done> <total>] — the top line, no trailing
# newline. Passing a spinner frame renders it as "refresh in flight".
dashboard_status_line() {
  local spinner="${1:-}" done_n="${2:-0}" total="${3:-0}"
  local segments=() segment line='' sep

  if [[ -n $spinner ]]; then
    segments+=("$(ui_paint "$UI_INFO" "${spinner} Refreshing ${done_n}/${total} sources")")
  fi
  segments+=("$(ui_paint "$UI_DIM$UI_MUTED" "Updated ${DASHBOARD_UPDATED_AT:-—}")")
  if (( DASHBOARD_REFRESH_MINUTES == 0 )); then
    segments+=("$(ui_paint "$UI_DIM$UI_MUTED" 'single render')")
  else
    segments+=("$(ui_paint "$UI_DIM$UI_MUTED" "refresh every ${DASHBOARD_REFRESH_MINUTES}m")")
    if [[ $DASHBOARD_KEYS == true && -z $spinner ]]; then
      segments+=("$(ui_paint "$UI_DIM$UI_MUTED" 'r refresh now')")
    fi
  fi
  segment=$(dashboard_failure_segment)
  if [[ -n $segment ]]; then segments+=("$segment"); fi
  if [[ -n $DASHBOARD_VERSION ]]; then segments+=("$DASHBOARD_VERSION"); fi

  sep=" $(ui_paint "$UI_MUTED" '·') "
  for segment in "${segments[@]}"; do
    if [[ -n $line ]]; then line+="$sep"; fi
    line+="$segment"
  done
  printf '%s' "$line"
}

# --- Painting ----------------------------------------------------------------

# The status bar sits on line 1 of the frame while looping; in single-render
# mode it is just the line we are standing on.
dashboard_status_seek() {
  if (( DASHBOARD_REFRESH_MINUTES == 0 )); then
    printf '\r'
  else
    ui_cursor_home
  fi
}

# dashboard_paint_status <spinner> <done> <total> — rewrite the status bar in
# place. Cheap enough to animate, and it never touches the body below.
dashboard_paint_status() {
  if [[ ! -t 1 ]]; then return 0; fi
  dashboard_status_seek
  ui_line_erase
  printf '%s' "$(dashboard_status_line "$@")"
}

# dashboard_paint — repaint status bar + body from frame state.
dashboard_paint() {
  ui_screen_reset
  ui_line_erase
  printf '%s\n\n%s\n' "$(dashboard_status_line)" "$DASHBOARD_FRAME"
}

# --- Refresh cycle -----------------------------------------------------------

dashboard_spawn_refresh() {
  local entries=()
  dashboard_measure
  dashboard_layout
  if (( ${#DASHBOARD_BODY[@]}   > 0 )); then entries+=("${DASHBOARD_BODY[@]}");   fi
  if (( ${#DASHBOARD_STATUS[@]} > 0 )); then entries+=("${DASHBOARD_STATUS[@]}"); fi
  refresh_start ${entries[@]+"${entries[@]}"}
}

# Block until every component has reported (or the cycle blows its deadline),
# animating the spinner while we wait.
dashboard_await_refresh() {
  local total frames i=0
  total=$(refresh_total)
  frames=${#UI_SPINNER[@]}
  while ! refresh_done; do
    if refresh_expired "$DASHBOARD_REFRESH_TIMEOUT_SECONDS"; then
      refresh_abandon "$DASHBOARD_REFRESH_TIMEOUT_SECONDS"
      break
    fi
    dashboard_paint_status "${UI_SPINNER[i % frames]}" "$(refresh_completed)" "$total"
    i=$(( i + 1 ))
    sleep 0.1
  done
}

# Pull the finished cycle into frame state. Nothing on screen changes until the
# next paint, which is what makes the swap atomic.
dashboard_collect() {
  local entry name out failed=()
  if [[ $DASHBOARD_PULSE == true ]]; then dashboard_render_pulse; fi
  DASHBOARD_FRAME="$(dashboard_build_frame)"
  DASHBOARD_VERSION=''
  for entry in ${DASHBOARD_STATUS[@]+"${DASHBOARD_STATUS[@]}"}; do
    out=$(refresh_output "${entry%%:*}")
    if [[ -n $out ]]; then DASHBOARD_VERSION+="$out"; fi
  done
  DASHBOARD_UPDATED_AT=$(date +%H:%M:%S)
  while IFS= read -r name; do failed+=("$name"); done < <(refresh_failed)
  DASHBOARD_FAILED=(${failed[@]+"${failed[@]}"})
  DASHBOARD_TOTAL=$(refresh_total)
  refresh_log_stderr
}

# dashboard_render_pulse — gather every body component's ui_metric lines into
# PULSE_METRICS, then render the pulse strip into the cycle's spool so it is
# laid out like any other panel.
dashboard_render_pulse() {
  local entry line key
  PULSE_METRICS=()
  for entry in ${DASHBOARD_BODY[@]+"${DASHBOARD_BODY[@]}"}; do
    while IFS= read -r line; do
      if [[ $line != "$UI_PANEL_MARK"M*=* ]]; then continue; fi
      line="${line#"$UI_PANEL_MARK"M}"
      key="${line%%=*}"
      # shellcheck disable=SC2034 # read by components/pulse
      PULSE_METRICS[$key]="${line#*=}"
    done < <(refresh_output "${entry%%:*}")
  done
  if ! UI_WIDTH="${REFRESH_WIDTH[pulse]}" pulse_render >"$(refresh_cycle_dir)/pulse.out"; then
    log_error "pulse" "render failed"
  fi
  # The one-line variant, drawn instead when the frame is short on height.
  if ! UI_WIDTH="${REFRESH_WIDTH[pulse]}" PULSE_COMPACT=true pulse_render \
    >"$(refresh_cycle_dir)/pulse-compact.out"; then
    log_error "pulse" "compact render failed"
  fi
}

# dashboard_relayout — after a cycle's workers are in: true when the panels
# they produced call for the other layout (DASHBOARD_MODE is switched). Panel
# widths are set before the fetch, so the cycle has to run again at the new
# ones; that only happens when the data crosses the line, not every cycle.
dashboard_relayout() {
  if [[ $DASHBOARD_COLUMNS != auto ]]; then return 1; fi
  if [[ $DASHBOARD_PULSE == true ]]; then dashboard_render_pulse; fi
  dashboard_parse_all
  dashboard_want_mode
  local want=$UI_REPLY
  dashboard_layout_mode
  if [[ $want == "$UI_REPLY" ]]; then return 1; fi
  DASHBOARD_MODE=$want
}

# dashboard_cycle — one refresh: fetch everything, again at the new widths if
# the layout flips, then pull it into frame state.
dashboard_cycle() {
  dashboard_spawn_refresh
  dashboard_await_refresh
  if dashboard_relayout; then
    dashboard_spawn_refresh
    dashboard_await_refresh
  fi
  dashboard_collect
}

# --- Loop --------------------------------------------------------------------

# dashboard_keys_init — on a tty, turn keyboard echo off (keys typed mid-refresh
# would otherwise smear over the frame) and enable the `r` refresh key.
dashboard_keys_init() {
  if [[ ! -t 0 || ! -t 1 ]]; then return 0; fi
  DASHBOARD_STTY=$(stty -g) || return 0
  stty -echo
  DASHBOARD_KEYS=true
}

dashboard_keys_restore() {
  if [[ -n $DASHBOARD_STTY ]]; then stty "$DASHBOARD_STTY" 2>/dev/null || true; fi
  DASHBOARD_STTY=''
}

# Sleep the refresh interval, returning early on `r` or a resize.
#
# On a tty it polls stdin one second at a time with `read -t`, so a keypress is
# picked up instantly and a resize within a second. Keys pressed during the
# refresh are dropped first so a stray `r` doesn't trigger a second cycle.
#
# Off a tty the sleep is backgrounded and waited on rather than run in the
# foreground: bash defers traps until a foreground child exits, so a plain
# `sleep 300` would sit on a SIGTERM for up to five minutes.
dashboard_sleep() {
  local deadline=$(( SECONDS + $1 )) key=''
  DASHBOARD_WAKE=false
  if [[ $DASHBOARD_KEYS == true ]]; then
    while read -rsn1 -t 0.01 key; do :; done
    while [[ $DASHBOARD_WAKE == false ]] && (( SECONDS < deadline )); do
      if read -rsn1 -t 1 key && [[ $key == [rR] ]]; then return 0; fi
    done
    return 0
  fi
  sleep "$1" &
  DASHBOARD_SLEEP_PID=$!
  wait "$DASHBOARD_SLEEP_PID" 2>/dev/null || true
  DASHBOARD_SLEEP_PID=''
}

# On resize, cut the sleep short so the next cycle re-lays out at the new
# width. Mid-refresh resizes are picked up by the cycle after.
dashboard_on_winch() {
  DASHBOARD_WAKE=true
  if [[ -n $DASHBOARD_SLEEP_PID ]]; then kill "$DASHBOARD_SLEEP_PID" 2>/dev/null || true; fi
}

dashboard_shutdown() {
  if [[ $DASHBOARD_SHUTDOWN == true ]]; then return 0; fi
  DASHBOARD_SHUTDOWN=true
  if [[ -n $DASHBOARD_SLEEP_PID ]]; then kill "$DASHBOARD_SLEEP_PID" 2>/dev/null || true; fi
  refresh_cleanup
  # Repaint the settled frame so the shell prompt lands below the dashboard
  # rather than on top of the status bar we were animating.
  if [[ -t 1 ]] && (( DASHBOARD_REFRESH_MINUTES > 0 )); then dashboard_paint; fi
  dashboard_keys_restore
  ui_cursor_show
}

dashboard_loop() {
  dashboard_register_components

  if (( DASHBOARD_REFRESH_MINUTES == 0 )); then
    ui_cursor_hide
    dashboard_cycle
    ui_line_erase
    printf '%s\n\n%s\n' "$(dashboard_status_line)" "$DASHBOARD_FRAME"
    return
  fi

  ui_cursor_hide
  dashboard_keys_init
  DASHBOARD_FRAME="  $(ui_paint "$UI_MUTED" 'Fetching…')"
  dashboard_paint
  while true; do
    dashboard_cycle
    dashboard_paint
    dashboard_sleep "$(( DASHBOARD_REFRESH_MINUTES * 60 ))"
  done
}

trap 'dashboard_shutdown; exit 130' INT TERM
trap dashboard_shutdown EXIT
trap dashboard_on_winch WINCH

requirements_check
dashboard_loop
