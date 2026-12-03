#!/usr/bin/env bash
# components/ssh/ssh.sh — ssh component orchestrator. Sources its features and
# exposes a single render function the dashboard calls.
#
# Returns non-zero if any enabled feature failed, so the dashboard status bar
# can flag the source. Features still render their own error line.

SSH_COMPONENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source-path=SCRIPTDIR source=tunnels.sh
source "${SSH_COMPONENT_DIR}/tunnels.sh"

ssh_render() {
  local rc=0
  ui_panel_title "$UI_ICON_SSH" "SSH"
  if config_enabled FEATURE_SSH_TUNNELS; then
    ssh_tunnels_check || rc=1
  fi
  return "$rc"
}
