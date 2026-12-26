# CHANGELOG

## 1.0.4

- [x] Pure-bash XDG cache with exact `HEAD` OID invalidation for local git heatmaps (normal repos, worktrees, bare repos, `packed-refs`) and TTL caching for `--author` / `--show-issues` (`--no-cache` opt-out)
- [x] Pure-bash `.git/config` remote pre-check skips spawning `gh issue list` on remote-less local repos
- [x] Parallel cold multi-flag execution overlaps `gh` network calls with local `git log` and `--show-todos` `rg` scans while preserving deterministic output order
- [x] Fast local path: single `git log --pretty=tformat:%at` streamed into POSIX `awk` with RLE ANSI output
- [x] Pure-bash git repo detection with zero-fork early exit on non-git directories (`cd` hooks)
- [x] Zero-fork Bash `printf %T` clock math and `$COLUMNS` reuse (with Bash 3.2 / `tput` fallbacks)
- [x] Sliding-window week columns (correct across year boundaries and local timezones)
- [x] `--author` streams one GitHub GraphQL contribution-calendar call directly into `awk`
- [x] `--author` works even inside a git repo when explicitly passed
- [x] `--show-todos` streams line-by-line without `-U` full-file buffering, fixes top-level exclude globs, and skips lockfiles
- [x] Fast self-contained test suite (`scripts/test.sh`) and interleaved `git fast-import` benchmark harness (`scripts/bench.sh`)
- [x] Portable POSIX `awk` + Bash 3.2+ support (Linux + macOS)

## 1.0.3

- [x] Added --author flag back to protect cd from slowing down
- [x] wrapped regex pattern fot todos in word boundaries to be less greedy
- [x] Added more glob excludes to cleanup todos

## 1.0.2

- [x] Fixed issue with dates that have a time component
- [x] Added max-width behavior if terminal width is less than 52
- [x] Fixed issue with gh api contributions
- [x] Removed --author option
- [x] Added feature to show logged in user's commits when not inside a git repo

## 1.0.1

- [x] Moved direcorty is repo or in git repo check to the top of the script as a variable
- [x] Added options to show issues and todos
- [x] Added option to change date range from 52 week to full width or this year
- [x] Added option to show all authorized gh cli user commits when not inside a git repo

## ROADMAP

- [ ] Add color options / dim empty cells more clearly
- [ ] Create a release for 1.0.4
