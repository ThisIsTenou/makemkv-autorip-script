# Shared helpers for the rip scripts. Source after setting SCRIPTROOT.

# setting KEY -> value from settings.cfg with comments, whitespace and quotes stripped
setting() {
	awk -v k="$1" '$0 ~ "^"k"[ \t]*=" ' "$SCRIPTROOT/settings.cfg" | head -1 | cut -d '=' -f2- | cut -f1 -d"#" | xargs
}

# expand_home PATH -> PATH with a leading ~ expanded for the invoking user
expand_home() {
	local p="$1" home
	home="$(eval echo ~"${SUDO_USER:-$USER}")"
	case "$p" in
		"~") p="$home" ;;
		"~/"*) p="$home/${p:2}" ;;
	esac
	echo "${p%/}"
}

# slack MESSAGE -> post to the configured webhook (no-op when unset)
slack() {
	local webhook payload
	webhook="$(setting slackwebhook)"
	[ -n "$webhook" ] || return 0
	payload=$(python3 -c 'import json,sys; print(json.dumps({"text": sys.argv[1]}))' "$1")
	curl -s -o /dev/null -X POST -H 'Content-type: application/json' --data "$payload" "$webhook"
}

# status_set FILE KEY VALUE [KEY VALUE ...] -> merge into the dashboard status JSON.
# Values that parse as JSON (numbers, null, true/false) are stored as such.
status_set() {
	python3 - "$@" <<'PYEOF'
import json, os, sys
path, args = sys.argv[1], sys.argv[2:]
try:
    with open(path) as f:
        d = json.load(f)
except (OSError, ValueError):
    d = {}
for k, v in zip(args[::2], args[1::2]):
    try:
        d[k] = json.loads(v)
    except ValueError:
        d[k] = v
with open(path + ".tmp", "w") as f:
    json.dump(d, f)
os.replace(path + ".tmp", path)
PYEOF
}

# udev_props DRIVE -> udev's cdrom_id properties (media type, track counts)
udev_props() {
	udevadm info --query=property --name="$1" 2>/dev/null
}

# media_name DRIVE -> "CD", "DVD", "Blu-ray", "HD DVD" or "disc"
media_name() {
	local props
	props="$(udev_props "$1")"
	if grep -q '^ID_CDROM_MEDIA_BD' <<< "$props"; then echo "Blu-ray"
	elif grep -q '^ID_CDROM_MEDIA_HDDVD' <<< "$props"; then echo "HD DVD"
	elif grep -q '^ID_CDROM_MEDIA_DVD' <<< "$props"; then echo "DVD"
	elif grep -q '^ID_CDROM_MEDIA_CD' <<< "$props"; then echo "CD"
	else echo "disc"
	fi
}
