#!/usr/bin/env bash
# ascii-commit-graph — fast contribution heatmap for the terminal
#
# Local mode : one `git log` pass, pure arithmetic column mapping
# Author mode: one GitHub GraphQL call (contribution calendar)

# ---------------------------------------------------------------------------
# Flags (substring-style kept so existing aliases keep working)
# ---------------------------------------------------------------------------
THIS_YEAR=false
FULL_WIDTH=false
AUTHOR=false
SHOW_ISSUES=false
SHOW_TODOS=false
for arg in "$@"; do
  case "$arg" in
    --this-year) THIS_YEAR=true ;;
    --full-width) FULL_WIDTH=true ;;
    --author) AUTHOR=true ;;
    --show-issues) SHOW_ISSUES=true ;;
    --show-todos) SHOW_TODOS=true ;;
  esac
done

# ---------------------------------------------------------------------------
# Repo detection (pure bash ancestor walk; skips git fork in common case)
# ---------------------------------------------------------------------------
detect_git_repo() {
  if [[ -n ${GIT_DIR:-} || -n ${GIT_CEILING_DIRECTORIES:-} ]]; then
    git rev-parse --git-dir >/dev/null 2>&1
    return
  fi
  local dir=$PWD
  while :; do
    if [[ -e $dir/.git ]] || { [[ -f $dir/HEAD && -d $dir/objects ]]; }; then
      return 0
    fi
    [[ $dir == "${dir%/*}" ]] && return 1
    dir=${dir%/*}
  done
}

ISGIT=false
if ! $AUTHOR || $SHOW_ISSUES || $SHOW_TODOS; then
  if detect_git_repo; then
    ISGIT=true
  fi
fi

# Fast exit when invoked on non-git directories (e.g. cd/zoxide hooks)
if ! $ISGIT && ! $AUTHOR; then
  exit 0
fi

# ---------------------------------------------------------------------------
# Colors / glyph (GitHub-style greens)
# ---------------------------------------------------------------------------
COLORS=(
  $'\033[38;5;0m'
  $'\033[38;5;22m'
  $'\033[38;5;34m'
  $'\033[38;5;46m'
)
RESET=$'\033[0m'
CELL=''

# ---------------------------------------------------------------------------
# Grid geometry — columns are a sliding window of weeks ending this week
# ---------------------------------------------------------------------------
GRID_ROWS=6
GRID_COLS=51

if [[ ${COLUMNS:-} =~ ^[1-9][0-9]*$ ]]; then
  TERM_COLS=$COLUMNS
else
  TERM_COLS=$(tput cols 2>/dev/null || echo 80)
fi

# Single atomic clock read (zero external date forks on bash >= 4.2)
if ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 2))); then
  printf -v _now '%(%s %w %j %z)T' -1
else
  _now=$(date +'%s %w %j %z')
fi
_ifs=$IFS; IFS=' '; set -f; set -- $_now; set +f; IFS=$_ifs
TODAY_EPOCH=$1
TODAY_DOW=$((10#$2)) # 0=Sun .. 6=Sat
TODAY_DOY=$((10#$3)) # 1..366
TODAY_TZ=${4:-+0000}

_tz_sign=1
[[ ${TODAY_TZ:0:1} == - ]] && _tz_sign=-1
TZ_OFFSET=$((_tz_sign * (10#${TODAY_TZ:1:2} * 3600 + 10#${TODAY_TZ:3:2} * 60)))
TODAY_DAY=$(((TODAY_EPOCH + TZ_OFFSET) / 86400))
THIS_WEEK_ID=$((TODAY_DAY - TODAY_DOW))

if $THIS_YEAR; then
  jan1_dow=$((((TODAY_DOW - (TODAY_DOY - 1)) % 7 + 7) % 7))
  GRID_COLS=$(((TODAY_DOY - 1 - TODAY_DOW + jan1_dow) / 7))
  ((GRID_COLS < 0)) && GRID_COLS=0
fi

if $FULL_WIDTH || ((TERM_COLS < GRID_COLS + 1)); then
  GRID_COLS=$((TERM_COLS > 0 ? TERM_COLS - 1 : 0))
fi

# counts["day,col"] = commit / contribution count
declare -A counts=()

bump() {
  local key=$1
  local n=$2
  counts[$key]=$((${counts[$key]:-0} + n))
}

# ---------------------------------------------------------------------------
# --author (explicit): one GraphQL call for the viewer contribution calendar.
# Takes precedence over local git so the flag always means what it says.
# ---------------------------------------------------------------------------
if $AUTHOR; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "gh is required for --author" >&2
    exit 1
  fi

  mapfile -t rows < <(gh api graphql -f query='
    query {
      viewer {
        contributionsCollection {
          contributionCalendar {
            weeks {
              contributionDays {
                contributionCount
                weekday
              }
            }
          }
        }
      }
    }' --jq '
      .data.viewer.contributionsCollection.contributionCalendar.weeks
      | to_entries[]
      | .key as $wi
      | .value.contributionDays[]
      | select(.contributionCount > 0)
      | "\(.weekday) \($wi) \(.contributionCount)"
    ' 2>/dev/null)

  if ((${#rows[@]} > 0)); then
    max_wi=0
    for line in "${rows[@]}"; do
      read -r _ wi _ <<<"$line"
      ((wi > max_wi)) && max_wi=$wi
    done
    # GitHub's last week aligns with our rightmost column
    origin=$((max_wi - GRID_COLS))

    for line in "${rows[@]}"; do
      read -r day wi count <<<"$line"
      col=$((wi - origin))
      ((col < 0 || col > GRID_COLS)) && continue
      bump "$day,$col" "$count"
    done
  fi

# ---------------------------------------------------------------------------
# Local git history — single process, date math done by git + arithmetic
# ---------------------------------------------------------------------------
elif $ISGIT; then
  # Window start: enough days to cover GRID_COLS weeks (+1 day slack)
  since_days=$(((GRID_COLS + 1) * 7 + 1))
  since_epoch=$((TODAY_EPOCH - since_days * 86400))

  # tformat adds a trailing newline so the last commit is never dropped by `read`.
  # %s = unix epoch, %w = day of week (0=Sun) — both from the commit author date.
  log_args=(--no-decorate --pretty=tformat:'%ad' --date=format:'%s %w' --since="@$since_epoch")

  git_ok=false
  while read -r epoch day || [[ -n ${epoch:-} ]]; do
    if [[ ${epoch:-} == OK ]]; then
      git_ok=true
      continue
    fi
    [[ -z ${epoch:-} || -z ${day:-} ]] && continue
    day=$((10#$day))
    # week_id is the Sunday-aligned local day number; convert delta to whole weeks
    week_id=$(((epoch + TZ_OFFSET) / 86400 - day))
    weeks_ago=$(((THIS_WEEK_ID - week_id) / 7))
    col=$((GRID_COLS - weeks_ago))
    ((col < 0 || col > GRID_COLS)) && continue
    bump "$day,$col" 1
  done < <({ git log "${log_args[@]}" 2>/dev/null && printf 'OK\n'; })

  if ! $git_ok; then
    if ! git rev-parse --git-dir >/dev/null 2>&1; then
      exit 0
    fi
    if [[ -z $(git rev-list -n 1 --all 2>/dev/null) ]]; then
      branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")
      echo "Branch $branch has no commits"
      exit 0
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Render (same buckets as v1: 0 / 1 / 2 / 3+)
# ---------------------------------------------------------------------------
if $ISGIT || $AUTHOR; then
  for ((row = 0; row <= GRID_ROWS; row++)); do
    line=""
    for ((col = 0; col <= GRID_COLS; col++)); do
      count=${counts[$row,$col]:-0}
      if ((count > 2)); then
        color=3
      elif ((count > 1)); then
        color=2
      elif ((count > 0)); then
        color=1
      else
        color=0
      fi
      line+="${COLORS[$color]}${CELL}${RESET}"
    done
    printf '%b\n' "$line"
  done
fi

# ---------------------------------------------------------------------------
# Optional extras (opt-in only — keeps default/cd-hook path fast)
# ---------------------------------------------------------------------------
if $ISGIT; then
  if $SHOW_ISSUES; then
    gh issue list 2>/dev/null
  fi
  if $SHOW_TODOS; then
    rg '\W(\[\s\]|TODO|BUG|FIXME|ISSUE|HACK|\[\-\])\W' \
      -g '!*/lib/*' -g '!*/node_modules/*' -g '!*/vendor/*' \
      -g '!*.map' -g '!*.min.*' -g '!*/extensions/*' \
      -NU --color=always
  fi
fi
