#!/usr/bin/env python3
"""Reuse the results of identical TLC configurations from a checked CI run."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


ARTIFACT = "tlc-results-v1"


def run(*args, cwd=None):
    return subprocess.check_output(args, cwd=cwd, text=True)


def matrix(root, mode, configurations=None):
    if configurations == []:
        return []
    args = ["make", "-s", "ci-matrix", f"MODE={mode}"]
    if configurations is not None:
        args.append(f"CFGS={' '.join(configurations)}")
    return json.loads(run(*args, cwd=root))


def imports(source):
    # Block comments can nest. In a block, only its delimiters matter.
    token = re.compile(r'\\\*[^\n]*|"[^"\\]*(?:\\.[^"\\]*)*"|\(\*|\w+|[^\s]')
    delimiter = re.compile(r"\(\*|\*\)")
    tokens = []
    depth = 0
    position = 0
    while match := (delimiter if depth else token).search(source, position):
        position = match.end()
        word = match.group()
        if word == "(*":
            depth += 1
        elif depth:
            if word == "*)":
                depth -= 1
        elif not word.startswith("\\*"):
            tokens.append(word)
    if depth:
        raise ValueError("An open block comment prevents TLC dependency detection")
    return re.findall(r"\b(?:EXTENDS|INSTANCE) (\w+(?: , \w+)*)", " ".join(tokens))


def fingerprints(root, entries):
    modules = {}
    for path in sorted((root / "tla-plus").rglob("*.tla")):
        if path.stem in modules:
            raise ValueError(f"Duplicate module name: {path.stem}")
        modules[path.stem] = path

    dependencies = {}
    for name, path in modules.items():
        dependencies[name] = {
            imported
            for names in imports(path.read_text())
            for imported in names.split(" , ")
            if imported in modules
        }

    def inputs(name):
        pending = [name]
        visited = set()
        while pending:
            current = pending.pop()
            if current not in visited:
                visited.add(current)
                pending.extend(dependencies[current])
        return sorted(modules[module] for module in visited)

    # Hash the TLC version, shared execution options, and each imported module.
    # Hash by configuration, so a change in job grouping can reuse the result.
    common = [
        root / "hack/tlc.sh",
        root / ".github/actions/tlc/action.yml",
        root / "Makefile",
    ]
    contents = {
        file: hashlib.sha256(file.read_bytes()).digest()
        for file in [*common, *modules.values()]
    }
    result = {}
    for entry in entries:
        for config in entry["cfgs"].split():
            path = root / config
            module = path.name.split(".", 1)[0]
            key = hashlib.sha256(str(entry["jobs"]).encode())
            key.update(path.read_bytes())
            for file in [*common, *inputs(module)]:
                key.update(str(file.relative_to(root)).encode())
                key.update(contents[file])
            result[config] = key.hexdigest()
    return result


def trusted_runs(repo):
    owner = repo.split("/")[0].lower()
    data = json.loads(run(
        "gh", "api",
        f"repos/{repo}/actions/workflows/check.yml/runs?status=success&per_page=30",
    ))
    for item in data["workflow_runs"]:
        if (item.get("head_repository") or {}).get("full_name") != repo:
            continue
        if item["head_branch"] == "main" and item["event"] in {"push", "schedule"}:
            yield item["id"]
        elif (item["event"] == "workflow_dispatch"
              and item["head_branch"].startswith("ci/")
              and item["actor"]["login"].lower() == owner
              and item["triggering_actor"]["login"].lower() == owner):
            yield item["id"]


def load_results(repo, directory):
    artifacts = json.loads(run(
        "gh", "api", f"repos/{repo}/actions/artifacts?name={ARTIFACT}&per_page=100",
    ))
    available = {
        artifact["workflow_run"]["id"]
        for artifact in artifacts["artifacts"]
        if not artifact["expired"] and artifact["workflow_run"]
    }
    if not available:
        return []
    results = []
    for previous in trusted_runs(repo):
        if previous not in available:
            continue
        destination = directory / str(previous)
        process = subprocess.run(
            ["gh", "run", "download", str(previous), "--repo", repo,
             "--name", ARTIFACT, "--dir", str(destination)],
            capture_output=True,
        )
        if process.returncode == 0:
            try:
                manifest = json.loads((destination / "results.json").read_text())
                if not isinstance(manifest, dict):
                    raise ValueError("The manifest must be an object")
                results.append((previous, manifest))
            except (OSError, ValueError):
                print(f"Ignore the invalid TLC results from run {previous}.", file=sys.stderr)
        if len(results) >= 3:
            break
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["check", "full", "deep"])
    parser.add_argument("--cold", action="store_true")
    args = parser.parse_args()
    root = Path.cwd()
    entries = matrix(root, args.mode)
    current = fingerprints(root, entries)
    cached = set()
    if args.mode == "check" and not args.cold:
        with tempfile.TemporaryDirectory() as temp:
            try:
                for source, results in load_results(os.environ["GITHUB_REPOSITORY"], Path(temp)):
                    hits = {cfg for cfg, key in current.items() if results.get(cfg) == key}
                    print(f"Run {source} supplies {len(hits - cached)} TLC results.")
                    cached.update(hits)
            except (ValueError, KeyError, OSError, subprocess.SubprocessError) as error:
                print(f"Cannot reuse previous TLC results: {error}", file=sys.stderr)
    pending = sorted(current.keys() - cached)
    print(f"TLC configurations: {len(cached)} reused, {len(pending)} to run.")
    Path(os.environ["RUNNER_TEMP"], "results.json").write_text(json.dumps(current, sort_keys=True))
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print(f"mode={args.mode}", file=output)
        print(f"cfgs={json.dumps(matrix(root, args.mode, pending), separators=(',', ':'))}", file=output)


if __name__ == "__main__":
    main()
