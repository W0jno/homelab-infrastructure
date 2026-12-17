"""Off-site backup of the Immich library (Backblaze B2, restic): freshness and a real restore."""
import json
import time
from datetime import datetime, timedelta, timezone

import pytest

from lab import IMMICH, ssh

pytestmark = pytest.mark.live

MAX_AGE = timedelta(hours=26)  # daily timer + randomized delay
LIBRARY = "/mnt/photos/library"  # immich_upload_location
DUMPS = f"{LIBRARY}/backups"
ORIGINALS = ["upload", "library", "profile"]  # Immich folders with original files (thumbs/ are regenerated)


def latest_snapshot():
    out = ssh(IMMICH, "immich-backup snapshots --tag immich --latest 1 --json", timeout=120).stdout
    snaps = json.loads(out)
    assert snaps, "no restic snapshot in B2 yet: run `systemctl start immich-backup` on the Immich LXC"
    return snaps[-1]


def test_backup_timers_active():
    for unit in ("immich-backup.timer", "immich-backup-check.timer"):
        assert ssh(IMMICH, f"systemctl is-active {unit}").stdout.strip() == "active", unit


def test_last_backup_succeeded_and_is_recent():
    result = ssh(IMMICH, "systemctl show immich-backup.service -p Result --value").stdout.strip()
    assert result == "success", f"last run: {result}"
    taken = datetime.fromisoformat(latest_snapshot()["time"])
    assert datetime.now(timezone.utc) - taken < MAX_AGE, f"latest snapshot from {taken}"


def restore_and_verify(snap, target, sources):
    """Restore `sources` from a snapshot into `target` and check every file against the live copy.

    Returns (files compared, bytes restored, restore seconds). Files deleted since the snapshot are skipped.
    """
    includes = " ".join(f"--include {src}" for src in sources)
    start = time.monotonic()
    ssh(IMMICH, f"rm -rf {target} && immich-backup restore {snap['short_id']} --target {target} {includes}",
        timeout=3600)
    elapsed = time.monotonic() - start
    sums = f"{target}.sha256"
    # Checksums of the restored files, rewritten to the live paths; sha256sum -c then reads the live files.
    # .immich is Immich's mount-check marker, rewritten on every start, so it never matches the snapshot.
    compare = (f"cd {target} && find .{LIBRARY} -type f ! -name .immich -print0 | xargs -0 -r sha256sum"
               f" | while read -r sum f; do [ -f \"${{f#.}}\" ] && echo \"$sum  ${{f#.}}\"; done > {sums}"
               f" && if [ -s {sums} ]; then sha256sum -c --quiet {sums}; fi && wc -l < {sums}")
    try:
        compared = int(ssh(IMMICH, compare, timeout=1800).stdout.strip())
        size = int(ssh(IMMICH, f"du -sb {target} | cut -f1").stdout.strip())
    finally:
        ssh(IMMICH, f"rm -rf {target} {sums}", check=False)
    return compared, size, elapsed


def test_restore_db_dumps_from_b2(record):
    """Restore Immich's DB dumps from the latest snapshot and compare checksums with the originals."""
    snap = latest_snapshot()
    files, size, elapsed = restore_and_verify(snap, "/tmp/immich-restore-test", [DUMPS])
    assert files > 0, "restored snapshot contains no DB dump"
    record("immich_backup_restore", {"snapshot": snap["short_id"], "files": files,
                                     "bytes": size, "restore_s": round(elapsed, 1)})


def test_restore_photos_from_b2(record):
    """Restore the original photos (not thumbnails) from the latest snapshot and compare checksums."""
    snap = latest_snapshot()
    files, size, elapsed = restore_and_verify(snap, "/tmp/immich-restore-photos",
                                              [f"{LIBRARY}/{d}" for d in ORIGINALS])
    assert files > 0, "restored snapshot contains no original photo: is the Immich library empty?"
    record("immich_photo_restore", {"snapshot": snap["short_id"], "files": files,
                                    "bytes": size, "restore_s": round(elapsed, 1)})
