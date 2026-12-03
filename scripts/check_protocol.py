#!/usr/bin/env python3
"""Compare the reviewed whatsmeow snapshot and ExWapp client version with upstream main."""

import argparse
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[1]
UPSTREAM = "https://github.com/tulir/whatsmeow"
WEB_WORKER = "https://web.whatsapp.com/sw.js"
REVIEWED_WEB_REVISION = "1057118016"
REVIEWED = "f9f3b1a41006e943fb35f90a72958c2415ec9a9c"

# Upstream keeps most protocol handlers at the repository root.
PROTOCOL_PATHS = [
    ":(glob)proto/**/*.proto",
    "binary/token/",
    ":(glob)binary/*.go",
    ":(glob)socket/*.go",
    ":(glob)appstate/*.go",
    ":(glob)types/**/*.go",
    "store/clientpayload.go",
    ":(top,glob)*.go",
    ":(exclude,top)internals.go",
    ":(exclude,top)internals_generate.go",
    ":(exclude,glob)**/*_test.go",
]


def version(source, pattern, label):
    match = re.search(pattern, source, re.MULTILINE)
    if not match:
        raise ValueError(f"Could not read the {label} client version")
    return ".".join(str(int(part)) for part in match.groups())


def web_revision(local_file):
    if local_file:
        data = local_file.read_bytes()
    else:
        request = Request(WEB_WORKER, headers={"User-Agent": "Mozilla/5.0", "Sec-Fetch-Site": "none"})
        with urlopen(request, timeout=30) as response:
            data = response.read(16 * 1024 * 1024)
    match = re.search(rb'"client_revision\\?":\s*(\d+)', data)
    if not match:
        raise ValueError("Could not read client_revision in the WhatsApp Web service worker")
    return match[1].decode("ascii")


def check(repo, worker_file):
    with tempfile.TemporaryDirectory() as directory:

        def git(*args):
            return subprocess.check_output(
                ["git", "-C", directory, *args], text=True
            ).strip()

        git("init", "--quiet", "--bare")
        git(
            "fetch", "--quiet", "--depth=1", "--no-tags", repo,
            f"{REVIEWED}:refs/reviewed", "refs/heads/main:refs/candidate",
        )
        candidate = git("rev-parse", "refs/candidate")
        payload = git("show", "refs/candidate:store/clientpayload.go")
        changes = git(
            "diff", "--name-status", "refs/reviewed", "refs/candidate",
            "--", *PROTOCOL_PATHS,
        )

    upstream = version(
        payload,
        r"^var\s+waVersion\s*=\s*WAVersionContainer\{"
        r"\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*\}",
        "whatsmeow",
    )
    local = version(
        (ROOT / "lib/ex_wapp/config.ex").read_text(),
        r"^\s*@default_client_version\s+%\{\s*primary:\s*([\d_]+),"
        r"\s*secondary:\s*([\d_]+),\s*tertiary:\s*([\d_]+)\s*\}",
        "ExWapp",
    )
    print("## WhatsApp protocol check\n")
    url = f"{UPSTREAM}/compare/{REVIEWED}...{candidate}"
    print(f"[Compare {REVIEWED[:7]} with {candidate[:7]}]({url})\n")
    print(f"Client version in ExWapp: `{local}`. Upstream: `{upstream}`.\n")
    live = web_revision(worker_file)
    print(f"WhatsApp Web service-worker revision: `{live}` (reviewed `{REVIEWED_WEB_REVISION}`).\n")
    if changes:
        print("Changed protocol files:\n\n```text")
        print(changes)
        print("```")
    if changes or local != upstream or live != REVIEWED_WEB_REVISION:
        print("\nReview the changes before advancing the snapshot.")
        return 1
    print("The monitored protocol files and client version match.")
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--upstream", default=UPSTREAM, help="upstream Git repository or local mirror")
    parser.add_argument("--service-worker-file", type=Path, help="read a downloaded WhatsApp Web service worker")
    args = parser.parse_args()
    try:
        sys.exit(check(args.upstream, args.service_worker_file))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Protocol check could not complete: {error}", file=sys.stderr)
        sys.exit(2)
