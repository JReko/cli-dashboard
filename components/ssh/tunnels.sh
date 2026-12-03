#!/usr/bin/env bash
# components/ssh/tunnels.sh — SSH tunnels listening on this machine right now.
#
# lsof finds the TCP ports `ssh` processes listen on; ps gives each process's
# uptime and command line, which is parsed for the -L / -D spec matching the
# port. Forwards declared in ~/.ssh/config (LocalForward) aren't on the
# command line, so their target shows as "ssh config". Remote forwards (-R)
# listen on the far side and don't show.
#
# Columns: local port (yellow when bound beyond loopback), target, the host
# ssh connects to, uptime. Sorted by local port.

ssh_tunnels_check() {
  local listeners procs pids
  if config_enabled DASHBOARD_DEMO; then
    listeners=$(demo_ssh_tunnels_payload)
    procs=$(demo_ssh_tunnels_ps_payload)
  else
    if ! _ssh_tunnels_listeners; then
      ui_feature_error "Tunnels"
      return 1  # error line already rendered; the orchestrator collects the failure
    fi
    listeners=$UI_REPLY
    pids=$(sed -n 's/^p//p' <<<"$listeners" | paste -sd, -)
    procs=''
    # ps exits 1 when a pid is gone (tunnel closed since lsof ran) but still
    # prints the others; a missing pid just drops its rows below.
    if [[ -n $pids ]]; then procs=$(ps -o pid=,etime=,command= -p "$pids" 2>/dev/null) || true; fi
  fi

  local -a rows=()
  mapfile -t rows < <(_ssh_tunnels_rows "$listeners" "$procs" | sort -t$'\t' -k1,1n)

  ui_feature_header "$UI_ICON_PLUG" "Tunnels" "${#rows[@]}"
  if (( ${#rows[@]} == 0 )); then return 0; fi

  local port bind target via secs local_color target_color
  printf '%s\n' "${rows[@]}" | while IFS=$'\t' read -r port bind target via secs; do
    local_color="$UI_TEXT"
    case $bind in
      127.0.0.1|'[::1]'|localhost) bind='' ;;
      *) local_color="$UI_WARN" ;;  # reachable from the network
    esac
    target_color="$UI_TEXT"
    case $target in
      'SOCKS proxy') target_color="$UI_INFO" ;;
      'ssh config')  target_color="$UI_MUTED" ;;
    esac
    ui_age_label "$secs"
    printf '%s\t%s\t%s\t%s\t%s\n' \
      "$(ui_cell "$local_color" "${bind:+$bind}:$port")" \
      "$(ui_cell "$UI_MUTED" "$UI_ICON_ARROW")" \
      "$(ui_cell "$target_color" "$target")" \
      "$(ui_cell "$UI_SUBTLE" "$via")" \
      "$(ui_cell "$UI_MUTED" "$UI_REPLY")"
  done | ui_table 2 "$UI_WIDTH" 'Local:r' '' 'Target:flex' 'Via:shrink' 'Up:r'
}

# _ssh_tunnels_listeners — UI_REPLY: `lsof -F pn` output for TCP ports `ssh`
# processes listen on. lsof exits 1 both on errors and when nothing matched;
# only stderr tells them apart.
_ssh_tunnels_listeners() {
  local err_file err out
  err_file=$(mktemp)
  if out=$(lsof -nP -a -c '/^ssh$/' -iTCP -sTCP:LISTEN -Fpn 2>"$err_file"); then
    rm -f "$err_file"
    UI_REPLY=$out
    return 0
  fi
  err=$(<"$err_file"); rm -f "$err_file"
  if [[ -z $out && -z $err ]]; then
    UI_REPLY=''
    return 0
  fi
  log_error "ssh/tunnels" "${err:-$out}"
  return 1
}

# _ssh_tunnels_rows <lsof -F pn output> <ps output> — one TSV row per listening
# port: port, bind address, target, ssh destination, uptime in seconds. A port
# listening on both IPv4 and IPv6 is one row (loopback/first bind wins).
_ssh_tunnels_rows() {
  local listeners="$1" procs="$2" line pid='' addr port bind key
  local -A bind_of=() etime_of=() cmd_of=()
  local -a keys=()

  while IFS= read -r line; do
    case $line in
      p*) pid=${line#p} ;;
      n*)
        addr=${line#n}
        port=${addr##*:}
        bind=${addr%:*}
        key="$pid:$port"
        if [[ -z ${bind_of[$key]+set} ]]; then
          keys+=("$key")
          bind_of[$key]=$bind
        elif [[ $bind == 127.0.0.1 ]]; then
          bind_of[$key]=$bind
        fi
        ;;
    esac
  done <<<"$listeners"

  local etime cmd
  while read -r pid etime cmd; do
    if [[ -z $pid ]]; then continue; fi
    etime_of[$pid]=$etime
    cmd_of[$pid]=$cmd
  done <<<"$procs"

  for key in ${keys[@]+"${keys[@]}"}; do
    pid=${key%%:*}
    port=${key#*:}
    if [[ -z ${cmd_of[$pid]+set} ]]; then continue; fi
    _ssh_tunnels_parse "${cmd_of[$pid]}" "$port"
    _ssh_tunnels_etime_secs "${etime_of[$pid]}"
    printf '%s\t%s\t%s\t%s\t%s\n' "$port" "${bind_of[$key]}" "$SSH_TUNNEL_TARGET" "$SSH_TUNNEL_DEST" "$UI_REPLY"
  done
}

# Options of ssh(1) that take an argument, attached (-L5432:…) or as the next
# word. Everything else is a flag and may be grouped (-fNL 5432:…).
SSH_ARG_OPTS='BbcDEeFIiJLlmOoPpQRSWw'

# _ssh_tunnels_parse <command line> <local port> — sets SSH_TUNNEL_DEST (the
# host ssh connects to) and SSH_TUNNEL_TARGET (what the port forwards to:
# "host:port", "SOCKS proxy", or "ssh config" when no flag on the command
# line opens that port).
_ssh_tunnels_parse() {
  local port="$2" word opt val i
  local -a words
  read -ra words <<<"$1"
  SSH_TUNNEL_DEST='?'
  SSH_TUNNEL_TARGET='ssh config'

  for (( i = 1; i < ${#words[@]}; i++ )); do
    word=${words[i]}
    # ssh takes options after the destination too (`ssh host -L …`), so keep
    # scanning; the first non-option word is the destination.
    if [[ $word != -?* ]]; then
      if [[ $SSH_TUNNEL_DEST == '?' ]]; then SSH_TUNNEL_DEST=$word; fi
      continue
    fi
    word=${word#-}
    while [[ -n $word ]]; do
      opt=${word:0:1}
      word=${word:1}
      if [[ $SSH_ARG_OPTS != *"$opt"* ]]; then continue; fi
      val=$word
      if [[ -z $val ]]; then i=$(( i + 1 )); val=${words[i]:-}; fi
      _ssh_tunnels_match "$opt" "$val" "$port"
      break
    done
  done
  # user@host: the user adds nothing here.
  SSH_TUNNEL_DEST=${SSH_TUNNEL_DEST#*@}
}

# _ssh_tunnels_match <opt> <spec> <port> — set SSH_TUNNEL_TARGET when spec
# opens port. -L [bind:]port:host:hostport, -D [bind:]port.
_ssh_tunnels_match() {
  local opt="$1" spec="$2" port="$3"
  case $opt in
    L)
      if [[ $spec =~ ^(.*:)?([0-9]+):(\[[^]]*\]|[^:]+):([0-9]+)$ ]] && [[ ${BASH_REMATCH[2]} == "$port" ]]; then
        SSH_TUNNEL_TARGET="${BASH_REMATCH[3]}:${BASH_REMATCH[4]}"
      fi
      ;;
    D)
      if [[ $spec =~ ^(.*:)?([0-9]+)$ ]] && [[ ${BASH_REMATCH[2]} == "$port" ]]; then
        SSH_TUNNEL_TARGET='SOCKS proxy'
      fi
      ;;
  esac
}

# _ssh_tunnels_etime_secs <[[dd-]hh:]mm:ss> — UI_REPLY: ps etime in seconds.
_ssh_tunnels_etime_secs() {
  local etime="$1" days=0 h=0 m=0 s=0
  if [[ $etime == *-* ]]; then days=${etime%%-*}; etime=${etime#*-}; fi
  IFS=: read -r h m s <<<"$etime"
  if [[ -z $s ]]; then s=$m m=$h h=0; fi
  UI_REPLY=$(( 10#$days * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#${s:-0} ))
}
