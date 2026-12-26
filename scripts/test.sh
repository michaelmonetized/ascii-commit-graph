#!/usr/bin/env bash
# Fast self-contained test suite for ascii-commit-graph.sh
# Runs syntax, functional, cache, worktree, mock-gh, and concurrency checks in ~1s.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT_DIR/ascii-commit-graph.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/acg-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

PASS=0
fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}
ok() {
  PASS=$((PASS + 1))
  printf '  ok  %s\n' "$1"
}

export COLUMNS=120
export ASCII_COMMIT_GRAPH_CACHE_DIR="$TMP/cache"

# 1. Syntax check (+ optional shellcheck)
bash -n "$SCRIPT" || fail "bash -n syntax check"
ok "bash -n syntax"
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck "$SCRIPT" || fail "shellcheck"
  ok "shellcheck"
fi

# 2. Non-git directory fast exit (0 bytes, rc=0)
out=$(cd "$TMP" && "$SCRIPT")
[[ -z $out ]] || fail "non-git produced output: $out"
ok "non-git fast exit"

# 3. Unborn / empty repo
empty_repo="$TMP/empty"
mkdir -p "$empty_repo"
git -C "$empty_repo" init -q -b main
out=$(cd "$empty_repo" && "$SCRIPT")
[[ $out == "Branch main has no commits" ]] || fail "empty repo output: $out"
ok "unborn/empty repo message"

# 4. Normal repo: cold render, warm cache hit, exact invalidation on new commit
repo="$TMP/repo"
mkdir -p "$repo"
git -C "$repo" init -q -b main
git -C "$repo" config user.name "Test"
git -C "$repo" config user.email "test@example.com"
printf 'hello\n' > "$repo/a.txt"
git -C "$repo" add a.txt
git -C "$repo" commit -q -m "c1"

out_cold=$(cd "$repo" && "$SCRIPT")
out_warm=$(cd "$repo" && "$SCRIPT")
out_nocache=$(cd "$repo" && "$SCRIPT" --no-cache)
[[ $(printf '%s\n' "$out_cold" | wc -l) -eq 7 ]] || fail "expected 7 rows"
[[ $out_cold == "$out_warm" ]] || fail "warm cache mismatch"
[[ $out_cold == "$out_nocache" ]] || fail "--no-cache mismatch"
ok "normal repo cold/warm/--no-cache parity"

# Add 2 more commits on today -> bucket changes from 1 to 3 -> cache must invalidate
printf '2\n' >> "$repo/a.txt" && git -C "$repo" commit -q -am "c2"
printf '3\n' >> "$repo/a.txt" && git -C "$repo" commit -q -am "c3"
out_after=$(cd "$repo" && "$SCRIPT")
out_after_nc=$(cd "$repo" && "$SCRIPT" --no-cache)
[[ $out_after == "$out_after_nc" ]] || fail "cache failed to invalidate after new commit"
[[ $out_after != "$out_cold" ]] || fail "grid did not change after 2 more commits today"
ok "local cache invalidates on new HEAD commit"

# 5. --this-year and --full-width width differences
out_fw=$(cd "$repo" && COLUMNS=80 "$SCRIPT" --full-width)
out_ty=$(cd "$repo" && "$SCRIPT" --this-year)
[[ $(printf '%s\n' "$out_fw" | wc -l) -eq 7 ]] || fail "--full-width row count"
[[ $(printf '%s\n' "$out_ty" | wc -l) -eq 7 ]] || fail "--this-year row count"
[[ $out_fw != "$out_after" ]] || fail "--full-width did not resize grid"
ok "--this-year and --full-width rendering"

# 6. Worktree & detached HEAD support
wt="$TMP/wt"
git -C "$repo" worktree add -q --detach "$wt" HEAD
out_wt=$(cd "$wt" && "$SCRIPT")
out_wt_warm=$(cd "$wt" && "$SCRIPT")
[[ $out_wt == "$out_after" && $out_wt_warm == "$out_after" ]] || fail "worktree detached HEAD mismatch"
ok "worktree and detached HEAD cache"

# 7. packed-refs resolution
git -C "$repo" pack-refs --all
out_packed=$(cd "$repo" && "$SCRIPT")
[[ $out_packed == "$out_after" ]] || fail "packed-refs mismatch"
ok "packed-refs resolution"

# 8. Shallow clone bypasses cache cleanly
shallow="$TMP/shallow"
git clone -q --depth 1 "file://$repo" "$shallow"
out_sh1=$(cd "$shallow" && "$SCRIPT")
out_sh2=$(cd "$shallow" && "$SCRIPT" --no-cache)
[[ $out_sh1 == "$out_sh2" ]] || fail "shallow clone mismatch"
ok "shallow clone bypass"

# 9. Mock gh: --author cache hit/miss, --no-cache, and non-poisoning on failure
mockbin="$TMP/mockbin"
mkdir -p "$mockbin"
cat > "$mockbin/gh" <<'EOF'
#!/usr/bin/env bash
count_file="${MOCK_GH_COUNT:?}"
n=0
[[ -r $count_file ]] && read -r n < "$count_file"
n=$((n + 1))
printf '%s\n' "$n" > "$count_file"
[[ ${MOCK_GH_FAIL:-0} == 1 ]] && exit 1
[[ ${MOCK_GH_SLEEP:-0} != 0 ]] && sleep "$MOCK_GH_SLEEP"
if [[ $1 == api ]]; then
  printf '0 51 3\n2 50 1\n'
else
  if [[ ${MOCK_GH_EMPTY_ISSUES:-0} == 1 ]]; then
    exit 0
  fi
  printf '42\tOPEN\tTest issue\tbug\t2026-12-26\n'
fi
EOF
chmod +x "$mockbin/gh"

gh_count="$TMP/gh.count"
out_a1=$(PATH="$mockbin:$PATH" MOCK_GH_COUNT="$gh_count" GH_HOST=test.local "$SCRIPT" --author)
out_a2=$(PATH="$mockbin:$PATH" MOCK_GH_COUNT="$gh_count" GH_HOST=test.local "$SCRIPT" --author)
[[ $out_a1 == "$out_a2" ]] || fail "--author warm cache output mismatch"
[[ $(<"$gh_count") == "1" ]] || fail "--author warm cache invoked gh $(<"$gh_count") times (expected 1)"
ok "--author TTL cache hit (1 gh call for 2 runs)"

# Failed gh call must not poison cache
rm -f "$gh_count"
PATH="$mockbin:$PATH" MOCK_GH_COUNT="$gh_count" MOCK_GH_FAIL=1 GH_HOST=fail.local "$SCRIPT" --author >/dev/null
PATH="$mockbin:$PATH" MOCK_GH_COUNT="$gh_count" MOCK_GH_FAIL=0 GH_HOST=fail.local "$SCRIPT" --author >/dev/null
[[ $(<"$gh_count") == "2" ]] || fail "failed --author call poisoned cache"
ok "--author failure does not poison cache"

# 10. --show-issues skips gh entirely on local-only repo (no remote)
rm -f "$gh_count"
(cd "$repo" && PATH="$mockbin:$PATH" MOCK_GH_COUNT="$gh_count" "$SCRIPT" --show-issues >/dev/null)
[[ ! -e $gh_count ]] || fail "local-only --show-issues spawned gh!"
ok "--show-issues skips gh on remote-less repo (0 forks)"

# 11. --show-issues caches both populated and empty issue lists when remote exists
git -C "$repo" remote add origin "https://github.com/example/test-repo.git"
rm -f "$gh_count"
out_i1=$(cd "$repo" && PATH="$mockbin:$PATH" MOCK_GH_COUNT="$gh_count" GH_HOST=test.local "$SCRIPT" --show-issues)
out_i2=$(cd "$repo" && PATH="$mockbin:$PATH" MOCK_GH_COUNT="$gh_count" GH_HOST=test.local "$SCRIPT" --show-issues)
[[ $out_i1 == "$out_i2" && $out_i1 == *"Test issue"* ]] || fail "--show-issues output mismatch"
[[ $(<"$gh_count") == "1" ]] || fail "--show-issues warm cache invoked gh $(<"$gh_count") times"
ok "--show-issues TTL cache hit"

rm -f "$gh_count"
out_e1=$(cd "$repo" && PATH="$mockbin:$PATH" MOCK_GH_COUNT="$gh_count" MOCK_GH_EMPTY_ISSUES=1 GH_HOST=empty.local "$SCRIPT" --show-issues)
out_e2=$(cd "$repo" && PATH="$mockbin:$PATH" MOCK_GH_COUNT="$gh_count" MOCK_GH_EMPTY_ISSUES=1 GH_HOST=empty.local "$SCRIPT" --show-issues)
[[ $out_e1 == "$out_e2" && $(<"$gh_count") == "1" ]] || fail "--show-issues empty list not cached"
ok "--show-issues caches empty open-issue list"

# 12. --show-todos excludes vendor, node_modules, and lockfiles
mkdir -p "$repo/vendor" "$repo/node_modules"
printf '// TODO: keep me\n' > "$repo/src.js"
printf '// TODO: vendor skip\n' > "$repo/vendor/v.js"
printf '// TODO: nm skip\n' > "$repo/node_modules/n.js"
printf '{"todo": "TODO: lockfile skip"}\n' > "$repo/package-lock.json"
out_t=$(cd "$repo" && "$SCRIPT" --show-todos)
[[ $out_t == *"keep me"* ]] || fail "--show-todos missed src.js"
[[ $out_t != *"vendor skip"* && $out_t != *"nm skip"* && $out_t != *"lockfile skip"* ]] || fail "--show-todos leaked excluded file"
ok "--show-todos excludes vendor/node_modules/lockfiles"

# 13. Parallel cold --author --show-issues --show-todos deterministic order
rm -f "$gh_count"
out_combo=$(cd "$repo" && PATH="$mockbin:$PATH" MOCK_GH_COUNT="$gh_count" MOCK_GH_SLEEP=0.05 GH_HOST=combo.local "$SCRIPT" --author --show-issues --show-todos)
line8=$(printf '%s\n' "$out_combo" | sed -n '8p')
[[ $line8 == *"Test issue"* ]] || fail "combo ordering broken (line 8: $line8)"
[[ $out_combo == *"keep me"* ]] || fail "combo missing todos"
[[ $(<"$gh_count") == "2" ]] || fail "combo expected 2 gh calls, got $(<"$gh_count")"
ok "parallel --author --show-issues --show-todos deterministic ordering"

printf '\nALL %d TESTS PASSED\n' "$PASS"
