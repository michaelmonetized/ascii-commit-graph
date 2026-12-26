#!/usr/bin/env bash
# Interleaved before/after benchmark harness for ascii-commit-graph.sh.
# Usage: ./scripts/bench.sh [base_git_ref]   (default: HEAD~1)
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
BASE_REF=${1:-HEAD~1}

python3 - "$ROOT_DIR" "$BASE_REF" <<'PY'
import os, resource, shutil, statistics, subprocess, sys, tempfile, time

root, base_ref = sys.argv[1], sys.argv[2]
new_script = os.path.join(root, "ascii-commit-graph.sh")
tmp = tempfile.mkdtemp(prefix="acg-bench-")
old_script = os.path.join(tmp, "base.sh")
cache_dir = os.path.join(tmp, "cache")
os.makedirs(cache_dir)

try:
    with open(old_script, "wb") as f:
        subprocess.run(["git", "show", f"{base_ref}:ascii-commit-graph.sh"], cwd=root, stdout=f, check=True)
    os.chmod(old_script, 0o755)

    def run_timed(cmd, cwd, env):
        r0 = resource.getrusage(resource.RUSAGE_CHILDREN)
        t0 = time.perf_counter()
        p = subprocess.run(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        wall = (time.perf_counter() - t0) * 1000
        r1 = resource.getrusage(resource.RUSAGE_CHILDREN)
        cpu = ((r1.ru_utime - r0.ru_utime) + (r1.ru_stime - r0.ru_stime)) * 1000
        return wall, cpu, p

    # Synthetic 10,000-commit repo via git fast-import (~0.3s vs ~30s git commit loop)
    repo10k = os.path.join(tmp, "repo10k")
    os.makedirs(repo10k)
    subprocess.run(["git", "init", "-q", "-b", "main"], cwd=repo10k, check=True)
    now = int(time.time())
    t_fi = time.perf_counter()
    fi = subprocess.Popen(["git", "fast-import", "--quiet"], cwd=repo10k, stdin=subprocess.PIPE)
    chunks = []
    for i in range(10000):
        ts = now - int((10000 - i) * 3000)
        chunks.append(
            f"commit refs/heads/main\nmark :{i+1}\n"
            f"author Bench <b@example.com> {ts} +0000\n"
            f"committer Bench <b@example.com> {ts} +0000\n"
            f"data 3\nc{i%10}\n"
        )
        if i > 0:
            chunks.append(f"from :{i}\n")
    fi.communicate("".join(chunks).encode())
    assert fi.returncode == 0
    print(f"Benchmarking HEAD vs {base_ref} (10k fast-import fixture built in {(time.perf_counter()-t_fi)*1000:.0f}ms)\n")

    # Mock gh with 200ms network latency for deterministic offline network benchmarks
    mockbin = os.path.join(tmp, "mockbin")
    os.makedirs(mockbin)
    with open(os.path.join(mockbin, "gh"), "w") as f:
        f.write(
            '#!/usr/bin/env bash\n'
            'sleep 0.2\n'
            'if [[ $1 == api ]]; then printf "0 51 3\\n2 50 1\\n"; '
            'else printf "42\\tOPEN\\tBench issue\\tbug\\t2026-12-26\\n"; fi\n'
        )
    os.chmod(os.path.join(mockbin, "gh"), 0o755)

    def interleave(label, args, cwd=root, extra_env=None, runs=9, warm_new=True):
        env = os.environ.copy()
        env["COLUMNS"] = "120"
        env["ASCII_COMMIT_GRAPH_CACHE_DIR"] = cache_dir
        if extra_env:
            env.update(extra_env)
        if warm_new:
            run_timed([new_script] + args, cwd, env)
        ow, oc, nw, nc = [], [], [], []
        for i in range(runs):
            e_old = env.copy()
            e_new = env.copy()
            if not warm_new:
                e_old["ASCII_COMMIT_GRAPH_CACHE_DIR"] = os.path.join(tmp, f"co_{label}_{i}")
                e_new["ASCII_COMMIT_GRAPH_CACHE_DIR"] = os.path.join(tmp, f"cn_{label}_{i}")
            w, c, _ = run_timed([old_script] + args, cwd, e_old)
            ow.append(w); oc.append(c)
            w, c, _ = run_timed([new_script] + args, cwd, e_new)
            nw.append(w); nc.append(c)
        omw, nmw = statistics.median(ow), statistics.median(nw)
        omc, nmc = statistics.median(oc), statistics.median(nc)
        print(f"{label:42s} | wall: {omw:7.2f}ms -> {nmw:6.2f}ms ({omw/max(nmw,0.01):5.1f}x) | CPU: {omc:6.2f}ms -> {nmc:5.2f}ms ({omc/max(nmc,0.01):4.1f}x)")

    mock_env = {"PATH": mockbin + ":" + os.environ["PATH"], "GH_HOST": "bench.local"}
    interleave("non-git (/tmp)", [], cwd="/tmp", runs=11)
    interleave("small repo (warm)", [], cwd=root, runs=11)
    interleave("10k-commit repo (warm)", [], cwd=repo10k, runs=9)
    interleave("local-only --show-issues (200ms mock)", ["--show-issues"], cwd=repo10k, extra_env=mock_env, runs=5)
    interleave("--author warm (200ms mock gh)", ["--author"], cwd=root, extra_env=mock_env, runs=5)
    interleave("--show-issues warm (200ms mock gh)", ["--show-issues"], cwd=root, extra_env=mock_env, runs=5)
    interleave("cold --author --show-issues --show-todos", ["--author", "--show-issues", "--show-todos"], cwd=root, extra_env=mock_env, runs=5, warm_new=False)
finally:
    shutil.rmtree(tmp, ignore_errors=True)
PY
