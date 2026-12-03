#!/usr/bin/env bash
# requirements.sh — validate runtime deps and env at startup.

requirements_check() {
  # cmd:formula — gdate ships in coreutils; jira lives in a tap. lsof and ps
  # (ssh tunnels) ship with macOS, so they aren't listed.
  # Demo mode skips real CLIs/tokens; only gdate + jq are needed for mock payloads.
  local required
  if config_enabled DASHBOARD_DEMO; then
    required=(
      gdate:coreutils
      jq:jq
    )
  else
    required=(
      brew:brew
      gdate:coreutils
      gh:gh
      git:git
      jira:ankitpokhrel/jira-cli/jira-cli
      jq:jq
    )
  fi
  local missing_formulae=() entry cmd formula

  for entry in "${required[@]}"; do
    cmd="${entry%%:*}"
    formula="${entry#*:}"
    command -v "$cmd" >/dev/null 2>&1 || missing_formulae+=("$formula")
  done

  if (( ${#missing_formulae[@]} > 0 )); then
    printf '%s Missing dependencies\n' "$(ui_paint "$UI_KO" "$UI_ICON_KO")" >&2
    printf '%s Install with: %s\n' "$(ui_paint "$UI_MUTED" "·")" "$(ui_paint "$UI_INFO" "brew install ${missing_formulae[*]}")" >&2
    return 1
  fi

  config_enabled DASHBOARD_DEMO && return 0

  if [[ -z "${GH_TOKEN:-}" ]]; then
    printf '%s GH_TOKEN env var not set\n' "$(ui_paint "$UI_KO" "$UI_ICON_KO")" >&2
    return 1
  fi

  # The "My issues" Status column reads Projects v2 fields. Classic PATs list
  # their scopes in X-OAuth-Scopes; fine-grained tokens don't, so skip those.
  if config_enabled COMPONENT_GITHUB && config_enabled FEATURE_GITHUB_ISSUES_ASSIGNED; then
    local scopes
    scopes=$(gh api -i user 2>/dev/null | sed -n 's/^[Xx]-[Oo][Aa]uth-[Ss]copes: *//p' | tr -d '\r') || scopes=''
    if [[ -n $scopes && ! ", $scopes," =~ ,\ (read:)?project, ]]; then
      printf '%s GH_TOKEN lacks the read:project scope (needed for issue Status)\n' "$(ui_paint "$UI_KO" "$UI_ICON_KO")" >&2
      printf '%s Add it at: %s\n' "$(ui_paint "$UI_MUTED" "·")" "$(ui_paint "$UI_INFO" "https://github.com/settings/tokens")" >&2
      return 1
    fi
  fi

  if [[ -z "${JIRA_API_TOKEN:-}" ]]; then
    printf '%s JIRA_API_TOKEN env var not set\n' "$(ui_paint "$UI_KO" "$UI_ICON_KO")" >&2
    return 1
  fi

  if [[ -z "${JIRA_HOST:-}" ]]; then
    printf '%s JIRA_HOST env var not set\n' "$(ui_paint "$UI_KO" "$UI_ICON_KO")" >&2
    return 1
  fi
}
