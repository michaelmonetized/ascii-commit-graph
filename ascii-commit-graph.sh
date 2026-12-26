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
# --author (explicit): one GraphQL call streamed directly into awk renderer.
# Takes precedence over local git so the flag always means what it says.
# ---------------------------------------------------------------------------
if $AUTHOR; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "gh is required for --author" >&2
    exit 1
  fi

  author_cache_hit=false
  if ! $NO_CACHE && ((AUTHOR_CACHE_TTL > 0)); then
    sanitize_cache_key "${GH_HOST:-github.com}"
    author_cache_file="$CACHE_DIR/author_${REPLY}.cache"
    author_cache_key="v1:${TODAY_DAY}:${TZ_OFFSET}:${GRID_COLS}"
    if read_ttl_cache "$author_cache_file" "$author_cache_key" "$AUTHOR_CACHE_TTL"; then
      author_cache_hit=true
    fi
  fi

  if ! $author_cache_hit; then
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
  fi

# ---------------------------------------------------------------------------
# Local git history — single git log (%at) streamed directly into awk renderer
# ---------------------------------------------------------------------------
elif $ISGIT; then
  git_cache_hit=false
  git_cache_file=""
  git_cache_key=""
  if ! $NO_CACHE && resolve_head_oid; then
    head_oid=$REPLY
    sanitize_cache_key "$GIT_DIR_RESOLVED"
    git_cache_file="$CACHE_DIR/git_${REPLY}.cache"
    git_cache_key="v1:${head_oid}:${TODAY_DAY}:${TZ_OFFSET}:${GRID_COLS}"
    if read_exact_cache "$git_cache_file" "$git_cache_key"; then
      git_cache_hit=true
    fi
  fi

  if ! $git_cache_hit; then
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
fi

# ---------------------------------------------------------------------------
# Optional extras (opt-in only — keeps default/cd-hook path fast)
# ---------------------------------------------------------------------------
if $ISGIT; then
  if $SHOW_ISSUES && command -v gh >/dev/null 2>&1; then
    issues_repo_key=${GH_REPO:-}
    run_issues=true
    if [[ -z $issues_repo_key ]]; then
      detect_git_remote
      _remote_rc=$?
      if ((_remote_rc == 1)); then
        run_issues=false
      elif ((_remote_rc == 0)); then
        issues_repo_key=$GIT_REMOTE_URL
      else
        issues_repo_key=$PWD
      fi
    fi

    if $run_issues; then
      if [[ -t 1 ]]; then
        _tty_key="1:${TERM_COLS}"
      else
        _tty_key="0"
      fi
      issues_cache_hit=false
      issues_cache_file=""
      issues_cache_key=""
      if ! $NO_CACHE && ((ISSUES_CACHE_TTL > 0)); then
        sanitize_cache_key "${GH_HOST:-github.com}_${issues_repo_key}"
        issues_cache_file="$CACHE_DIR/issues_${REPLY}.cache"
        issues_cache_key="v1:${_tty_key}:${issues_repo_key}"
        if read_ttl_cache "$issues_cache_file" "$issues_cache_key" "$ISSUES_CACHE_TTL"; then
          issues_cache_hit=true
        fi
      fi

      if ! $issues_cache_hit; then
        if [[ -n $issues_cache_file ]] && { [[ -d $CACHE_DIR ]] || mkdir -p "$CACHE_DIR" 2>/dev/null; }; then
          _tmp="$issues_cache_file.tmp.$$"
          if printf '%s %s\n' "$TODAY_EPOCH" "$issues_cache_key" > "$_tmp" 2>/dev/null; then
            if [[ -t 1 ]]; then
              GH_NO_UPDATE_NOTIFIER=1 GH_FORCE_TTY="$TERM_COLS" gh issue list 2>/dev/null >> "$_tmp"
            else
              GH_NO_UPDATE_NOTIFIER=1 gh issue list 2>/dev/null >> "$_tmp"
            fi
            if (($? == 0)); then
              if mv -f "$_tmp" "$issues_cache_file" 2>/dev/null; then
                print_cache_body "$issues_cache_file"
              else
                print_cache_body "$_tmp"
                rm -f "$_tmp" 2>/dev/null
              fi
            else
              rm -f "$_tmp" 2>/dev/null
            fi
          else
            GH_NO_UPDATE_NOTIFIER=1 gh issue list 2>/dev/null
          fi
        else
          GH_NO_UPDATE_NOTIFIER=1 gh issue list 2>/dev/null
        fi
      fi
    fi
  fi
  if $SHOW_TODOS; then
    rg '\b(?:TODO|BUG|FIXME|ISSUE|HACK)\b|\[ \]|\[-\]' \
      -g '!**/lib/**' -g '!**/node_modules/**' -g '!**/vendor/**' \
      -g '!*.map' -g '!*.min.*' -g '!**/extensions/**' \
      -N --color=always . || [[ $? -eq 1 ]]
  fi
fi
