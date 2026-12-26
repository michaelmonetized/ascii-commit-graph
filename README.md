# Show a graph of your commits V1.0.4

This is a command line tool to show a graph of your commits as ascii art.
![ascii-commit-graph-screenshot](https://raw.githubusercontent.com/michaelmonetized/ascii-commit-graph/master/screenshot.png)

## To Do

- [ ] Merge with rc
- [ ] Create a release

## Dependencies

- [gh](https://github.com/cli/cli) _optional for showing issues with `--show-issues`_
- [rg](https://github.com/BurntSushi/ripgrep) _optional for showing todos with `--show-todos`_

## Installation

1 clone into ~/bin/

```bash
git clone https://github.com/michael-k/ascii-commit-graph.git ~/bin/ascii-commit-graph
```

2 add write permissions

```bash
chmod +x ~/bin/ascii-commit-graph/ascii-commit-graph.sh
```

3 create a symlink to /usr/local/bin/

```bash
sudo ln -s ~/bin/ascii-commit-graph/ascii-commit-graph.sh /usr/local/bin/ascii-commit-graph
```

## Usage

### Show all commits for the last 52 weeks

```bash
ascii-commit-graph
```

![ascii-commit-graph-example](https://raw.githubusercontent.com/michaelmonetized/ascii-commit-graph/master/screenshot.png)

### Show only columns for the current year

```bash
ascii-commit-graph --this-year
```

### Show commit history full-width

[x] maybe make this a rule on the default behavior if tput cols is less than 52

```bash
ascii-commit-graph --full-width
```

## Extra

### Add to your .bashrc zoxide config

```bash
zcd() {
  if [ "$#" -eq 0 ]; then
    z
  else
    z "$@"
  fi

  # Pass COLUMNS to skip spawning tput on every cd; keep --show-issues / --show-todos opt-in
  COLUMNS=$COLUMNS ascii-commit-graph --full-width
}

alias cd="zcd"

eval "$(zoxide init zsh)"
```

## Bonus new features for gh users

### Author contribution history

Shows your GitHub contribution calendar (one API call via `gh`). Works inside or outside a git repo.

```bash
ascii-commit-graph --author
```

### Show issues

```bash
ascii-commit-graph --show-issues
```

runs `gh issue list` and shows the issues in the current directory.

### Show todos (for rg users)

```bash
ascii-commit-graph --show-todos
```

runs `rg '\b(?:TODO|BUG|FIXME|ISSUE|HACK)\b|\[ \]|\[-\]' -g '!**/lib/**' -g '!**/node_modules/**' -g '!**/vendor/**' -g '!*.map' -g '!*.min.*' -g '!**/extensions/**' -g '!package-lock.json' -g '!pnpm-lock.yaml' -g '!yarn.lock' -g '!bun.lock' -g '!Cargo.lock' -N --color=always .` and shows the todos found in the current directory's files.

### Caching & bypassing cache

To keep shell hooks and repeated invocations fast, rendered output is cached in `${XDG_CACHE_HOME:-$HOME/.cache}/ascii-commit-graph` using pure Bash (zero external forks on cache hits):

- **Local git heatmap**: keyed by `HEAD` commit SHA + day + timezone + width (exact invalidation on every commit/checkout/rebase).
- **`--author` / `--show-issues`**: TTL-cached (defaults: `300s` for `--author`, `120s` for `--show-issues`). Remote-less local repos skip `gh issue list` automatically.
- **Parallel cold multi-flag runs**: when a cold `gh` call runs alongside local git or `--show-todos`, stages execute concurrently and print in deterministic order (`heatmap` -> `issues` -> `todos`).

```bash
# Force fresh fetch (skip cache read/write)
ascii-commit-graph --author --no-cache

# Override TTLs or cache directory
ASCII_COMMIT_GRAPH_CACHE_TTL=600 ascii-commit-graph --author
ASCII_COMMIT_GRAPH_ISSUES_CACHE_TTL=60 ascii-commit-graph --show-issues
ASCII_COMMIT_GRAPH_NO_CACHE=1 ascii-commit-graph
```

## Development & Benchmarking

```bash
./scripts/test.sh            # Fast self-contained verification suite (~1s)
./scripts/bench.sh HEAD~1    # Interleaved before/after benchmark with 10k-commit fast-import fixture
```

Made with ❤️ by [Michael Hurley D/B/A Hustle Launch](https://www.michaelchurley.com)
![hustle-launch-animated](https://github.com/michaelmonetized/ascii-commit-graph/assets/162010215/da2f7c1e-d0b9-48d6-b913-df3c6f40d8c0)
