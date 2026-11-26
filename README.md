# Android-MTP-Backup

Incremental USB-MTP backup of your Android phone's shared storage to plain
files on Linux — no root, no deletion. Backs up Android phone shared storage
to a local folder over USB **MTP** (gvfs). Uses `rsync` for re-syncs so only
changed or new files are transferred on subsequent runs — older backups are
never deleted.

## Features

- **Incremental by default** — re-running only copies files that changed or
  are new (rsync with `--modify-window=2` to tolerate MTP's 2 s timestamp
  granularity).
- **Safe against loss** — the script never deletes files from earlier backups;
  if a phone file is removed, the backup copy is kept.
- **Skips hidden files** and hidden directories (`.thumbnails`, `.nomedia`,
  etc.) at every level via `--exclude='.*'`.
- **Per-folder confirmation** — interactive `y/n/a` prompt before each folder;
  when stdin is not a terminal the prompt is skipped and every present folder
  is backed up (cron-friendly).
- **Disk-space protection** — a bounded `rsync --dry-run` estimates the bytes
  that *will* change; free space must cover that delta plus a 512 MiB floor,
  and a watchdog aborts mid-copy if the destination fills up.
- **Resilient transfers** — interrupted files resume via `--partial-dir`;
  transient rsync failures (20/23/24) are retried twice before a run is
  marked incomplete. Timeouts terminate the child with `--kill-after`.
- **Disconnect/timeout awareness** — aborts cleanly (with a distinct exit
  code) if the MTP mount is lost or a folder exceeds `PULL_TIMEOUT`.
- **Single-instance lock** — `flock` prevents two overlapping runs; signals
  terminate the active transfer and exit with the "aborted" code.
- **Run logs** — each run appends a summary to
  `backups/<device>/logs/backup.log` (rotating at 512 KiB) and keeps a
  detailed `run-<timestamp>.log` for the newest 20 runs. Colors and progress
  are emitted only on a terminal, so automated logs stay clean.

## Requirements

| Tool    | Purpose                                      | Package (Debian/Ubuntu)  |
| ------- | -------------------------------------------- | ------------------------ |
| bash    | script interpreter                           | bash                     |
| rsync   | incremental copy                             | rsync                    |
| timeout | per-folder transfer timeout                  | coreutils                |
| flock   | single-instance lock                         | util-linux               |
| gio     | activates the MTP mount when it is not yet running (part of glib) | libglib2.0-bin           |
| gvfs    | MTP mounts (`libmtp`, `gvfs-fuse`, backends) | gvfs-backends, gvfs-fuse |
| sha256sum | stable per-device directory IDs           | coreutils                |
| tee, mktemp | per-run logs and summary file           | coreutils                |

The phone must be connected in **File transfer (MTP)** mode (the USB
notification on the phone). On first connect, approve the
"Allow access to phone data?" dialog on the device.

## Usage

```bash
./android-mtp-backup.sh
```

If no MTP mount is present at startup, the script prints a short
how-to and polls for up to `WAIT_TIMEOUT` seconds before giving up.

```bash
./android-mtp-backup.sh      # default 120 s device wait, 1800 s per-folder pull
WAIT_TIMEOUT=30 ./android-mtp-backup.sh
PULL_TIMEOUT=3600 ./android-mtp-backup.sh
PROBE_TIMEOUT=60 ./android-mtp-backup.sh   # bound the dry-run size estimate
RETRY_ATTEMPTS=3 ./android-mtp-backup.sh   # extra tries for rc 20/23/24
RSYNC_IDLE_TIMEOUT=60 ./android-mtp-backup.sh  # rsync no-data timeout
```

If the size estimate times out or fails, only the 512 MiB floor is required
and a warning is printed; the copy itself still proceeds.

Run it **as your desktop user, never with `sudo`**. gvfs MTP mounts live in
your user session (`/run/user/<uid>/gvfs`); root has no such session and can
never see the phone. The script refuses to start as root and fails with
removal instructions if the lock file is not writable.

### What gets backed up

```
DCIM  Pictures  Documents  Download  Movies  Music
Podcasts  Ringtones  Notifications  Bluetooth
```

Output layout:

```
backups/
└── <device>-<hash>/          # friendly name + stable hash of the mount URI
    ├── DCIM/...              # one plain copy per folder
    ├── Pictures/...
    └── logs/
        ├── backup.log        # run history (rotated at 512 KiB)
        └── run-*.log         # detailed per-run output (newest 20 kept)
```

Folders not present on the device are skipped with a warning. Skipped and
declined folders do not count toward `total`. If an attempted folder fails,
the run logs `INCOMPLETE` and exits 7 even if other folders succeeded.

A legacy (pre-hash) backup directory is renamed to the new hashed name on
first run; existing files are preserved and never overwritten.

### Exit codes

| Code | Meaning                                         |
| ---- | ----------------------------------------------- |
| 0    | success                                         |
| 1    | setup/generic failure (missing tool, lock held) |
| 2    | device disconnected during sync                 |
| 3    | folder timed out (`PULL_TIMEOUT`)               |
| 4    | aborted by user                                 |
| 5    | no device reachable via MTP                     |
| 6    | host out of disk space                          |
| 7    | one or more folders failed (incomplete backup)  |

## Restoring

Backups are plain files — copy them anywhere you like:

```bash
rsync -a backups/<device>/Pictures/ ~/restored/Pictures/
```

or open the folder in your file manager.

## Automation (systemd user)

When stdin is not a terminal the per-folder prompt is skipped and all present
folders are backed up. The shipped units run daily at 03:00 (catching up after
downtime) and need no external log rotation — output goes to the journal and
to the per-run logs.

```bash
# 1. Set ExecStart in systemd/android-mtp-backup.service to the real script path.
# 2. Install the units:
mkdir -p ~/.config/systemd/user
cp systemd/android-mtp-backup.{service,timer} ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now android-mtp-backup.timer
```

The user session manager supplies `XDG_RUNTIME_DIR` and
`DBUS_SESSION_BUS_ADDRESS`, so gvfs is reachable. `graphical-session.target`
is only an `After=` ordering hint; the phone still needs an active desktop
session (a `loginctl enable-linger` session alone cannot host a gvfs MTP
mount). Plug the phone in with MTP mode and approve the data-access dialog
once; keep the phone unlocked with the screen on.

Cron still works, but must carry the session environment explicitly:

```cron
0 3 * * * XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus /path/to/android-mtp-backup.sh
```

Replace `1000` with your uid; the script's own per-run logs are self-rotating,
so no `>>` redirect is needed.

## Limitations & troubleshooting

- Only the **first MTP mount exposing any configured folder** is used, and
  only its storage root. An SD card or a second "Internal storage" mount on
  the same device is not backed up.
- The backup directory has a stable hash suffix. If the MTP mount URI contains
  no serial, two identical models still map to the same directory.
- Encrypted-storage (locked bootloader/screen-lock) devices may expose only
  limited content over MTP; the phone should be unlocked.
- The phone should stay awake during a run — screen timeout mid-transfer can
  drop the mount (exit 2).
- **"Do not run this with sudo"** — gvfs MTP mounts are per-user; run the
  script as your desktop user from a normal terminal. Root cannot see the
  phone's MTP session at all.
- **"No MTP device mounted yet"** — gvfs mounts an MTP device on demand, so
  the script asks gio to activate it for you while it polls. Still failing?
  Confirm the phone is set to File transfer (MTP), then run `gio mount -l`
  to see whether gvfs sees the phone at all (no phone listed = cable/USB
  mode problem, not a script problem).
- **"Another backup run is already in progress"** — the script shows the
  PID(s) holding the lock (excluding its own). If a previous run was
  interrupted, its orphaned helper may still be listed; killing it frees the
  lock. New runs no longer leak the lock fd to their helpers.
- **"Lock file ... is not writable"** — a previous sudo/root run may have left
  a root-owned lock. Remove it with `sudo rm -f backups/.lock`; the script
  never deletes a lock it does not own.
- **"not enough free space"** — free up room on the destination volume or
  lower nothing (the 512 MiB watchdog is intentional).
- **No point-in-time versioning:** changed or corrupted phone files overwrite
  the previous copy. Files deleted on the phone are kept, but an earlier copy
  of a modified file is not. Copy a backup tree elsewhere if snapshots matter.
- **`.gitignore` is not tracked here.** A fresh clone has no ignore rules for
  `backups/` (personal photos), `tests/`, or `graphify-out/`. Recreate local
  ignore rules before staging files, or check `git status` carefully.
- The script leaves no cleanup on the device; it is read-only with respect to
  phone storage.

## Tests

```bash
bash tests/run.sh
```

Mocked unit tests cover exit codes, abort paths, retries, delta estimates,
device naming, logging/pruning, detection without DCIM, lock handling, signal
cleanup, and legacy-directory migration. No phone or real transfer is needed.
CI runs shellcheck and `bash -n` on the script; the mocked suite is local-only
and is not part of a fresh checkout.

## License

[MPL-2.0](LICENSE)
