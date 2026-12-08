#!/bin/bash
# Rip a data disc (CD/DVD/Blu-ray without a video structure) as-is.
#   datarip=iso    -> image with ddrescue or dd (dataripper=auto|ddrescue|dd)
#   datarip=files  -> copy the files out (needs the disc mounted, or udisks/root)
#   datarip=eject  -> just eject
# Normally called by autorip.sh; can be run by hand: ./datarip.sh /dev/sr0

SOURCEDRIVE="$1"
SCRIPTROOT="$(dirname "$(realpath "$0")")"
. "$SCRIPTROOT/common.sh"

if [ -z "$SOURCEDRIVE" ]; then
	echo "[ERROR] Source Drive is not defined. Usage: ./datarip.sh [DRIVE]"
	exit 1
fi

MODE="$(setting datarip)"; MODE="${MODE:-iso}"
RIPPER="$(setting dataripper)"; RIPPER="${RIPPER:-auto}"
RETRIES="$(setting ddrescueretries)"; [[ "$RETRIES" =~ ^[0-9]+$ ]] || RETRIES=3
OUTPUTDIR="$(expand_home "$(setting outputdir)")"
DATADIR="$(expand_home "$(setting datadir)")"; DATADIR="${DATADIR:-$OUTPUTDIR/data}"

MEDIA="$(media_name "$SOURCEDRIVE")"
LABEL="$(blkid -o value -s LABEL "$SOURCEDRIVE" 2>/dev/null)"
LABEL="${LABEL// /_}"; LABEL="${LABEL//\//_}"; LABEL="${LABEL:-DataDisc}"
DRIVENAME="$(basename "$SOURCEDRIVE")"
NOWDATE=$(date +"%F_%H-%M-%S")
NAME="${LABEL}_-_${NOWDATE}"
LOGNAME="${NOWDATE}_${LABEL}_data.log"
LOGFILE="$SCRIPTROOT/logs/$LOGNAME"
STATUSFILE="$SCRIPTROOT/logs/status_${DRIVENAME}.json"

fail() {
	echo "[ERROR] $SOURCEDRIVE: $1"
	slack ":x: Data $MEDIA in \`${SOURCEDRIVE}\` not ripped: $1"
	[ -f "$STATUSFILE" ] && status_set "$STATUSFILE" status failed end_time "$(date -Iseconds)" error "$1"
	eject "$SOURCEDRIVE"
	exit 1
}

case "$MODE" in
	eject)
		echo "[INFO] $SOURCEDRIVE: Data $MEDIA ($LABEL) detected, datarip=eject, ejecting"
		eject "$SOURCEDRIVE"
		exit 0 ;;
	iso|files) ;;
	*) fail "unknown datarip=$MODE in settings.cfg (use iso, files or eject)" ;;
esac

[ -d "$OUTPUTDIR" ] || fail "the output directory in settings.cfg is invalid"
mkdir -p "$DATADIR" "$SCRIPTROOT/logs" || fail "cannot create $DATADIR"

if [ "$MODE" = "iso" ]; then
	case "$RIPPER" in
		auto) command -v ddrescue >/dev/null 2>&1 && RIPPER=ddrescue || RIPPER=dd ;;
		ddrescue) command -v ddrescue >/dev/null 2>&1 || fail "dataripper=ddrescue but ddrescue isn't installed (apt install gddrescue) — or set dataripper=auto" ;;
		dd) ;;
		*) fail "unknown dataripper=$RIPPER in settings.cfg (use auto, ddrescue or dd)" ;;
	esac
	SUBTITLE="Data $MEDIA → ISO ($RIPPER)"
else
	SUBTITLE="Data $MEDIA → files"
fi

rm -f "$STATUSFILE"
status_set "$STATUSFILE" kind data drive "$SOURCEDRIVE" title "$LABEL" subtitle "$SUBTITLE" \
	start_time "$(date -Iseconds)" status ripping log_file "$LOGNAME" progress_file "" \
	current_op "Starting" overall_pct 0
echo "[INFO] $SOURCEDRIVE: Data $MEDIA ($LABEL) detected — $SUBTITLE"
slack "Starting rip of data $MEDIA *${LABEL}* on \`${SOURCEDRIVE}\` ($SUBTITLE)"

# monitor PID PATH TOTAL_BYTES -> background progress updates from PATH's size
monitor() {
	python3 - "$STATUSFILE" "$1" "$2" "$3" <<'PYEOF' &
import json, os, sys, time
statusfile, pid, path, total = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4] or 0)
def size(p):
    if os.path.isfile(p):
        return os.path.getsize(p)
    n = 0
    for root, _, files in os.walk(p):
        for f in files:
            try:
                n += os.lstat(os.path.join(root, f)).st_size
            except OSError:
                pass
    return n
def human(b):
    for u in ("B", "KB", "MB", "GB", "TB"):
        if b < 1024 or u == "TB":
            return f"{b:.1f} {u}"
        b /= 1024
while True:
    try:
        os.kill(pid, 0)
    except OSError:
        break
    time.sleep(3)
    done = size(path)
    try:
        with open(statusfile) as f:
            d = json.load(f)
        d["overall_pct"] = round(min(100.0, done / total * 100), 1) if total else None
        d["current_op"] = f"Copied {human(done)}" + (f" of {human(total)}" if total else "")
        with open(statusfile + ".tmp", "w") as f:
            json.dump(d, f)
        os.replace(statusfile + ".tmp", statusfile)
    except (OSError, ValueError):
        pass
PYEOF
	MONPID=$!
}

BAD_BYTES=0
if [ "$MODE" = "iso" ]; then
	OUT="$DATADIR/$NAME.iso"
	TOTAL=$(blockdev --getsize64 "$SOURCEDRIVE" 2>/dev/null)
	[[ "$TOTAL" =~ ^[0-9]+$ ]] || TOTAL=$(( $(cat "/sys/block/$DRIVENAME/size" 2>/dev/null || echo 0) * 512 ))

	if [ "$RIPPER" = "ddrescue" ]; then
		MAP="$DATADIR/$NAME.mapfile"
		# One fast pass skipping bad areas, then RETRIES passes over what's left.
		ddrescue -b 2048 -r "$RETRIES" "$SOURCEDRIVE" "$OUT" "$MAP" >> "$LOGFILE" 2>&1 &
		RIPPID=$!
		monitor "$RIPPID" "$OUT" "$TOTAL"
		wait "$RIPPID"; RIPRESULT=$?
		wait "$MONPID"
		# Mapfile: comments, one current-status line, then "pos size status"
		# blocks; anything not "+" (finished) is unread.
		BAD_BYTES=$(python3 - "$MAP" <<'PYEOF'
import sys
bad, seen_status = 0, False
try:
    for line in open(sys.argv[1]):
        if line.startswith("#") or not line.strip():
            continue
        if not seen_status:
            seen_status = True
            continue
        pos, size, st = line.split()[:3]
        if st != "+":
            bad += int(size, 0)
except OSError:
    pass
print(bad)
PYEOF
)
		[ "$RIPRESULT" -eq 0 ] && [ "$BAD_BYTES" -eq 0 ] && rm -f "$MAP"
	else
		# noerror,sync: keep going past unreadable sectors, writing zeros in their place.
		ERRLOG="$(mktemp)"
		dd if="$SOURCEDRIVE" of="$OUT" bs=2048 conv=noerror,sync 2> "$ERRLOG" &
		RIPPID=$!
		monitor "$RIPPID" "$OUT" "$TOTAL"
		wait "$RIPPID"; RIPRESULT=$?
		wait "$MONPID"
		cat "$ERRLOG" >> "$LOGFILE"
		BAD_BYTES=$(( $(grep -c 'error reading' "$ERRLOG") * 2048 ))
		rm -f "$ERRLOG"
		# dd exits non-zero after read errors even with noerror; those are
		# "incomplete", not "failed".
		[ "$BAD_BYTES" -gt 0 ] && RIPRESULT=0
	fi
	RESULT_PATH="$OUT"
else
	# Files mode needs the disc mounted: reuse an existing mount, else try
	# udisks (works unprivileged on most setups), else mount directly as root.
	MNT="$(findmnt -nro TARGET -S "$SOURCEDRIVE" | head -1)"
	MOUNTED_BY=""
	if [ -z "$MNT" ] && command -v udisksctl >/dev/null 2>&1 &&
		udisksctl mount -b "$SOURCEDRIVE" --no-user-interaction -o ro >> "$LOGFILE" 2>&1; then
		MNT="$(findmnt -nro TARGET -S "$SOURCEDRIVE" | head -1)"
		MOUNTED_BY=udisks
	fi
	if [ -z "$MNT" ] && [ "$(id -u)" -eq 0 ]; then
		MNT="$(mktemp -d)"
		if mount -o ro "$SOURCEDRIVE" "$MNT" >> "$LOGFILE" 2>&1; then
			MOUNTED_BY=mount
		else
			rmdir "$MNT"; MNT=""
		fi
	fi
	[ -n "$MNT" ] || fail "couldn't mount the disc to copy files (install udisks2, run as root, or set datarip=iso)"

	OUT="$DATADIR/$NAME"
	mkdir -p "$OUT"
	TOTAL=$(du -sb "$MNT" 2>/dev/null | cut -f1)
	ERRLOG="$(mktemp)"
	cp -r --preserve=timestamps "$MNT/." "$OUT/" 2> "$ERRLOG" &
	RIPPID=$!
	monitor "$RIPPID" "$OUT" "$TOTAL"
	wait "$RIPPID"; RIPRESULT=$?
	wait "$MONPID"
	cat "$ERRLOG" >> "$LOGFILE"
	# Files on optical media are read-only; make the copy manageable.
	chmod -R u+w "$OUT"
	ERRCOUNT=$(grep -c 'Input/output error' "$ERRLOG")
	rm -f "$ERRLOG"
	if [ "$ERRCOUNT" -gt 0 ]; then
		BAD_BYTES=-1   # unknown amount; some files couldn't be read
		RIPRESULT=0
	fi
	case "$MOUNTED_BY" in
		udisks) udisksctl unmount -b "$SOURCEDRIVE" --no-user-interaction >> "$LOGFILE" 2>&1 ;;
		mount) umount "$MNT" && rmdir "$MNT" ;;
	esac
	RESULT_PATH="$OUT"
fi

if [ "$RIPRESULT" -ne 0 ]; then
	STATUS=failed
elif [ "$BAD_BYTES" -ne 0 ]; then
	STATUS=incomplete
else
	STATUS=complete
fi
status_set "$STATUSFILE" status "$STATUS" exit_code "$RIPRESULT" end_time "$(date -Iseconds)" \
	output "$RESULT_PATH" bad_bytes "$BAD_BYTES" current_op null

case "$STATUS" in
	complete)
		echo "[INFO] $SOURCEDRIVE: Data rip finished: $RESULT_PATH"
		slack "Data rip finished for *${LABEL}* on \`${SOURCEDRIVE}\`: \`${RESULT_PATH}\`" ;;
	incomplete)
		if [ "$BAD_BYTES" -gt 0 ]; then
			WHAT="$(( BAD_BYTES / 2048 )) unreadable sectors ($(( BAD_BYTES / 1024 )) KB)"
		else
			WHAT="some files couldn't be read"
		fi
		[ -n "$MAP" ] && [ -f "$MAP" ] && WHAT="$WHAT; re-run ddrescue with \`${MAP}\` to retry"
		echo "[WARN] $SOURCEDRIVE: Data rip INCOMPLETE ($WHAT): $RESULT_PATH. See $LOGFILE"
		slack ":warning: Data rip INCOMPLETE for *${LABEL}* on \`${SOURCEDRIVE}\`: ${WHAT}. Output: \`${RESULT_PATH}\`" ;;
	failed)
		echo "[ERROR] $SOURCEDRIVE: DATA RIP FAILED (exit code $RIPRESULT). See $LOGFILE"
		slack ":x: Data rip FAILED for *${LABEL}* on \`${SOURCEDRIVE}\` (exit code ${RIPRESULT}). Check logs: \`${LOGFILE}\`" ;;
esac
eject "$SOURCEDRIVE"
[ "$STATUS" != "failed" ]
