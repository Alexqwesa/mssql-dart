"""Finish a prepared release without updating a tag or replacing an asset."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def ensure_tag(tag, sha):
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError(f"Invalid release tag {tag}")
    if run("git", "rev-parse", "HEAD") != sha:
        raise ValueError("Checkout differs from the prepared commit")
    ref = f"refs/tags/{tag}"
    if run("git", "ls-remote", "--refs", "origin", ref):
        run("git", "fetch", "origin", ref)
        if run("git", "rev-parse", "FETCH_HEAD^{commit}") != sha:
            raise ValueError(f"{tag} already points to another commit")
    else:
        run("git", "-c", "user.name=github-actions[bot]", "-c",
            "user.email=41898282+github-actions[bot]@users.noreply.github.com",
            "tag", "-a", tag, "-m", f"Release {tag}", sha)
        run("git", "push", "origin", ref)


def missing_assets(release, expected):
    missing = dict(expected)
    for asset in release["assets"]:
        name = asset["name"]
        if name not in missing or asset["digest"] != missing.pop(name):
            raise ValueError(f"Unexpected or mismatched release asset: {name}")
    if missing and not release["isDraft"]:
        raise ValueError("Published release is missing prepared assets")
    return missing


def upload(tag, directory):
    archives = [directory / f"mssql-tls-{platform}.zip" for platform in
                ("linux-x64", "windows-x64", "android", "macos", "ios")]
    expected = {p.name: "sha256:" + hashlib.sha256(p.read_bytes()).hexdigest()
                for p in archives}

    def view():
        return json.loads(run("gh", "release", "view", tag,
                              "--json", "isDraft,assets"))

    # Listing includes drafts for the authenticated release job. A failed API
    # request stops the job before any change to the release.
    tags = run("gh", "api", "--paginate", "repos/{owner}/{repo}/releases?per_page=100",
               "--jq", ".[].tag_name").splitlines()
    if tag not in tags:
        run("gh", "release", "create", tag, "--verify-tag", "--draft", "--generate-notes")
    release = view()
    for name in missing_assets(release, expected):
        run("gh", "release", "upload", tag, str(directory / name))
    if release["isDraft"]:
        if missing_assets(view(), expected):
            raise ValueError("Draft is still missing prepared assets")
        run("gh", "release", "edit", tag, "--draft=false")


if __name__ == "__main__":
    tag, sha = os.environ["TAG"], os.environ["SHA"]
    if sys.argv[1] == "tag":
        ensure_tag(tag, sha)
    elif sys.argv[1] == "upload":
        upload(tag, Path("release-binaries"))
    else:
        sys.exit("Expected tag or upload")
