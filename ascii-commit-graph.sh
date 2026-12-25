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
# Glyph (colors defined inside awk renderer using GitHub-style 256-color greens)
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
# Single-pass POSIX awk aggregator + run-length-encoded ANSI grid renderer
# (same buckets as v1: 0 / 1 / 2 / 3+; emits color code only on color change)
# ---------------------------------------------------------------------------
render_grid() {
  local mode=$1
  awk -v is_git="$mode" -v tz="$TZ_OFFSET" -v tw="$THIS_WEEK_ID" \
      -v cols="$GRID_COLS" -v rows="$GRID_ROWS" -v cell="$CELL" '
    BEGIN {
      s = cols + 1
      clr[0] = "\033[38;5;0m"
      clr[1] = "\033[38;5;22m"
      clr[2] = "\033[38;5;34m"
      clr[3] = "\033[38;5;46m"
      rst = "\033[0m"
    }
    is_git {
      if ($0 == "OK") { ok = 1; next }
      if ($0 == "") next
      ld = int(($0 + tz) / 86400)
      d = (ld + 4) % 7
      if (d < 0) d += 7
      col = cols - int((tw - (ld - d)) / 7)
      if (col >= 0 && col <= cols) c[d * s + col]++
      next
    }
    NF >= 3 {
      d = $1 + 0
      col = $2 + 0
      n = $3 + 0
      if (d >= 0 && d <= rows && col >= 0 && col <= cols) c[d * s + col] += n
    }
    END {
      if (is_git && !ok) exit 1
      for (r = 0; r <= rows; r++) {
        line = ""
        prev = -1
        base = r * s
        for (col = 0; col <= cols; col++) {
          n = c[base + col] + 0
          k = (n > 2) ? 3 : (n > 1) ? 2 : (n > 0) ? 1 : 0
          if (k != prev) { line = line clr[k]; prev = k }
          line = line cell
        }
        print line rst
      }
    }
  '
}

# ---------------------------------------------------------------------------
# --author (explicit): one GraphQL call streamed directly into awk renderer.
# Takes precedence over local git so the flag always means what it says.
# ---------------------------------------------------------------------------
if $AUTHOR; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "gh is required for --author" >&2
    exit 1
  fi

  gh api graphql -f query='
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
    }' --jq "
      .data.viewer.contributionsCollection.contributionCalendar.weeks
      | (length - 1 - ${GRID_COLS}) as \$origin
      | to_entries[]
      | (.key - \$origin) as \$col
      | select(\$col >= 0 and \$col <= ${GRID_COLS})
      | .value.contributionDays[]
      | select(.contributionCount > 0)
      | \"\(.weekday) \(\$col) \(.contributionCount)\"
    " 2>/dev/null | render_grid 0

# ---------------------------------------------------------------------------
# Local git history — single git log (%at) streamed directly into awk renderer
# ---------------------------------------------------------------------------
elif $ISGIT; then
  # Window start: enough days to cover GRID_COLS weeks (+1 day slack)
  since_days=$(((GRID_COLS + 1) * 7 + 1))
  since_epoch=$((TODAY_EPOCH - since_days * 86400))

  log_args=(--no-decorate --pretty=tformat:'%at' --since="@$since_epoch")

  if ! { git log "${log_args[@]}" 2>/dev/null && printf 'OK\n'; } | render_grid 1; then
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
# Optional extras (opt-in only — keeps default/cd-hook path fast)
# ---------------------------------------------------------------------------
if $ISGIT; then
  if $SHOW_ISSUES; then
    gh issue list 2>/dev/null
  fi
  if $SHOW_TODOS; then
    rg '\b(?:TODO|BUG|FIXME|ISSUE|HACK)\b|\[ \]|\[-\]' \
      -g '!**/lib/**' -g '!**/node_modules/**' -g '!**/vendor/**' \
      -g '!*.map' -g '!*.min.*' -g '!**/extensions/**' \
      -N --color=always . || [[ $? -eq 1 ]]
  fi
fi
