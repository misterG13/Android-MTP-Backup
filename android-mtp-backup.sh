#!/usr/bin/env bash
set -o pipefail

BACKUP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_ROOT="$BACKUP_SCRIPT_DIR/backups"
LOG_SUBDIR="logs"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-120}"
PULL_TIMEOUT="${PULL_TIMEOUT:-1800}"

# Watchdog thresholds: abort if free space drops below MIN_FREE_KB; rotate
# the run log once it exceeds MAX_LOG_BYTES.
MIN_FREE_KB=524288
MAX_LOG_BYTES=524288

FOLDERS=(
	"DCIM"
	"Pictures"
	"Documents"
	"Download"
	"Movies"
	"Music"
	"Podcasts"
	"Ringtones"
	"Notifications"
	"Bluetooth"
)

INFO_COLOR="\033[1;36m"; OK_COLOR="\033[1;32m"
WARN_COLOR="\033[1;33m"; FAIL_COLOR="\033[1;31m"
RESET="\033[0m"; BOLD="\033[1;37m"

# Note: functions called inside command substitution must route all
# user-visible output to stderr; only the final "copied|total" summary
# goes to stdout.
say()  { printf '%s\n' "$*" >&2; }
info() { printf "${INFO_COLOR}[INFO]${RESET} %s\n" "$*" >&2; }
ok()   { printf "${OK_COLOR}[ OK ]${RESET} %s\n" "$*" >&2; }
warn() { printf "${WARN_COLOR}[WARN]${RESET} %s\n" "$*" >&2; }

# Exit codes: 1 = setup/generic, 2 = device disconnected, 3 = timeout,
# 4 = aborted by user, 5 = no device, 6 = host out of disk space.
# mtp_backup_device reports rc over the stdout "copied|total" line, mapped
# here as: rc1 -> exit 2, rc2 -> exit 3, rc3 -> exit 4, rc4 -> exit 6.
die()            { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 1; }
die_disconnect() { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 2; }
die_timeout()    { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 3; }
die_aborted()    { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 4; }
die_nodevice()   { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 5; }
die_space()      { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 6; }

need() { command -v "$1" >/dev/null 2>&1 || die "required tool not found: '$1'"; }

mkdir -p "$BACKUP_ROOT"

for tool in rsync timeout flock; do
	need "$tool"
done

# Free space (KiB) on the host volume holding the backup root.
host_free_kb() {
	df -Pk "$BACKUP_ROOT" 2>/dev/null | awk 'NR==2{print $4}'
}

# Returns 0 when the host has at least <need_kb> free. Non-numeric or
# unknown sizes are treated as "can't know, don't block".
require_room() {
	local need_kb="$1" have_kb
	[ -n "$need_kb" ] || return 0
	case "$need_kb" in
	'' | *[!0-9]*) return 0 ;;
	esac
	have_kb="$(host_free_kb)"
	[ -n "$have_kb" ] || return 0
	[ "$have_kb" -ge "$need_kb" ]
}

# Size of an MTP folder in KiB.
mtp_folder_kb() {
	local src="$1" folder="$2"
	du -sk "$src/$folder" 2>/dev/null | awk '{print $1; exit}'
}

# Emit the "copied|total" summary and return the given rc, terminating the
# current backup run early (used by every abort path).
abort_run() {
	local copied="$1" total="$2" rc="$3"
	printf '%s|%s\n' "$copied" "$total"
	return "$rc"
}

# Checkpoint before copying a folder. Returns 0 = proceed, 1 = skip this
# folder, 2 = abort the whole run. Blank entry defaults to proceed; when
# stdin is not a terminal the checkpoint is skipped entirely.
confirm_folder() {
	local folder="$1" ans
	[ -t 0 ] || return 0
	printf 'Back up %s? [Y/n/a] ' "$folder" >&2
	read -r ans || return 0
	case "${ans:-Y}" in
	[Yy]*) return 0 ;;
	[Aa]*) return 2 ;;
	*) return 1 ;;
	esac
}

mtp_fuse_root() {
	printf '%s/gvfs\n' "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
}

# The reachable storage root of an MTP mount: the mount itself when our
# folders live directly under it, otherwise one level down (Android
# typically exposes "Internal shared storage"). Prints the path and
# returns 0 if <folder> exists under it.
mtp_storage_root() {
	local m="$1" folder="${2:-DCIM}" s
	if [ -d "$m/$folder" ]; then
		printf '%s\n' "$m"
		return 0
	fi
	for s in "$m"/*; do
		[ -d "$s" ] || continue
		if [ -d "$s/$folder" ]; then
			printf '%s\n' "$s"
			return 0
		fi
	done
	return 1
}

# First MTP mount (gvfs mount dir) that exposes our folders, or empty.
mtp_first_uri() {
	local root m
	root="$(mtp_fuse_root)"
	[ -d "$root" ] || return 1
	for m in "$root"/mtp*; do
		[ -d "$m" ] || continue
		if [ -n "$(mtp_storage_root "$m" "DCIM")" ]; then
			printf '%s\n' "$m"
			return 0
		fi
	done
	return 1
}

# Full path of the storage root (where DCIM etc. live) of the first MTP
# mount that contains the given folder (default DCIM).
mtp_mount_path() {
	local root m folder="${1:-DCIM}" s
	root="$(mtp_fuse_root)"
	[ -d "$root" ] || return 1
	for m in "$root"/mtp*; do
		[ -d "$m" ] || continue
		if s="$(mtp_storage_root "$m" "$folder")"; then
			printf '%s\n' "$s"
			return 0
		fi
	done
	return 1
}

mtp_mounted() {
	[ -n "$(mtp_mount_path "DCIM")" ]
}

# Decode percent-encoded URI components (e.g. %3A -> ':').
urldecode() {
	local s="$1" out="" byte
	while [ -n "$s" ]; do
		case "$s" in
		%[0-9A-Fa-f][0-9A-Fa-f]*)
			printf -v byte "\\x${s:1:2}"
			out="$out$byte"
			s="${s:3}" ;;
		*)
			out="$out${s:0:1}"
			s="${s:1}" ;;
		esac
	done
	printf '%s\n' "$out"
}

# Human-friendly device name for an MTP mount dir.
mtp_device_name() {
	local u="$1" n
	n="$(basename "$u")"
	n="${n#mtp:host=}"
	n="${n%%__SN*}"
	n="$(urldecode "$n")"
	n="${n//[^a-zA-Z0-9._-]/_}"
	[ -n "$n" ] || n="mtp-device"
	printf '%s\n' "$n"
}

print_connect_instructions() {
	say ""
	say "To back up your phone, please:"
	say "  1.  Connect the phone to this computer with a USB cable"
	say "  2.  In the USB notification on the phone, choose 'File transfer' (MTP)"
	say "  3.  If asked 'Allow access to phone data?', tap Allow"
	say "  4.  Unlock the phone and keep the screen on during the transfer"
	say ""
}

wait_for_mtp_mount() {
	local end_at
	end_at=$(( $(date +%s) + WAIT_TIMEOUT ))
	while [ "$(date +%s)" -lt "$end_at" ]; do
		if [ -n "$(mtp_first_uri)" ]; then
			return 0
		fi
		sleep 2
	done
	return 1
}

mtp_backup_device() {
	local name="$1"
	local src folder base copied=0 total=0 rc crc

	src="$(mtp_mount_path "DCIM")"
	if [ -z "$src" ]; then
		die "Cannot reach gvfs MTP mount under '$(mtp_fuse_root)'. Mount the phone via 'File transfer' (MTP) in the USB notification."
	fi

	say ""
	info "MTP device: $name (mount: $src)"
	base="$BACKUP_ROOT/$name"
	mkdir -p "$base"

	for folder in "${FOLDERS[@]}"; do
		if [ ! -d "$src/$folder" ]; then
			if mtp_mounted; then
				warn "Skipping $folder (not present on device)"
			else
				warn "MTP mount lost (probe failed before $folder) — aborting."
				abort_run "$copied" "$total" 1
			fi
			continue
		fi
		printf "\n${BOLD}--- %s ---${RESET}\n" "$folder" >&2
		confirm_folder "$folder"
		crc=$?
		if [ "$crc" -eq 2 ]; then
			warn "Aborted by user before $folder — stopping."
			abort_run "$copied" "$total" 3
		elif [ "$crc" -ne 0 ]; then
			warn "Skipping $folder (declined)"
			continue
		fi
		if ! require_room "$(mtp_folder_kb "$src" "$folder")"; then
			warn "Not enough free space on host for $folder — aborting."
			abort_run "$copied" "$total" 4
		fi
		mkdir -p "$base/$folder"
		timeout "$PULL_TIMEOUT" rsync -a --exclude='.*' --modify-window=2 --no-group --no-owner --progress "$src/$folder/" "$base/$folder/" >&2
		rc=$?
		if [ "$rc" -eq 0 ]; then
			ok "Synced $folder"
			copied=$((copied + 1))
		elif [ "$rc" -eq 124 ]; then
			warn "Timed out after ${PULL_TIMEOUT}s syncing $folder — aborting."
			abort_run "$copied" "$total" 2
		elif [ "$(host_free_kb)" -lt "$MIN_FREE_KB" ]; then
			warn "Host nearly out of disk space — aborting."
			abort_run "$copied" "$total" 4
		elif ! mtp_mounted; then
			warn "MTP mount lost during $folder — aborting."
			abort_run "$copied" "$total" 1
		else
			warn "Problems syncing $folder"
		fi
		total=$((total + 1))
	done

	printf '%s|%s\n' "$copied" "$total"
	return 0
}

log_run() {
	local name="$1" when="$2" result="$3"
	local logdir="$BACKUP_ROOT/$name/$LOG_SUBDIR"
	mkdir -p "$logdir"
	if [ -f "$logdir/backup.log" ] && [ "$(wc -c < "$logdir/backup.log" 2>/dev/null || printf 0)" -gt "$MAX_LOG_BYTES" ]; then
		mv -f "$logdir/backup.log" "$logdir/backup.log.1" 2>/dev/null || true
	fi
	{
		printf '=============== %s ===============\n' "$when"
		printf 'route:      %s\n' "mtp"
		printf 'device:     %s\n' "$name"
		printf 'result:     %s\n' "$result"
		printf 'folders:    %s\n' "${FOLDERS[*]}"
		printf '\n'
	} >>"$logdir/backup.log"
}

main() {
	local name copied total result rc when

	exec 9>"$BACKUP_ROOT/.lock"
	flock -n 9 || die "Another backup run is already in progress."

	uri="$(mtp_first_uri)"
	if [ -z "$uri" ]; then
		warn "No MTP device mounted yet. Waiting up to ${WAIT_TIMEOUT}s for the phone to appear in 'File transfer' (MTP) mode..."
		print_connect_instructions
		wait_for_mtp_mount || die_nodevice "No backup device reachable via MTP. Connect the phone and try again."
		uri="$(mtp_first_uri)"
		[ -n "$uri" ] || die_nodevice "MTP mount disappeared after wait — re-run once the phone is connected."
	fi
	name="$(mtp_device_name "$uri")"

	result="$(mtp_backup_device "$name")"
	rc=$?
	IFS='|' read -r copied total <<<"$result"
	when="$(date '+%Y-%m-%d %H:%M:%S')"
	case "$rc" in
	0)
		if [ "$total" -eq 0 ]; then
			log_run "$name" "$when" "done (0/0 - nothing copied)"
			say ""
			warn "Backup complete but nothing was copied (0/0 folders)."
		else
			log_run "$name" "$when" "done ($copied/$total folders)"
			say ""
			ok "Backup complete ($copied/$total folders) -> $BACKUP_ROOT/$name"
		fi
		return 0
		;;
	1)
		log_run "$name" "$when" "INCOMPLETE - device disconnected ($copied/$total folders done)"
		die_disconnect "Backup INCOMPLETE: MTP device disconnected during sync."
		;;
	2)
		log_run "$name" "$when" "INCOMPLETE - timed out ($copied/$total folders done)"
		die_timeout "Backup INCOMPLETE: sync timed out after ${PULL_TIMEOUT}s."
		;;
	3)
		log_run "$name" "$when" "INCOMPLETE - aborted by user ($copied/$total folders done)"
		die_aborted "Backup aborted by user."
		;;
	4)
		log_run "$name" "$when" "INCOMPLETE - host out of disk space ($copied/$total folders done)"
		die_space "Backup INCOMPLETE: not enough free space on host."
		;;
	*)
		die "MTP backup failed (rc=$rc)."
		;;
	esac
}

start_time="$(date +%s)"
finish_report() {
	printf '\n' >&2
	ok "Finished in $(( $(date +%s) - start_time ))s."
}
trap 'finish_report' EXIT
main