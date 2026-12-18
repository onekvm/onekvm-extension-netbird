#!/usr/bin/env python3
"""Check and optionally update the pinned NetBird client release."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from urllib.request import Request, urlopen


ROOT = Path(__file__).resolve().parents[1]
RECIPES = ROOT / "oe-recipes/recipes-onekvm/netbird"
PREFIX = "onekvm-extension-netbird_"
UPSTREAM_REPO = "https://github.com/netbirdio/netbird.git"
UPSTREAM_API = "https://api.github.com/repos/netbirdio/netbird/releases/latest"
TAG_PREFIX = "v"
VERSION_RE = re.compile(r"^\d+\.\d+\.\d+$")
REVISION_RE = re.compile(r'^SRCREV_upstream\s*=\s*"([0-9a-f]{40})"\s*$', re.MULTILINE)


def latest_version() -> str:
    override = os.environ.get("UPSTREAM_VERSION")
    if override:
        return override.removeprefix(TAG_PREFIX)
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "onekvm-netbird-version-check"}
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    with urlopen(Request(UPSTREAM_API, headers=headers), timeout=30) as response:
        tag = json.load(response).get("tag_name", "")
    version = tag.removeprefix(TAG_PREFIX)
    if not version:
        raise RuntimeError("GitHub did not return the latest NetBird tag")
    return version


def release_commit(version: str) -> str:
    override = os.environ.get("UPSTREAM_SRCREV")
    if override:
        return override
    tag = f"refs/tags/{TAG_PREFIX}{version}"
    result = subprocess.run(
        ["git", "ls-remote", UPSTREAM_REPO, tag, f"{tag}^{{}}"],
        check=True,
        capture_output=True,
        text=True,
    )
    refs = {line.split(maxsplit=1)[1]: line.split(maxsplit=1)[0] for line in result.stdout.splitlines()}
    return refs.get(f"{tag}^{{}}") or refs.get(tag) or _missing_tag(version)


def _missing_tag(version: str) -> str:
    raise RuntimeError(f"NetBird release tag {TAG_PREFIX}{version} was not found")


def current_state() -> tuple[str, str]:
    recipes = list(RECIPES.glob(f"{PREFIX}*.bb"))
    if len(recipes) != 1:
        raise RuntimeError(f"expected one NetBird recipe, found {len(recipes)}")
    recipe = recipes[0]
    version = recipe.stem.removeprefix(PREFIX)
    text = recipe.read_text()
    if not VERSION_RE.fullmatch(version) or re.search(r"(?m)^\s*PV\s*[:?+.]?=", text):
        raise RuntimeError("the NetBird recipe must derive PV from its versioned filename")
    revisions = REVISION_RE.findall(text)
    if len(revisions) != 1:
        raise RuntimeError("expected one pinned NetBird source revision")
    return version, revisions[0]


def set_github_output(name: str, value: str) -> None:
    output_path = os.environ.get("GITHUB_OUTPUT")
    if output_path:
        with open(output_path, "a", encoding="utf-8") as output:
            output.write(f"{name}={value}\n")


def update(current: str, version: str, commit: str) -> None:
    recipe = RECIPES / f"{PREFIX}{current}.bb"
    text = recipe.read_text()
    match = REVISION_RE.search(text)
    if not match:
        raise RuntimeError("missing NetBird source revision")
    recipe.write_text(text[:match.start(1)] + commit + text[match.end(1):])
    if current != version:
        recipe.rename(RECIPES / f"{PREFIX}{version}.bb")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--print-version", action="store_true", help="print the local version without using the network")
    mode.add_argument("--pinned", action="store_true", help="verify the pinned release tag in CI")
    mode.add_argument("--update", action="store_true", help="update the recipe before checking")
    args = parser.parse_args()

    current, current_commit = current_state()
    if args.print_version:
        print(current)
        return 0
    latest = current if args.pinned else latest_version()
    if not VERSION_RE.fullmatch(latest):
        raise RuntimeError(f"unsupported NetBird version {latest!r}")
    commit = release_commit(latest)
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise RuntimeError("invalid NetBird source revision")

    problems = []
    if current != latest:
        problems.append(f"version is {current}, expected {latest}")
    if current_commit != commit:
        problems.append(f"SRCREV_upstream is {current_commit}, expected {commit}")
    if problems and args.update:
        if tuple(map(int, current.split("."))) > tuple(map(int, latest.split("."))):
            raise RuntimeError(f"refusing to downgrade NetBird from {current} to {latest}")
        update(current, latest, commit)
        current, current_commit = current_state()
        problems = [] if current == latest and current_commit == commit else ["updated fields did not verify"]

    print(f"NetBird release: {latest} ({commit})")
    print(f"Pinned client: {current} ({current_commit})")
    set_github_output("version", latest)
    if problems:
        for problem in problems:
            print(f"ERROR: {problem}", file=sys.stderr)
        return 1
    print("NetBird and its pinned source revision are in sync.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        raise SystemExit(1)
