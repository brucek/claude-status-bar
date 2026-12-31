#!/usr/bin/env python3
"""Take threads that were resolved in the Claude app off the menu bar's lists.

The app can't see a thread that a person resolved by hand, so pass the ids of the resolved threads:

    scripts/hide-resolved.py [--dry-run] cmsg_... cmsg_...

This does the same as right-clicking the rows: a thread comes back when it is active again.
"""
import glob, json, os, re, subprocess, sys

DOMAIN = "com.local.claudestatusbar"
HOME = os.path.expanduser("~")
LINK = re.compile(r"\[project thread\]\(https://claude\.ai/code/project/chan_\w+\?thread=(cmsg_\w+)\)")


def thread_of(session):
    """The thread a session belongs to, from the instructions saved in its transcript."""
    if not re.fullmatch(r"[A-Za-z0-9-]{1,64}", session):
        return None
    for path in glob.glob(f"{HOME}/.claude/projects/*/{session}.jsonl"):
        try:
            with open(path, errors="replace") as f:
                for line in f:
                    if '"prompt_snapshot"' not in line:
                        continue
                    try:
                        o = json.loads(line)
                        a = o.get("attachment") or {}
                        if o.get("type") != "attachment" or o.get("isSidechain") or a.get("type") != "prompt_snapshot":
                            continue
                        for text in a.get("systemPrompt") or []:
                            m = LINK.search(text)
                            if m:
                                return m.group(1)
                    except (ValueError, TypeError, AttributeError):
                        continue  # not a record this script knows
        except OSError:
            continue
    return None


def main():
    args = sys.argv[1:]
    dry = "--dry-run" in args
    wanted = {a for a in args if a != "--dry-run"}
    if not wanted or not all(re.fullmatch(r"cmsg_\w+", w) for w in wanted):
        sys.exit(__doc__)
    hidden = 0
    for path in glob.glob(f"{HOME}/Library/Application Support/Claude/claude-code-sessions/*/*/local_*.json"):
        try:
            with open(path) as f:
                d = json.load(f)
        except (OSError, ValueError):
            continue
        local = d.get("sessionId") or ""
        if d.get("isArchived") or not (d.get("remoteControlSpawn") or {}).get("projectThreadChild"):
            continue
        if not re.fullmatch(r"local_[A-Za-z0-9-]+", local) or thread_of(d.get("cliSessionId") or "") not in wanted:
            continue
        hidden += 1
        print(("would hide: " if dry else "hidden: ") + (d.get("title") or local))
        if not dry:
            # Must equal the app's own activity time exactly, so not `defaults -float`, which rounds it.
            at = (d.get("lastActivityAt") or 0) / 1000
            subprocess.run(["defaults", "write", DOMAIN, "hiddenWaiting", "-dict-add", local, f"<real>{at!r}</real>"], check=True)
    print(f"{hidden} session(s) for {len(wanted)} thread(s)")


if __name__ == "__main__":
    main()
