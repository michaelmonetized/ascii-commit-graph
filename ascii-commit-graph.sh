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
NO_CACHE=false
[[ ${ASCII_COMMIT_GRAPH_NO_CACHE:-0} == 1 ]] && NO_CACHE=true
for arg in "$@"; do
  case "$arg" in
    --this-year) THIS_YEAR=true ;;
    --full-width) FULL_WIDTH=true ;;
    --author) AUTHOR=true ;;
    --show-issues) SHOW_ISSUES=true ;;
    --show-todos) SHOW_TODOS=true ;;
    --no-cache) NO_CACHE=true ;;
  esac
done

# Cache configuration (pure-bash XDG cache; --no-cache or TTL=0 disables)
CACHE_DIR=${ASCII_COMMIT_GRAPH_CACHE_DIR:-${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/ascii-commit-graph}
AUTHOR_CACHE_TTL=${ASCII_COMMIT_GRAPH_CACHE_TTL:-300}
ISSUES_CACHE_TTL=${ASCII_COMMIT_GRAPH_ISSUES_CACHE_TTL:-120}
[[ $AUTHOR_CACHE_TTL =~ ^[0-9]+$ ]] || AUTHOR_CACHE_TTL=300
[[ $ISSUES_CACHE_TTL =~ ^[0-9]+$ ]] || ISSUES_CACHE_TTL=120

# ---------------------------------------------------------------------------
# Repo detection (pure bash ancestor walk; skips git fork in common case)
# ---------------------------------------------------------------------------
GIT_DIR_RESOLVED=""
GIT_COMMON_DIR=""
GIT_CUSTOM_ENV=false

detect_git_repo() {
  if [[ -n ${GIT_DIR:-} || -n ${GIT_WORK_TREE:-} || -n ${GIT_CEILING_DIRECTORIES:-} ]]; then
    GIT_CUSTOM_ENV=true
    git rev-parse --git-dir >/dev/null 2>&1
    return
  fi
  local dir=$PWD line
  while :; do
    if [[ -d $dir/.git ]]; then
      GIT_DIR_RESOLVED=$dir/.git
      GIT_COMMON_DIR=$GIT_DIR_RESOLVED
      return 0
    elif [[ -f $dir/.git ]]; then
      if IFS= read -r line < "$dir/.git" && [[ $line == "gitdir: "* ]]; then
        GIT_DIR_RESOLVED=${line#gitdir: }
        [[ $GIT_DIR_RESOLVED != /* ]] && GIT_DIR_RESOLVED=$dir/$GIT_DIR_RESOLVED
        GIT_COMMON_DIR=$GIT_DIR_RESOLVED
        if [[ -f $GIT_DIR_RESOLVED/commondir ]] && IFS= read -r line < "$GIT_DIR_RESOLVED/commondir" && [[ -n $line ]]; then
          if [[ $line == /* ]]; then
            GIT_COMMON_DIR=$line
          else
            GIT_COMMON_DIR=$GIT_DIR_RESOLVED/$line
          fi
        fi
        return 0
      fi
      # Malformed .git file: let git decide later
      GIT_CUSTOM_ENV=true
      return 0
    elif [[ -f $dir/HEAD && -d $dir/objects ]]; then
      GIT_DIR_RESOLVED=$dir
      GIT_COMMON_DIR=$dir
      return 0
    fi
    [[ $dir == "${dir%/*}" ]] && return 1
    dir=${dir%/*}
  done
}

# Pure-bash cache key sanitizer (Bash 3.2+ portable, zero forks)
sanitize_cache_key() {
  local clean=${1//[^A-Za-z0-9._-]/_}
  if ((${#clean} > 160)); then
    clean="${clean:0:80}_${#clean}_${clean:${#clean}-70}"
  fi
  REPLY=$clean
}

# Pure-bash HEAD OID resolution for exact content-addressed local cache
# Returns 0 with REPLY=<40/64-hex OID>, or 1 to fall back to git log
resolve_head_oid() {
  REPLY=""
  $GIT_CUSTOM_ENV && return 1
  [[ -n $GIT_DIR_RESOLVED && -r $GIT_DIR_RESOLVED/HEAD ]] || return 1
  # Bypass cache for shallow clones, grafts, or replace refs
  [[ -e $GIT_DIR_RESOLVED/shallow || -e $GIT_COMMON_DIR/shallow || -e $GIT_COMMON_DIR/info/grafts ]] && return 1
  if [[ -d $GIT_COMMON_DIR/refs/replace ]]; then
    local _r
    for _r in "$GIT_COMMON_DIR/refs/replace"/*; do
      [[ -e $_r ]] && return 1
      break
    done
  fi
  local _line _ref _packed _found _hops=0
  IFS= read -r _line < "$GIT_DIR_RESOLVED/HEAD" || return 1
  while [[ $_line == "ref: "* ]] && ((_hops < 5)); do
    _ref=${_line#ref: }
    _hops=$((_hops + 1))
    if [[ -f $GIT_DIR_RESOLVED/$_ref ]]; then
      IFS= read -r _line < "$GIT_DIR_RESOLVED/$_ref" || return 1
    elif [[ -f $GIT_COMMON_DIR/$_ref ]]; then
      IFS= read -r _line < "$GIT_COMMON_DIR/$_ref" || return 1
    elif [[ -f $GIT_COMMON_DIR/packed-refs ]]; then
      _found=""
      while IFS= read -r _packed; do
        case "$_packed" in
          \#*|\^*|"") continue ;;
          *" $_ref")
            if [[ ${_packed#* } == "$_ref" ]]; then
              _found=${_packed%% *}
              break
            fi
            ;;
        esac
      done < "$GIT_COMMON_DIR/packed-refs"
      [[ -n $_found ]] || return 1
      _line=$_found
    else
      return 1
    fi
  done
  [[ $_line =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || return 1
  REPLY=$_line
}

# Pure-bash remote check for --show-issues (avoids spawning gh on local-only repos)
# Returns: 0 if remote found (GIT_REMOTE_URL set), 1 if definitively no remote, 2 if unknown
GIT_REMOTE_URL=""
detect_git_remote() {
  GIT_REMOTE_URL=""
  $GIT_CUSTOM_ENV && return 2
  [[ -r $GIT_COMMON_DIR/config ]] || return 2
  local _line _in_remote=0 _is_origin=0 _url="" _origin_url="" _has_include=0
  while IFS= read -r _line; do
    _line=${_line#"${_line%%[![:space:]]*}"}
    case "$_line" in
      \[remote\ \"origin\"\]*)
        _in_remote=1; _is_origin=1 ;;
      \[remote\ \"*\"\]*)
        _in_remote=1; _is_origin=0 ;;
      \[include\]*|\[includeIf\ *)
        _in_remote=0; _is_origin=0; _has_include=1 ;;
      \[*)
        _in_remote=0; _is_origin=0 ;;
      url\ =*|url=*)
        if ((_in_remote)); then
          _url=${_line#*=}
          _url=${_url#"${_url%%[![:space:]]*}"}
          if ((_is_origin)); then
            _origin_url=$_url
            break
          elif [[ -z $GIT_REMOTE_URL ]]; then
            GIT_REMOTE_URL=$_url
          fi
        fi
        ;;
    esac
  done < "$GIT_COMMON_DIR/config"
  [[ -n $_origin_url ]] && GIT_REMOTE_URL=$_origin_url
  if [[ -n $GIT_REMOTE_URL ]]; then
    return 0
  fi
  ((_has_include)) && return 2
  return 1
}

# Pure-bash cache readers (zero external forks on cache hit)
read_exact_cache() {
  local _file=$1 _expected=$2 _hdr _line
  [[ -r $_file ]] || return 1
  {
    IFS= read -r _hdr || return 1
    [[ $_hdr == "$_expected" ]] || return 1
    while IFS= read -r _line; do
      printf '%s\n' "$_line"
    done
    [[ -n $_line ]] && printf '%s' "$_line"
  } < "$_file"
  return 0
}

read_ttl_cache() {
  local _file=$1 _expected=$2 _ttl=$3 _hdr _ts _key _line
  ((_ttl > 0)) || return 1
  [[ -r $_file ]] || return 1
  {
    IFS= read -r _hdr || return 1
    _ts=${_hdr%% *}
    _key=${_hdr#* }
    [[ $_ts =~ ^[0-9]+$ && $_key == "$_expected" ]] || return 1
    ((TODAY_EPOCH - _ts >= 0 && TODAY_EPOCH - _ts < _ttl)) || return 1
    while IFS= read -r _line; do
      printf '%s\n' "$_line"
    done
    [[ -n $_line ]] && printf '%s' "$_line"
  } < "$_file"
  return 0
}

print_cache_body() {
  local _file=$1 _hdr _line
  [[ -r $_file ]] || return 1
  {
    IFS= read -r _hdr || return 1
    while IFS= read -r _line; do
      printf '%s\n' "$_line"
    done
    [[ -n $_line ]] && printf '%s' "$_line"
  } < "$_file"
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
# Pre-evaluate cache hits & concurrency plan so multi-flag cold runs overlap
# network (gh), git log, and ripgrep while keeping warm/single runs zero-fork.
# ---------------------------------------------------------------------------
WORK_TMP=""
issues_pid=""
todos_pid=""
cleanup_work_tmp() {
  [[ -n $issues_pid ]] && kill "$issues_pid" 2>/dev/null
  [[ -n $todos_pid ]] && kill "$todos_pid" 2>/dev/null
  [[ -n $issues_pid || -n $todos_pid ]] && wait 2>/dev/null
  [[ -n $WORK_TMP ]] && rm -rf "$WORK_TMP" 2>/dev/null
}

# Helper: run --show-issues (cache write + output to stdout or given file)
run_issues_fetch() {
  local out_file=${1:-} tty_flag=${2:-0}
  local _tmp _rc
  if [[ -n $issues_cache_file ]] && { [[ -d $CACHE_DIR ]] || mkdir -p "$CACHE_DIR" 2>/dev/null; }; then
    _tmp="$issues_cache_file.tmp.$$"
    if printf '%s %s\n' "$TODAY_EPOCH" "$issues_cache_key" > "$_tmp" 2>/dev/null; then
      if ((tty_flag)); then
        GH_NO_UPDATE_NOTIFIER=1 GH_FORCE_TTY="$TERM_COLS" gh issue list 2>/dev/null >> "$_tmp"
      else
        GH_NO_UPDATE_NOTIFIER=1 gh issue list 2>/dev/null >> "$_tmp"
      fi
      _rc=$?
      if ((_rc == 0)); then
        if mv -f "$_tmp" "$issues_cache_file" 2>/dev/null; then
          if [[ -n $out_file ]]; then
            print_cache_body "$issues_cache_file" > "$out_file"
          else
            print_cache_body "$issues_cache_file"
          fi
        else
          if [[ -n $out_file ]]; then
            print_cache_body "$_tmp" > "$out_file"
          else
            print_cache_body "$_tmp"
          fi
          rm -f "$_tmp" 2>/dev/null
        fi
      else
        rm -f "$_tmp" 2>/dev/null
      fi
      return 0
    fi
  fi
  if [[ -n $out_file ]]; then
    if ((tty_flag)); then
      GH_NO_UPDATE_NOTIFIER=1 GH_FORCE_TTY="$TERM_COLS" gh issue list 2>/dev/null > "$out_file"
    else
      GH_NO_UPDATE_NOTIFIER=1 gh issue list 2>/dev/null > "$out_file"
    fi
  else
    GH_NO_UPDATE_NOTIFIER=1 gh issue list 2>/dev/null
  fi
}

# Helper: run --show-todos (streams line-by-line; skips vendor/lockfiles)
run_todos_scan() {
  rg '\b(?:TODO|BUG|FIXME|ISSUE|HACK)\b|\[ \]|\[-\]' \
    -g '!**/lib/**' -g '!**/node_modules/**' -g '!**/vendor/**' \
    -g '!*.map' -g '!*.min.*' -g '!**/extensions/**' \
    -g '!package-lock.json' -g '!pnpm-lock.yaml' -g '!yarn.lock' \
    -g '!bun.lock' -g '!Cargo.lock' \
    -N --color=always .
}

# Check --author cache / prerequisites upfront
author_cache_hit=false
author_cache_file=""
author_cache_key=""
git_cache_hit=false
git_cache_file=""
git_cache_key=""
heatmap_cold=false

if $AUTHOR; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "gh is required for --author" >&2
    exit 1
  fi
  if ! $NO_CACHE && ((AUTHOR_CACHE_TTL > 0)); then
    sanitize_cache_key "${GH_HOST:-github.com}"
    author_cache_file="$CACHE_DIR/author_${REPLY}.cache"
    author_cache_key="v1:${TODAY_DAY}:${TZ_OFFSET}:${GRID_COLS}"
    if read_ttl_cache "$author_cache_file" "$author_cache_key" "$AUTHOR_CACHE_TTL"; then
      author_cache_hit=true
    fi
  fi
  $author_cache_hit || heatmap_cold=true
elif $ISGIT; then
  if ! $NO_CACHE && resolve_head_oid; then
    head_oid=$REPLY
    sanitize_cache_key "$GIT_DIR_RESOLVED"
    git_cache_file="$CACHE_DIR/git_${REPLY}.cache"
    git_cache_key="v1:${head_oid}:${TODAY_DAY}:${TZ_OFFSET}:${GRID_COLS}"
    if read_exact_cache "$git_cache_file" "$git_cache_key"; then
      git_cache_hit=true
    fi
  fi
  $git_cache_hit || heatmap_cold=true
fi

# Check --show-issues eligibility & cache upfront
issues_needed=false
issues_cache_hit=false
issues_cache_file=""
issues_cache_key=""
issues_tty_flag=0
if $ISGIT && $SHOW_ISSUES && command -v gh >/dev/null 2>&1; then
  issues_repo_key=${GH_REPO:-}
  _remote_ok=true
  if [[ -z $issues_repo_key ]]; then
    detect_git_remote
    _remote_rc=$?
    if ((_remote_rc == 1)); then
      _remote_ok=false
    elif ((_remote_rc == 0)); then
      issues_repo_key=$GIT_REMOTE_URL
    else
      issues_repo_key=$PWD
    fi
  fi
  if $_remote_ok; then
    issues_needed=true
    if [[ -t 1 ]]; then
      issues_tty_flag=1
      _tty_key="1:${TERM_COLS}"
    else
      _tty_key="0"
    fi
    if ! $NO_CACHE && ((ISSUES_CACHE_TTL > 0)); then
      sanitize_cache_key "${GH_HOST:-github.com}_${issues_repo_key}"
      issues_cache_file="$CACHE_DIR/issues_${REPLY}.cache"
      issues_cache_key="v1:${_tty_key}:${issues_repo_key}"
      # If heatmap is already printed (cache hit), serve cached issues immediately
      if ! $heatmap_cold; then
        if read_ttl_cache "$issues_cache_file" "$issues_cache_key" "$ISSUES_CACHE_TTL"; then
          issues_cache_hit=true
        fi
      elif [[ -r $issues_cache_file ]]; then
        # Peek TTL header without printing yet (heatmap prints first)
        if IFS= read -r _ihdr < "$issues_cache_file"; then
          _its=${_ihdr%% *}
          _ikey=${_ihdr#* }
          if [[ $_its =~ ^[0-9]+$ && $_ikey == "$issues_cache_key" ]] \
             && ((TODAY_EPOCH - _its >= 0 && TODAY_EPOCH - _its < ISSUES_CACHE_TTL)); then
            issues_cache_hit=true
          fi
        fi
      fi
    fi
  fi
fi

issues_cold=false
$issues_needed && ! $issues_cache_hit && issues_cold=true

todos_needed=false
if $ISGIT && $SHOW_TODOS; then
  if ! command -v rg >/dev/null 2>&1; then
    echo "rg is required for --show-todos" >&2
    exit 1
  fi
  todos_needed=true
fi

# Start background workers only when a cold network call (gh) overlaps with
# at least one other cold stage (avoids mktemp/subshell overhead on fast local runs)
cold_stages=0
has_cold_network=false
$heatmap_cold && cold_stages=$((cold_stages + 1))
$issues_cold && cold_stages=$((cold_stages + 1))
$todos_needed && cold_stages=$((cold_stages + 1))
if { $AUTHOR && $heatmap_cold; } || $issues_cold; then
  has_cold_network=true
fi

if $has_cold_network && ((cold_stages >= 2)); then
  WORK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/ascii-commit-graph.XXXXXX")
  trap cleanup_work_tmp EXIT INT TERM
  if $heatmap_cold && $issues_cold; then
    run_issues_fetch "$WORK_TMP/issues.out" "$issues_tty_flag" &
    issues_pid=$!
  fi
  if $todos_needed; then
    (
      run_todos_scan > "$WORK_TMP/todos.out"
      printf '%s\n' "$?" > "$WORK_TMP/todos.rc"
    ) &
    todos_pid=$!
  fi
fi

# ---------------------------------------------------------------------------
# Stage 1: Heatmap (--author or local git)
# ---------------------------------------------------------------------------
if $AUTHOR && $heatmap_cold; then
  if author_data=$(GH_NO_UPDATE_NOTIFIER=1 gh api graphql -f query='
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
    " 2>/dev/null); then
    if grid_out=$(printf '%s\n' "$author_data" | render_grid 0); then
      printf '%s\n' "$grid_out"
      if ! $NO_CACHE && ((AUTHOR_CACHE_TTL > 0)); then
        if [[ -d $CACHE_DIR ]] || mkdir -p "$CACHE_DIR" 2>/dev/null; then
          _tmp="$author_cache_file.tmp.$$"
          if printf '%s %s\n%s\n' "$TODAY_EPOCH" "$author_cache_key" "$grid_out" > "$_tmp" 2>/dev/null; then
            mv -f "$_tmp" "$author_cache_file" 2>/dev/null || rm -f "$_tmp" 2>/dev/null
          fi
        fi
      fi
    fi
  else
    render_grid 0 </dev/null
  fi
elif $ISGIT && $heatmap_cold; then
  # Window start: enough days to cover GRID_COLS weeks (+1 day slack)
  since_days=$(((GRID_COLS + 1) * 7 + 1))
  since_epoch=$((TODAY_EPOCH - since_days * 86400))

  log_args=(--no-decorate --pretty=tformat:'%at' --since="@$since_epoch")

  if [[ -n $git_cache_file ]]; then
    if grid_out=$({ git log "${log_args[@]}" 2>/dev/null && printf 'OK\n'; } | render_grid 1); then
      printf '%s\n' "$grid_out"
      if [[ -d $CACHE_DIR ]] || mkdir -p "$CACHE_DIR" 2>/dev/null; then
        _tmp="$git_cache_file.tmp.$$"
        if printf '%s\n%s\n' "$git_cache_key" "$grid_out" > "$_tmp" 2>/dev/null; then
          mv -f "$_tmp" "$git_cache_file" 2>/dev/null || rm -f "$_tmp" 2>/dev/null
        fi
      fi
    else
      if ! git rev-parse --git-dir >/dev/null 2>&1; then
        exit 0
      fi
      if [[ -z $(git rev-list -n 1 --all 2>/dev/null) ]]; then
        branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")
        echo "Branch $branch has no commits"
        exit 0
      fi
    fi
  elif ! { git log "${log_args[@]}" 2>/dev/null && printf 'OK\n'; } | render_grid 1; then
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
# Stage 2: Optional --show-issues (deterministic order after heatmap)
# ---------------------------------------------------------------------------
if $issues_needed; then
  if [[ -n $issues_pid ]]; then
    wait "$issues_pid" 2>/dev/null || true
    issues_pid=""
    [[ -s $WORK_TMP/issues.out ]] && cat "$WORK_TMP/issues.out"
  elif $issues_cache_hit; then
    # Only print here if not already emitted during heatmap-hit fast path
    $heatmap_cold && print_cache_body "$issues_cache_file"
  else
    run_issues_fetch "" "$issues_tty_flag"
  fi
fi

# ---------------------------------------------------------------------------
# Stage 3: Optional --show-todos (deterministic order after issues)
# ---------------------------------------------------------------------------
if $todos_needed; then
  if [[ -n $todos_pid ]]; then
    wait "$todos_pid" 2>/dev/null || true
    todos_pid=""
    [[ -s $WORK_TMP/todos.out ]] && cat "$WORK_TMP/todos.out"
    _todos_rc=0
    [[ -r $WORK_TMP/todos.rc ]] && IFS= read -r _todos_rc < "$WORK_TMP/todos.rc"
    ((_todos_rc == 0 || _todos_rc == 1)) || exit "$_todos_rc"
  else
    run_todos_scan || [[ $? -eq 1 ]]
  fi
fi
