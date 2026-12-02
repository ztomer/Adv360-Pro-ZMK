#!/usr/bin/env python3
"""The ONE owner of the keymap-build stamp store (HS.ADV360PROZMK).

    keymap_stamps.py dir ROOT                  # the store's path for the repo at ROOT
    keymap_stamps.py lookup DIR KEY            # exit 0, print the stamp: KEY is GREEN
    keymap_stamps.py record DIR KEY WHEN BASE  # KEY built green at WHEN on BASE
    keymap_stamps.py newest DIR                # the newest green build: "WHEN BASE"
    keymap_stamps.py stage DIR PID             # the stage-dir prefix of a build at PID
    keymap_stamps.py reap DIR                  # remove the stage dirs of gone builds

tools/check_keymap_build.sh records a stamp per green build; tools/check_zmk_base.py
reads the newest to say which ZMK base the local image baked. Before this module the
format was a `printf` in one file and a `split()` in the other, a stamp was "any file
not ending .log or starting stage.", "newest" was the file mtime (a second store of
the time the stamp carries), and a build whose base read failed wrote "WHEN " -- which
the reader reported as "no keymap build stamp found". The states are named here, and
nothing else reads or writes them.

The states of one build key (16 hex: a hash of every file the firmware is built from):

    ABSENT  no stamp: never built, or every build failed (each leaves KEY.log, unread)
    GREEN   KEY holds "WHEN BASE": built green at WHEN (UTC, YYYY-MM-DDTHH:MMZ) on
            image base BASE, a 40-hex commit or "unknown" when the image could not say
    LEGACY  KEY holds "WHEN" alone: stamped before the base was recorded (2026-10-17
            to 19); read as GREEN with base "unknown", never written

    ABSENT -> GREEN   record, the only transition
    GREEN  -> GREEN   refused: a green key is never rebuilt, so a second record means
                      the cache was bypassed; the first stamp stands
    GREEN  -> ABSENT  none: a green verdict for an exact input set does not expire

A malformed record (a key, time or base outside those shapes) is refused and never
written; a file in the store named like a key that is not a stamp is an error when
read, never a silent skip.

A build also stages a copy of config/ in the store, `stage.PID.XXXXXX`, named for the
gate process that owns it (A360.STAGELEAK). The gate removes its own on every exit it
can trap; a build killed outright (SIGKILL, a power cut) cannot, so `reap` removes
every stage dir whose owner is no longer running, and names each one. A stage dir with
no PID in its name predates the naming and has no owner to ask: it is reaped. A live
owner's stage dir is never touched, so two gate runs sharing the store (an interactive
build and the pre-push gate's worktree) cannot pull a build's input out from under it.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys

KEY = re.compile(r"^[0-9a-f]{16}$")
WHEN = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}Z$")
BASE = re.compile(r"^(?:[0-9a-f]{40}|unknown)$")
STAGE = re.compile(r"^stage\.(?:(\d+)\.)?[^.]+$")
UNKNOWN = "unknown"
STORE = "keymap-build-stamps"
USAGE = (
    "usage: keymap_stamps.py dir ROOT | lookup DIR KEY | "
    "record DIR KEY WHEN BASE | newest DIR | stage DIR PID | reap DIR"
)


class StampError(ValueError):
    """A record or a stored stamp outside the legal shapes."""


def store_dir(root):
    """KEYMAP_BUILD_STAMPS, else the git common dir's store (every worktree's)."""
    override = os.environ.get("KEYMAP_BUILD_STAMPS")
    if override:
        return override
    common = subprocess.run(
        ["git", "-C", root, "rev-parse", "--path-format=absolute", "--git-common-dir"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()
    return os.path.join(common, STORE)


def parse(text, where):
    """(when, base) of one stamp's text; StampError when it is not a stamp."""
    fields = text.split()
    if len(fields) == 1:
        fields.append(UNKNOWN)  # LEGACY: read as GREEN with the base unknown
    if len(fields) != 2 or not WHEN.match(fields[0]) or not BASE.match(fields[1]):
        raise StampError(f"{where}: not a stamp ('WHEN BASE'): {text.strip()!r}")
    return fields[0], fields[1]


def _key(key):
    if not KEY.match(key):
        raise StampError(f"build key {key!r} is not 16 hex digits")
    return key


def lookup(store, key):
    """(when, base) when KEY is GREEN, None when it is ABSENT."""
    path = os.path.join(store, _key(key))
    if not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8") as handle:
        return parse(handle.read(), path)


def record(store, key, when, base):
    """ABSENT -> GREEN. Refuses a malformed record and a key already GREEN."""
    _key(key)
    if not WHEN.match(when):
        raise StampError(f"build time {when!r} is not YYYY-MM-DDTHH:MMZ")
    if not BASE.match(base):
        raise StampError(f"image base {base!r} is not a 40-hex commit or '{UNKNOWN}'")
    existing = lookup(store, key)
    if existing is not None:
        raise StampError(f"build key {key} is already green ({existing[0]})")
    os.makedirs(store, exist_ok=True)
    temp = os.path.join(store, f".{key}.tmp")
    with open(temp, "w", encoding="utf-8") as handle:
        handle.write(f"{when} {base}\n")
    os.replace(temp, os.path.join(store, key))


def newest(store):
    """(when, base) of the newest GREEN stamp by its own time, or None when empty."""
    names = os.listdir(store) if os.path.isdir(store) else []
    stamps = [lookup(store, name) for name in sorted(names) if KEY.match(name)]
    return max(stamps, default=None)


def stage_prefix(store, pid):
    """The mktemp template prefix for a stage dir owned by the gate process PID."""
    if not str(pid).isdigit():
        raise StampError(f"owner pid {pid!r} is not a process id")
    return os.path.join(store, f"stage.{pid}.")


def _alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True  # another user's process: running, so not ours to judge
    return True


def reap(store):
    """Remove every stage dir whose owner is gone; return their names, sorted."""
    names = os.listdir(store) if os.path.isdir(store) else []
    reaped = []
    for name in sorted(names):
        match = STAGE.match(name)
        path = os.path.join(store, name)
        if not match or not os.path.isdir(path):
            continue
        owner = match.group(1)
        if owner is not None and _alive(int(owner)):
            continue
        shutil.rmtree(path)
        reaped.append(name)
    return reaped


def main(argv):
    command, args = (argv[1], argv[2:]) if len(argv) > 1 else ("", [])
    arity = {"dir": 1, "lookup": 2, "record": 4, "newest": 1, "stage": 2, "reap": 1}
    if arity.get(command) != len(args):
        print(USAGE, file=sys.stderr)
        return 2
    try:
        if command == "dir":
            print(store_dir(args[0]))
        elif command == "record":
            record(*args)
        elif command == "stage":
            print(stage_prefix(*args))
        elif command == "reap":
            for name in reap(args[0]):
                print(name)
        else:
            found = lookup(*args) if command == "lookup" else newest(*args)
            if found is None:
                return 1
            print(*found)
    except StampError as error:
        print(f"keymap stamps: {error}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
