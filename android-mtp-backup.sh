#!/usr/bin/env bash
set -o pipefail
set -u
umask 077

BACKUP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_ROOT="${BACKUP_ROOT:-$BACKUP_SCRIPT_DIR/backups}"
LOG_SUBDIR="logs"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-120}"
PULL_TIMEOUT="${PULL_TIMEOUT:-1800}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-120}"
RETRY_ATTEMPTS="${RETRY_ATTEMPTS:-2}"
RSYNC_IDLE_TIMEOUT="${RSYNC_IDLE_TIMEOUT:-60}"
KEEP_RUN_LOGS=20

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

# Colors are disabled when stderr is not a terminal (systemd/cron logs).
use_color=0
[ -t 2 ] && use_color=1
apply_color_prefs() {
	if [ "$use_color" -eq 1 ]; then
		INFO_COLOR="\033[1;36m"; OK_COLOR="\033[1;32m"
		WARN_COLOR="\033[1;33m"; FAIL_COLOR="\033[1;31m"
		RESET="\033[0m"; BOLD="\033[1;37m"
	else
		INFO_COLOR=""; OK_COLOR=""; WARN_COLOR=""; FAIL_COLOR=""
		RESET=""; BOLD=""
	fi
}
apply_color_prefs

RUN_LOG=""
TEE_PID=""
ACTIVE_CHILD=""
start_time="$(date +%s)"

# Note: functions called inside command substitution must route all
# user-visible output to stderr; only the final "copied|total" summary
# goes to stdout.
say()  { printf '%s\n' "$*" >&2; }
info() { printf "${INFO_COLOR}[INFO]${RESET} %s\n" "$*" >&2; }
ok()   { printf "${OK_COLOR}[ OK ]${RESET} %s\n" "$*" >&2; }
warn() { printf "${WARN_COLOR}[WARN]${RESET} %s\n" "$*" >&2; }

log_detail() {
	[ -n "$RUN_LOG" ] || return 0
	printf '%s\n' "$*" >>"$RUN_LOG"
}

# Exit codes: 1 = setup/generic, 2 = device disconnected, 3 = timeout,
# 4 = aborted by user, 5 = no device, 6 = host out of disk space,
# 7 = folder failures (incomplete backup).
# mtp_backup_device reports rc over the stdout "copied|total" line, mapped
# here as: rc1 -> exit 2, rc2 -> exit 3, rc3 -> exit 4, rc4 -> exit 6,
# rc5 -> exit 7.
die()            { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 1; }
die_disconnect() { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 2; }
die_timeout()    { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 3; }
die_aborted()    { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 4; }
die_nodevice()   { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 5; }
die_space()      { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 6; }
die_partial()    { printf "${FAIL_COLOR}[FAIL]${RESET} %s\n" "$*" >&2; exit 7; }

# Lock is busy: show who holds it without listing our own pid (fd 9 is already
# open). fuser/ps are diagnostics only and degrade gracefully if absent.
die_locked() {
	local pids="" p
	local -a holders=()
	if command -v fuser >/dev/null 2>&1; then
		for p in $(fuser "$BACKUP_ROOT/.lock" 2>/dev/null | tr -cs '0-9' ' '); do
			[ "$p" = "$$" ] && continue
			holders+=("$p")
			pids="$pids $p"
		done
	fi
	if [ ${#holders[@]} -gt 0 ]; then
		say ''
		warn "Lock holder process(es) (PID:$pids) — kill if a previous run was interrupted:"
		if command -v ps >/dev/null 2>&1; then
			ps -o pid,etime,stat,comm -p "${holders[@]}" 2>/dev/null | sed 's/^/    /' >&2 || true
		fi
	fi
	die "Another backup run is already in progress."
}

need() { command -v "$1" >/dev/null 2>&1 || die "required tool not found: '$1'"; }

ensure_dir() {
	mkdir -p -- "$1" || die "Cannot create directory '$1'."
}

# gvfs MTP mounts live inside the invoking desktop user's session
# (/run/user/<uid>/gvfs). Root has no such session, so running with sudo
# could only ever wait for a phone that can never appear.
refuse_root() {
	[ "$(id -u)" -eq 0 ] || return 0
	if [ -n "${SUDO_USER:-}" ]; then
		die "Do not run this with sudo — gvfs MTP mounts are per-user (/run/user/<uid>/gvfs). Re-run as '$SUDO_USER' without sudo."
	fi
	die "Do not run this as root — gvfs MTP mounts belong to a desktop user's session (/run/user/<uid>/gvfs). Run it as that user without sudo."
}

# Never delete a lock file that might belong to another user's active run —
# fail with an actionable message instead.
require_writable_lock() {
	local lock="$BACKUP_ROOT/.lock"
	[ -e "$lock" ] || return 0
	[ -w "$lock" ] && return 0
	die "Lock file '$lock' is not writable (left by another user or a sudo run?). Remove it manually: sudo rm -f '$lock'"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	refuse_root
	ensure_dir "$BACKUP_ROOT"
	for tool in rsync timeout flock sha256sum tee mktemp find; do
		need "$tool"
	done
fi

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

# Bounded estimate (KiB) of the bytes rsync would transfer for one folder.
# Prints only the number to stdout; returns 1 when the estimate is unavailable
# so the caller can require just the MIN_FREE_KB floor. Lock fd 9 is closed in
# children so an aborted run cannot leave an orphan holding backups/.lock.
sync_delta_kb() {
	local src="$1" folder="$2" dest="$3" out
	out="$(
		LC_ALL=C timeout --kill-after=10 "$PROBE_TIMEOUT" \
			rsync -a --exclude='.*' --modify-window=2 --no-group --no-owner \
			--dry-run --stats "$src/$folder/" "$dest/" 2>/dev/null 9>&- |
			awk '/^Total transferred file size:/ {gsub(/,/, "", $5); print int(($5 + 1023) / 1024); exit}' 9>&-
	)" || out=""
	case "$out" in
	'' | *[!0-9]*) printf '0\n'; return 1 ;;
	esac
	printf '%s\n' "$out"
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

# First MTP mount exposing any configured folder, as "<mount>|<storage>".
mtp_find_storage() {
	local root m f s
	root="$(mtp_fuse_root)"
	[ -d "$root" ] || return 1
	for m in "$root"/mtp*; do
		[ -d "$m" ] || continue
		for f in "${FOLDERS[@]}"; do
			if s="$(mtp_storage_root "$m" "$f")"; then
				printf '%s|%s\n' "$m" "$s"
				return 0
			fi
		done
	done
	return 1
}

mtp_first_uri() {
	local info
	info="$(mtp_find_storage)" || return 1
	printf '%s\n' "${info%%|*}"
}

mtp_mounted() {
	mtp_find_storage >/dev/null
}

# Decode percent-encoded URI components (e.g. %3A -> ':').
urldecode() {
	local s="$1" out="" byte
	while [ -n "$s" ]; do
		case "$s" in
		%[0-9A-Fa-f][0-9A-Fa-f]*)
			printf -v byte '%b' "\\x${s:1:2}"
			out="$out$byte"
			s="${s:3}" ;;
		*)
			out="$out${s:0:1}"
			s="${s:1}" ;;
		esac
	done
	printf '%s\n' "$out"
}

# Human-friendly, path-safe device name with a stable hash suffix. The hash
# comes from the full mount basename (including any __SN<serial>), so two
# identical models get separate backup directories.
mtp_device_name() {
	local u="$1" raw n hash
	raw="$(basename "$u")"
	n="${raw#mtp:host=}"
	n="$(urldecode "$n")"
	n="${n%%__SN*}"
	n="${n//[^a-zA-Z0-9._-]/_}"
	while [ "${n:0:1}" = "." ]; do n="${n:1}"; done
	n="${n:0:40}"
	case "$n" in
	*[a-zA-Z0-9]*) ;;
	*) n="mtp-device" ;;
	esac
	hash="$(printf '%s' "$raw" | sha256sum)"
	printf '%s-%s\n' "$n" "${hash:0:10}"
}

# Migrate a legacy (pre-hash) backup directory to its new hashed name. Only
# moves a plain directory when the destination is absent; never overwrites.
migrate_legacy_dir() {
	local new="$1" legacy
	legacy="${new%-*}"
	[ -d "$new" ] && return 0
	[ -d "$legacy" ] && [ ! -L "$legacy" ] || return 0
	mv -- "$legacy" "$new" || die "Could not rename legacy backup directory '$legacy' to '$new'."
	warn "Renamed legacy backup directory '$legacy' -> '$new'"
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

# Actively ask gvfs to mount the phone. gvfs MTP mounts are client-
# activated: until a client (file manager, gio) touches the volume, no
# mtp:host=... directory exists under the fuse root, so passively polling
# for it would time out on a freshly connected phone even in File
# transfer (MTP) mode. Best effort: silent when gio is absent; retries
# are harmless while the mount is absent; output only via stderr.
activate_mtp_mounts() {
	local uri host fuse
	command -v gio >/dev/null 2>&1 || return 0
	gio mount -li 2>/dev/null | awk '
/^Volume\(/ { vol = ($0 ~ /MTP/) }
vol && /activation_root=/ { sub(/.*activation_root=/, ""); print }
' | while read -r uri; do
		[ -n "$uri" ] || continue
		host="${uri#mtp://}"
		host="${host%/}"
		fuse="$(mtp_fuse_root)/mtp:host=$host"
		[ -d "$fuse" ] && continue   # already mounted: nothing to activate
		info "Asking gvfs to mount MTP device: $uri"
		timeout 30 gio mount "$uri" >/dev/null 2>&1 9>&- ||
			warn "gvfs could not mount $uri yet (will retry)"
	done
}

wait_for_mtp_mount() {
	local end_at
	end_at=$(( $(date +%s) + WAIT_TIMEOUT ))
	while [ "$(date +%s)" -lt "$end_at" ]; do
		if [ -n "$(mtp_first_uri)" ]; then
			return 0
		fi
		activate_mtp_mounts
		sleep 2
	done
	return 1
}

# One folder transfer with resume support and bounded retries. Retries only
# transient rsync rc 20/23/24; timeout (124/137) and other failures return
# immediately. Tracks the child so a signal can terminate it.
run_folder_sync() {
	local src="$1" folder="$2" dest="$3"
	local attempt=1 max=$((RETRY_ATTEMPTS + 1)) rc
	local opts=(-a --exclude='.*' --modify-window=2 --no-group --no-owner
		--partial-dir=.rsync-partial --timeout="$RSYNC_IDLE_TIMEOUT")
	[ "$use_color" -eq 1 ] && opts+=(--progress)
	log_detail "rsync opts: ${opts[*]}"
	while :; do
		timeout --kill-after=30 "$PULL_TIMEOUT" \
			rsync "${opts[@]}" "$src/$folder/" "$dest/" >&2 9>&- &
		ACTIVE_CHILD=$!
		wait "$ACTIVE_CHILD"
		rc=$?
		ACTIVE_CHILD=""
		log_detail "rsync attempt $attempt/$max for $folder: rc=$rc"
		case "$rc" in
		0) return 0 ;;
		20 | 23 | 24) : ;;
		*) return "$rc" ;;
		esac
		if [ "$attempt" -ge "$max" ]; then
			return "$rc"
		fi
		sleep $((attempt * 2))
		attempt=$((attempt + 1))
	done
}

mtp_backup_device() {
	local name="$1" src="$2"
	local folder base copied=0 total=0 failed=0 rc crc delta

	if [ -z "$src" ]; then
		abort_run 0 0 1
		return 1
	fi

	say ""
	info "MTP device: $name (mount: $src)"
	base="$BACKUP_ROOT/$name"
	migrate_legacy_dir "$base"
	ensure_dir "$base"

	for folder in "${FOLDERS[@]}"; do
		if [ ! -d "$src/$folder" ]; then
		if mtp_mounted; then
			warn "Skipping $folder (not present on device)"
		else
			warn "MTP mount lost (probe failed before $folder) — aborting."
			abort_run "$copied" "$total" 1
			return 1
		fi
		continue
		fi
		printf "\n${BOLD}--- %s ---${RESET}\n" "$folder" >&2
		confirm_folder "$folder"
		crc=$?
		if [ "$crc" -eq 2 ]; then
			warn "Aborted by user before $folder — stopping."
			abort_run "$copied" "$total" 3
			return 3
		elif [ "$crc" -ne 0 ]; then
			warn "Skipping $folder (declined)"
			continue
		fi
		delta="$(sync_delta_kb "$src" "$folder" "$base/$folder")" ||
			warn "Could not estimate transfer size for $folder; requiring the ${MIN_FREE_KB} KiB floor only."
		if ! require_room "$((delta + MIN_FREE_KB))"; then
			warn "Not enough free space on host for $folder — aborting."
			abort_run "$copied" "$total" 4
			return 4
		fi
		ensure_dir "$base/$folder"
		run_folder_sync "$src" "$folder" "$base/$folder"
		rc=$?
		if [ "$rc" -eq 0 ]; then
			ok "Synced $folder"
			copied=$((copied + 1))
		elif [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
			warn "Timed out after ${PULL_TIMEOUT}s syncing $folder — aborting."
			abort_run "$copied" "$total" 2
			return 2
		elif [ "$(host_free_kb)" -lt "$MIN_FREE_KB" ]; then
			warn "Host nearly out of disk space — aborting."
			abort_run "$copied" "$total" 4
			return 4
		elif ! mtp_mounted; then
			warn "MTP mount lost during $folder — aborting."
			abort_run "$copied" "$total" 1
			return 1
		else
			warn "Problems syncing $folder (rsync rc=$rc)"
			failed=$((failed + 1))
		fi
		total=$((total + 1))
	done

	printf '%s|%s\n' "$copied" "$total"
	[ "$failed" -eq 0 ] || return 5
	return 0
}

start_run_log() {
	local name="$1" logdir
	logdir="$BACKUP_ROOT/$name/$LOG_SUBDIR"
	ensure_dir "$logdir"
	RUN_LOG="$logdir/run-$(date +%Y%m%d-%H%M%S).log"
	: >"$RUN_LOG" || die "Cannot create run log '$RUN_LOG'."
	exec 3>&2
	exec 2> >(tee -a "$RUN_LOG" >&3)
	TEE_PID=$!
	log_detail "started: $(date '+%Y-%m-%d %H:%M:%S')"
}

prune_run_logs() {
	[ -n "$RUN_LOG" ] || return 0
	find "$(dirname "$RUN_LOG")" -maxdepth 1 -type f -name 'run-*.log' \
		-printf '%T@ %p\n' 2>/dev/null |
		sort -rn | tail -n +$((KEEP_RUN_LOGS + 1)) |
		while IFS= read -r line; do
			rm -f -- "${line#* }"
		done
}

log_run() {
	local name="$1" when="$2" result="$3" detail="${4:-}"
	local logdir="$BACKUP_ROOT/$name/$LOG_SUBDIR"
	ensure_dir "$logdir"
	if [ -f "$logdir/backup.log" ] && [ "$(wc -c < "$logdir/backup.log" 2>/dev/null || printf 0)" -gt "$MAX_LOG_BYTES" ]; then
		mv -f "$logdir/backup.log" "$logdir/backup.log.1" 2>/dev/null || true
	fi
	{
		printf '=============== %s ===============\n' "$when"
		printf 'route:      %s\n' "mtp"
		printf 'device:     %s\n' "$name"
		printf 'result:     %s\n' "$result"
		[ -z "$detail" ] || printf 'detail:     %s\n' "$detail"
		printf 'folders:    %s\n' "${FOLDERS[*]}"
		printf '\n'
	} >>"$logdir/backup.log"
}

on_signal() {
	local sig="$1" child=""
	warn "Received $sig — aborting."
	child="$ACTIVE_CHILD"
	if [ -n "$child" ]; then
		kill -TERM "$child" 2>/dev/null || true
	fi
	log_detail "signal=$sig"
	die_aborted "Backup interrupted by $sig."
}

main() {
	local name src uri info copied total result rc when elapsed summary_file

	ensure_dir "$BACKUP_ROOT"
	require_writable_lock
	exec 9>"$BACKUP_ROOT/.lock" || die "Cannot open lock file '$BACKUP_ROOT/.lock'."
	flock -n 9 || die_locked

	trap 'on_signal INT' INT
	trap 'on_signal TERM' TERM
	trap 'on_signal HUP' HUP

	activate_mtp_mounts
	info="$(mtp_find_storage)"
	if [ -z "$info" ]; then
		warn "No MTP device mounted yet. Waiting up to ${WAIT_TIMEOUT}s for the phone to appear in 'File transfer' (MTP) mode..."
		print_connect_instructions
		wait_for_mtp_mount || die_nodevice "No backup device reachable via MTP. Connect the phone and try again."
		info="$(mtp_find_storage)"
		[ -n "$info" ] || die_nodevice "MTP mount disappeared after wait — re-run once the phone is connected."
	fi
	IFS='|' read -r uri src <<<"$info"
	name="$(mtp_device_name "$uri")"
	start_run_log "$name"

	summary_file="$(mktemp)" || die "Cannot create temporary summary file."
	mtp_backup_device "$name" "$src" >"$summary_file"
	rc=$?
	IFS='|' read -r copied total <"$summary_file"
	rm -f "$summary_file"
	copied="${copied:-0}"
	total="${total:-0}"
	when="$(date '+%Y-%m-%d %H:%M:%S')"
	elapsed=$(( $(date +%s) - start_time ))

	run_detail() {
		printf 'rc=%s folders=%s/%s elapsed=%ss log=%s' \
			"$rc" "$copied" "$total" "$elapsed" "$RUN_LOG"
	}

	case "$rc" in
	0)
		if [ "$total" -eq 0 ]; then
			log_run "$name" "$when" "done (0/0 - nothing copied)" "$(run_detail)"
			say ""
			warn "Backup complete but nothing was copied (0/0 folders)."
		else
			log_run "$name" "$when" "done ($copied/$total folders)" "$(run_detail)"
			say ""
			ok "Backup complete ($copied/$total folders) -> $BACKUP_ROOT/$name"
		fi
		return 0
		;;
	1)
		log_run "$name" "$when" "INCOMPLETE - device disconnected ($copied/$total folders done)" "$(run_detail)"
		die_disconnect "Backup INCOMPLETE: MTP device disconnected during sync."
		;;
	2)
		log_run "$name" "$when" "INCOMPLETE - timed out ($copied/$total folders done)" "$(run_detail)"
		die_timeout "Backup INCOMPLETE: sync timed out after ${PULL_TIMEOUT}s."
		;;
	3)
		log_run "$name" "$when" "INCOMPLETE - aborted by user ($copied/$total folders done)" "$(run_detail)"
		die_aborted "Backup aborted by user."
		;;
	4)
		log_run "$name" "$when" "INCOMPLETE - host out of disk space ($copied/$total folders done)" "$(run_detail)"
		die_space "Backup INCOMPLETE: not enough free space on host."
		;;
	5)
		log_run "$name" "$when" "INCOMPLETE - folder failures ($copied/$total folders done)" "$(run_detail)"
		die_partial "Backup INCOMPLETE: $((total - copied)) folder(s) failed."
		;;
	*)
		die "MTP backup failed (rc=$rc)."
		;;
	esac
}

finish_report() {
	local rc="$1" secs=$(( $(date +%s) - start_time ))
	if [ -n "$RUN_LOG" ]; then
		exec 2>&3 3>&-
		[ -z "$TEE_PID" ] || wait "$TEE_PID" 2>/dev/null || true
		log_detail "result: rc=$rc duration=${secs}s"
		prune_run_logs
	fi
	printf '\n' >&2
	if [ "$rc" -eq 0 ]; then
		ok "Finished in ${secs}s."
	else
		warn "Finished with errors (exit $rc) in ${secs}s."
	fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	trap 'rc=$?; finish_report "$rc"' EXIT
	main
fi
