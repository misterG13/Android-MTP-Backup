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
- **Disk-space protection** — a host free-space check runs before each folder
  and a 512 MiB watchdog aborts mid-copy if the destination fills up.
- **Disconnect/timeout awareness** — aborts cleanly (with a distinct exit
  code) if the MTP mount is lost or a folder exceeds `PULL_TIMEOUT`.
- **Single-instance lock** — `flock` prevents two overlapping runs.
- **Run log** — each run appends a summary to
  `backups/<device>/logs/backup.log`, rotating at 512 KiB to `backup.log.1`.

## Requirements

| Tool    | Purpose                                      | Package (Debian/Ubuntu)  |
| ------- | -------------------------------------------- | ------------------------ |
| bash    | script interpreter                           | bash                     |
| rsync   | incremental copy                             | rsync                    |
| timeout | per-folder transfer timeout                  | coreutils                |
| flock   | single-instance lock                         | util-linux               |
| gvfs    | MTP mounts (`libmtp`, `gvfs-fuse`, backends) | gvfs-backends, gvfs-fuse |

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
```

### What gets backed up

```
DCIM  Pictures  Documents  Download  Movies  Music
Podcasts  Ringtones  Notifications  Bluetooth
```

Output layout:

```
backups/
└── <device>/                 # friendly name from the mount URI
    ├── DCIM/...              # one plain copy per folder
    ├── Pictures/...
    └── logs/
        └── backup.log        # run history (rotated at 512 KiB)
```

Folders not present on the device are skipped with a warning. Skipped,
declined, and failed folders are also reported; the summary shows
`copied/total`.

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

## Restoring

Backups are plain files — copy them anywhere you like:

```bash
rsync -a backups/<device>/Pictures/ ~/restored/Pictures/
```

or open the folder in your file manager.

## Automation (cron)

When stdin is not a terminal the per-folder prompt is skipped and all present
folders are backed up. `flock` makes overlap safe:

```cron
0 3 * * * /home/user/android-mtp-backup/android-mtp-backup.sh >> /home/user/android-backup.log 2>&1
```

Before relying on unattended runs, plug the phone in with MTP mode and approve
the data-access dialog once; keep the phone unlocked with the screen on.

## Limitations & troubleshooting

- Only the **first MTP mount that exposes `DCIM`** is used, and only its
  storage root. An SD card or a second "Internal storage" mount on the same
  device is not backed up.
- Encrypted-storage (locked bootloader/screen-lock) devices may expose only
  limited content over MTP; the phone should be unlocked.
- The phone should stay awake during a run — screen timeout mid-transfer can
  drop the mount (exit 2).
- **"No MTP device mounted yet"** — confirm the phone is set to
  File transfer (MTP) and run `gio mount -l` to list gvfs mounts;
  `gio mount -a` can refresh them.
- **"not enough free space"** — free up room on the destination volume or
  lower nothing (the 512 MiB watchdog is intentional).
- The script leaves no cleanup on the device; it is read-only with respect to
  phone storage.

## License

[MPL-2.0](LICENSE)
