# cli-dashboard

Personal CLI dashboard. Bash. macOS + brew only. Refreshes itself.

![Dashboard screenshot](docs/screenshot.png)

## Install

```bash
brew install coreutils gh git jq ankitpokhrel/jira-cli/jira-cli
```

`requirements.sh` prints the exact command if anything is missing.

## Env vars

```bash
export GH_TOKEN="<github token>"   # classic PAT: repo, read:project
export JIRA_API_TOKEN="<atlassian api token>"
export JIRA_HOST="https://<your-org>.atlassian.net"
jira init   # one-time, writes ~/.config/.jira/.config.yml
```

## Run

Check out the latest release tag to make full use of the new version available feature — sitting on the tag keeps the in-dashboard version indicator discreet (running on `master` past a tag flags as outdated).

```bash
git clone https://github.com/JReko/cli-dashboard.git
cd cli-dashboard
git checkout "$(git tag --sort=-v:refname | head -n 1)"
./dashboard.sh
```

Upgrade: `git fetch --tags && git checkout "$(git tag --sort=-v:refname | head -n 1)"`.


## Configure

Defaults live in `config.sh`. For personal tweaks, create `config.local.sh`
next to it — it's gitignored and sourced last, so anything you set there
overrides the defaults without dirtying `git status`.

```bash
# config.local.sh
DASHBOARD_REFRESH_MINUTES=1
COMPONENT_JIRA=false
```

Toggles:

- `DASHBOARD_REFRESH_MINUTES` — refresh interval (`0` = render once, exit)
- `DASHBOARD_REFRESH_TIMEOUT_SECONDS` — per-cycle deadline for a component
  (`0` = no deadline)
- `DASHBOARD_DEMO=true|false` — render mock payloads instead of hitting APIs
- `COMPONENT_<NAME>=true|false` — enable/disable a component
- `FEATURE_<COMPONENT>_<NAME>=true|false` — enable/disable a single feature
- `DASHBOARD_FIT_HEIGHT=true|false` — squeeze the frame into the terminal
  height: drop optional lines (gaps between GitHub sections, Jira bar and
  legend, Homebrew spacer), fold Pulse to one line, then trim table rows,
  hidden rows shown as `+N more` (default `true`)
- `DASHBOARD_COLUMNS=auto|always|never` — GitHub left, Jira/SSH/Homebrew right.
  `auto` stays stacked while everything fits without cutting a row, switches to
  columns when it doesn't (default `auto`)
- `DASHBOARD_SIDE_WIDTH` — right column width in columns mode (default `64`)
- `DASHBOARD_MAIN_MIN_WIDTH` — narrowest left column worth splitting for; below
  it, stay stacked (default `110`)
- `GITHUB_ISSUES_REPO` — `owner/repo` the GitHub "My issues" table is scoped to,
  e.g. your team's issue tracker (default empty = every repo). Private repo
  names belong in `config.local.sh`
- `BREW_COMPACT=true|false` — Homebrew as one inline line per feature instead of
  the version table (default `true`)
- `PULSE_HISTORY_FILE` — where the review-queue trend is kept (default
  `~/Library/Caches/cli-dashboard/review_history`)

Honors `NO_COLOR=1` and `UI_NO_NERDFONT=1`.

## Look

Each component is a rounded panel, title set in the border, status badge on
the right (e.g. `✔ @octocat`). Order is by urgency: the Pulse strip, GitHub
(review requests, then my issues, then my PRs), Jira, SSH, Homebrew last.

- **Fits one window.** Pulse on top. Below it, panels stack full width
  (GitHub → Jira → SSH → Homebrew) so titles and summaries get the room; when
  the stack can't fit without cutting rows and the terminal is wide enough,
  GitHub moves to a left column and Jira/SSH/Homebrew to a right one
  (`DASHBOARD_COLUMNS`). The shorter column's last panel stretches to line the
  bottoms up. Size is read from the tty (`stty size`), so it's right even inside
  the refresh loop. Long titles truncate with `…`. Resizing (`SIGWINCH`)
  re-renders at the new size; a layout switch re-renders the cycle once at the
  new widths.
- **Height-aware.** With `DASHBOARD_FIT_HEIGHT`, optional lines go first, then
  Pulse folds to one line, then tables are trimmed to a shared row cap so
  nothing scrolls off; leftover lines go back in priority order (GitHub first).
  Hidden rows show as `+N more`, even when a table is cut to zero rows.
- **Quiet by default.** Healthy state is muted; only problems get color
  (failing CI, conflicts, changes requested). Ages go yellow → red as they
  get stale.
- **Empty sections collapse** to one muted `Title · none` line. A panel whose
  features are all empty collapses to a one-line rule:
  `╶─ SSH · Tunnels · none ──╴`.
- **Words over icons.** PR tables have one `State` column in plain words
  (`CI failing`, `conflict`, `ready to merge`, `1/3 approved`, `draft`);
  healthy rows leave it blank. Pulse bars run green → yellow → red as they
  fill (btop-style).

## Pulse

A full-width strip on top that sums up the rest:

| Meter               | Value                 | Bar full at | Caption              |
| ------------------- | --------------------- | ----------- | -------------------- |
| PRs to review       | review requests       | 8           | age of the oldest    |
| My PRs blocked      | blocked PRs           | all open    | of N open · N ready  |
| In progress         | Jira + agent issues   | 4           | stale (> 7d) count   |
| Brew outdated       | formulae + casks      | 20          | major-bump count     |

In progress counts Jira in-progress tickets plus my GitHub issues labelled
`ai-in-progress`.

Meters sit in one row; too narrow for that, they become a list. Short on
height, Pulse folds to one line (`PULSE_COMPACT`): label, value, a short bar,
caption if it fits, no trend. Right of
the meters, when there's room (dropped otherwise): the review queue over 14 days as a
sparkline, today highlighted, once at least 3 days are recorded (hidden
before that). Each refresh overwrites today's line in
`PULSE_HISTORY_FILE`; days the dashboard didn't run show empty. Demo mode
uses a fixed series and writes nothing.

Pulse fetches nothing. Features publish numbers with `ui_metric <key> <value>`
(a marker line the dashboard strips from the panel); once every worker is in,
the dashboard gathers them into `PULSE_METRICS` and renders the strip. A meter
whose source is off or failed is dropped, not shown as zero. Toggles:
`COMPONENT_PULSE`, `FEATURE_PULSE_METERS`, `FEATURE_PULSE_TREND`.

## Refresh

Refreshes run in the background. Every component is fetched and rendered in its
own subprocess, in parallel, while the frame already on screen stays put — so a
refresh never blanks the dashboard and never leaves it half-updated. Only the
status bar moves while a cycle is in flight:

```text
⠹ Refreshing 2/4 sources · Updated 09:12:04 · refresh every 5m · v1.2.0
```

When every component has reported, the whole frame is swapped in one repaint.

Press `r` between refreshes to refresh now instead of waiting out the interval
(the status bar shows `r refresh now`). Keys pressed while a cycle is in flight
are ignored. Only when running in a terminal; keyboard echo is off while the
dashboard runs and restored on exit.

Failures are named in the status bar; the offending section keeps its own error
line, and the full output goes to `~/Library/Logs/cli-dashboard/dashboard.log`.

```text
Updated 09:17:04 · refresh every 5m · ⚠ jira failed          # some sources
Updated 09:17:04 · refresh every 5m · ✗ all 4 sources failed  # every source
```

A component that hasn't reported within `DASHBOARD_REFRESH_TIMEOUT_SECONDS` is
killed and counted as failed, so one wedged CLI can't freeze the dashboard.

## Version indicator

The status bar appends the running version (from `git describe --tags`) and
compares it to the latest GitHub release. On the latest tag it stays discreet;
when behind it shows `⚠ <current> → <latest>`. Toggle with
`COMPONENT_VERSION` / `FEATURE_VERSION_UPDATE_CHECK`.

## Columns

GitHub tables share one grid (`ui_table_group`): each leads with
`State · Age · Repo · #`, those columns take the widest width across the three
tables, and every Title starts at the same column. Tables drop the most common
repo owner (`acme/widget` → `widget`); other owners stay visible. When a title
doesn't fit, Repo (and Author) are truncated first, down to 14 chars, before
the title gives up any width.

### Awaiting my review

Oldest first. Age: yellow > 1d, red > 3d.

| Column | Meaning |
| ------ | ------- |
| State  | red `CI failing` · red `conflict` · cyan `CI running` · blank when healthy |

Publishes `review_count`, `review_oldest_secs`.

### My issues

Open issues assigned to me, in `GITHUB_ISSUES_REPO` (every repo when unset).
Sorted by what needs me: `ai-problem-detected` → `blocked` → untriaged →
`ai-ready` → `ai-in-progress`; recently updated first within a group. Age is
since last update: yellow > 7d, red > 14d. Columns: State, Age, Repo, Issue,
then Status and Type, then Title.

- **Status**: the issue's project board column (Projects v2 `Status` field —
  `Todo`, `In progress`, `In review`…); cyan in progress, blue in review, muted
  todo/backlog. Hidden when no issue is on a board. Needs `read:project` on
  `GH_TOKEN` (checked at startup).
- **State**: red `needs me` (`ai-problem-detected`) · red `blocked` · green
  `ai-ready` · cyan `agent working` (`ai-in-progress`) · blank when untriaged.
- **Type**: `bug` (yellow) · `enhancement` · `task` · `investigation`; hidden
  when no issue has one.

Publishes `issues_wip`, `issues_wip_stale`.

### My PRs

Sorted by what needs me: blocked (changes requested / failing CI / conflict)
→ ready to merge → waiting → drafts. Newest first within a group. Age: yellow
> 3d, red > 7d. Drafts are fully dimmed.

| Group    | State |
| -------- | ----- |
| blocked  | red `changes requested` · `CI failing` · `conflict` |
| ready    | green `ready to merge` |
| waiting  | cyan `CI running`, else `1/3 approved` · `awaiting review` · yellow `no reviewers` |
| draft    | muted `draft` |

State shows the most important reason; more are counted (`CI failing +1`).

Publishes `mine_total`, `mine_blocked`, `mine_ready`.

Ready/blocked use `reviewDecision` when branch protection requires reviews,
otherwise approvals and pending review requests.

### Jira assigned issues

In progress first, then to-do, then the rest. Keys are clickable (OSC 8). A
stacked bar above the table splits the tickets by status, with a legend.
Publishes `wip_count`, `wip_stale`.

`jira issue list --raw` returns status names only, no status category, so a
second query (`statusCategory = "In Progress"`, keys only) tells in-progress
apart from to-do.

| Column | Meaning |
| ------ | ------- |
| P      | `⇈` highest (red) · `↑` high (yellow) · `=` medium · `↓` low; hidden when every row is medium/unset |
| Status | cyan in progress · green done · muted otherwise |
| Age    | since last update; yellow > 7d, red > 14d (in-progress only) |

### SSH tunnels

SSH tunnels listening on this machine right now, sorted by local port. Found
with `lsof` (TCP ports `ssh` processes listen on) and `ps` (uptime and command
line), both stock macOS. Running tunnels only: nothing is declared, a closed
tunnel just disappears.

| Column | Meaning |
| ------ | ------- |
| Local  | `:port`; yellow with the bind address (`*:8443`) when reachable beyond loopback |
| Target | `host:port` from the matching `-L` · cyan `SOCKS proxy` for `-D` · muted `ssh config` when the forward isn't on the command line (`LocalForward`) |
| Via    | host ssh connects to, user dropped |
| Up     | process uptime |

Remote forwards (`-R`) listen on the far side and don't show.

### Homebrew

`name  installed → latest  major`: major-version bumps are yellow and tagged.
Publishes `brew_formulae_outdated` / `_major`, `brew_casks_outdated` / `_major`.

`UI_NO_NERDFONT=1` swaps glyphs for ASCII (`OK`, `KO`, `RV`, `^^`, `^`, `v`, bars `==--`, legend boxes `x`/`o`).

## Layout

```
dashboard.sh          entry point, status bar, refresh loop + painting
config.sh             toggles
requirements.sh       startup dep + env validation
lib/refresh.sh        background refresh engine (one subprocess per component)
lib/ui.sh             colors, icons, spinner, screen control, panels, ui_table,
                      truncation, age coloring, bars/sparklines, ui_metric
lib/log.sh            append-only error log + JSON payload guard
lib/demo.sh           fake payloads used when DASHBOARD_DEMO=true
tests/shellcheck.sh   lint gate, run by CI
components/<name>/
  <name>.sh           orchestrator: sources features, exposes <name>_render
  <feature>.sh        one feature, one public <component>_<feature>_check fn
components/pulse/     summary strip, built from other components' ui_metric
```

## Add a component

1. `mkdir components/<name>`
2. Create `components/<name>/<feature>.sh` — public fn `<name>_<feature>_check`. Print a `ui_feature_header`, then rows (cells via `ui_cell`, tab-separated) piped into `ui_table`; fit to `$UI_WIDTH` (`ui_table` marks its header and rows so the dashboard can trim them to fit the height; column spec `Name[:r][:flex][:shrink]`: one `flex` column takes leftover width, `shrink` columns give theirs up to it first). On failure print `ui_feature_error`. To line columns up across a component's tables, render its features through `ui_table_group <fn>`. Lines prefixed with `$UI_OPT_MARK` are optional: the dashboard drops them first when short on height
3. Create `components/<name>/<name>.sh` — calls `ui_panel_title` (and optionally `ui_panel_badge`), sources feature(s), gates each with `config_enabled FEATURE_<NAME>_<FEATURE>`, collects their exit status and returns non-zero if any failed (that's what the status bar flags)
4. Add `COMPONENT_<NAME>=true` and `FEATURE_<NAME>_<FEATURE>=true` to `config.sh`
5. Source the orchestrator from `dashboard.sh` and add `<name>:<name>_render` to `dashboard_register_components` gated on `COMPONENT_<NAME>` (registry order = stack order, top to bottom; set its side in `DASHBOARD_COLUMN`, `1` = left, `2` = right). Anything it writes to stdout is the section; stderr is treated as a leak and logged
6. If new external CLI / env var: add to `requirements.sh`
7. Add a `demo_<name>_<feature>_payload` mock to `lib/demo.sh` and branch the feature on `config_enabled DASHBOARD_DEMO`
8. Optional: publish numbers with `ui_metric` and add a meter in `components/pulse/meters.sh`
9. `./tests/shellcheck.sh`

## Test

```bash
brew install shellcheck
./tests/shellcheck.sh   # lints every tracked *.sh, non-zero on any finding
```

CI (`.github/workflows/ci.yml`) runs it on every PR and push to `master`.
