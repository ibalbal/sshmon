"""Prune completed test-all runs, counting the newly created run in the limit."""

import os
import re
import shutil
import sys
from pathlib import Path


def _ignore_missing(_func, _path, exc_info):
    # Another gate may have removed this entry. Continue with its siblings.
    error = exc_info[1]
    if not isinstance(error, FileNotFoundError):
        raise error


def prune_runs(base: Path) -> None:
    keep = os.environ.get("TEST_ALL_KEEP_RUNS", "10")
    if not re.fullmatch(r"[0-9]+", keep):
        raise SystemExit("TEST_ALL_KEEP_RUNS must be a non-negative integer")
    if base.is_symlink():
        raise SystemExit(f"Refusing to prune a symlink: {base}")

    runs = []
    for path in base.iterdir():
        match = re.fullmatch(r"([0-9]{8}-[0-9]{6})-([1-9][0-9]{0,9})", path.name)
        if match and not path.is_symlink() and path.is_dir():
            runs.append((match[1], int(match[2]), path))

    # Only a missing process proves the run is stale. Keep inaccessible PIDs.
    for _, pid, path in sorted(runs, reverse=True)[int(keep):]:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            shutil.rmtree(path, onerror=_ignore_missing)
        except (PermissionError, OverflowError):
            continue


if __name__ == "__main__":
    prune_runs(Path(sys.argv[1]))
