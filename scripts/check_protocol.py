#!/usr/bin/env python3
"""Check the reviewed whatsmeow snapshot and ExWapp's advertised WhatsApp Web version."""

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
REVIEWED = "64f7de68a738bd9960b30bad8072fb460454f478"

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


def web_version(local, worker_file):
    revision = int(web_revision(worker_file))
    # During rollouts the same URL can still serve the previous build.
    # Never retry away a newer revision or fetch when using an offline file.
    if worker_file is None:
        pinned = int(local.rsplit(".", 1)[-1])
        for _ in range(2):
            if revision >= pinned:
                break
            print(f"Web revision {revision} is older than {pinned}. Rechecking.\n")
            revision = max(revision, int(web_revision(None)))
    return f"2.3000.{revision}"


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
    # whatsmeow's compiled default can lag its GetLatestVersion result.
    # The Git diff independently monitors changes to store/clientpayload.go.
    live = web_version(local, worker_file)
    print(f"ExWapp: `{local}`. WhatsApp Web: `{live}`. whatsmeow default: `{upstream}`.\n")
    if changes:
        print("Changed protocol files:\n\n```text")
        print(changes)
        print("```\n")
        if any(path.endswith(".proto") for path in changes.splitlines()):
            print(f"Regenerate schemas with `UPSTREAM_REF={candidate} scripts/update_wa_protos.sh`.\n")
        print(f"Review the upstream diff before setting `REVIEWED` to `{candidate}`.\n")
    if local != live:
        print(f"Confirm `{live}` on [WhatsApp Web](https://web.whatsapp.com/), then update "
              "`@default_client_version` and `@client_version_verified_on` in "
              "`lib/ex_wapp/config.ex`. Run `mix test test/noise_client_payload_test.exs`.")
    if changes or local != live:
        return 1
    print("The monitored files match the snapshot and ExWapp matches WhatsApp Web.")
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
