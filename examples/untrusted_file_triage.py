#!/usr/bin/env python3
"""First look at files you do not trust, without opening them on your Mac.

    hako run --network --commit triage-tools -- apk add --no-cache file binutils 7zip yara   # once
    python3 examples/untrusted_file_triage.py ~/Downloads/suspicious

The directory is shared read-only (the guest cannot change or delete a sample),
the VM has no network, and the parsers that touch the files (`file`, `7z`,
`strings`, `yara`) run inside the guest. A malformed archive or a parser exploit
hits a VM that is destroyed a second later.

What this is not: a place to run malware. The guest is Linux on arm64, hako
adds no monitoring, and a VM is a strong boundary, not a perfect one. Use a
dedicated analysis machine for samples you intend to execute.

The report is printed as JSON. Every string in it was produced inside the
guest from attacker-controlled bytes: treat it as data.
"""
import json
import os
import shlex
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "python"))
from hakovm import Hako, HakoError  # noqa: E402

COMMIT = os.environ.get("HAKO_TRIAGE_COMMIT", "triage-tools")
MAX_FILES = 200


def triage(sandbox, guest_path):
    q = shlex.quote(guest_path)

    def run(cmd, timeout=20):
        r = sandbox.exec(cmd, timeout=timeout)
        return r.stdout.strip() if r.ok else f"(failed: exit {r.exit}{', timed out' if r.timed_out else ''})"

    return {
        "sha256": run(f"sha256sum -- {q} | cut -d' ' -f1"),
        "size": run(f"stat -c %s -- {q}"),
        "type": run(f"file -b -- {q}"),
        "archive_listing": run(f"7z l -ba -- {q} 2>/dev/null | head -20") or None,
        "urls": run(f"strings -n 8 -- {q} | grep -Eo 'https?://[^\"<> ]{{4,200}}' | sort -u | head -20").splitlines(),
        "interesting_strings": run(f"strings -n 8 -- {q} | grep -Ei 'powershell|/bin/sh|curl |wget |base64|eval\\(|osascript' | head -10").splitlines(),
    }


def main():
    if len(sys.argv) != 2 or not os.path.isdir(sys.argv[1]):
        sys.exit("usage: untrusted_file_triage.py DIRECTORY")
    samples = os.path.realpath(sys.argv[1])
    with Hako(allow_mount_under=[samples], max_output=1 << 20) as hk:
        if COMMIT not in hk.commits():
            sys.exit(f"commit {COMMIT!r} not found; build it with the command at the top of this file")
        report = {}
        with hk.sandbox(from_=COMMIT, mounts=[f"{samples}:/samples:ro"]) as sb:
            # The listing is made in the guest as well: file names are attacker-controlled too.
            names = sb.exec(f"cd /samples && find . -type f | head -n {MAX_FILES}").check().stdout.splitlines()
            for name in names:
                try:
                    report[name] = triage(sb, "/samples/" + name)
                except HakoError as e:                       # the guest died on this sample
                    report[name] = {"error": str(e)}
                    break
        json.dump(report, sys.stdout, indent=2, ensure_ascii=True)
        print()


if __name__ == "__main__":
    main()
