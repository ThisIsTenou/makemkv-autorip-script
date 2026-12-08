#!/bin/bash
# Classify the disc in a drive. Prints one word on stdout:
#   audio   - has audio tracks (audio CD or Enhanced CD)
#   video   - DVD-Video, Blu-ray (BDMV) or HD DVD folder structure found
#   data    - readable filesystem without a video structure (includes VCDs,
#             which MakeMKV can't rip)
#   unknown - couldn't inspect the filesystem; let MakeMKV decide
# Reasons go to stderr. Usage: ./detect_disc.sh /dev/sr0

DRIVE="$1"
SCRIPTROOT="$(dirname "$(realpath "$0")")"
. "$SCRIPTROOT/common.sh"

if [ -z "$DRIVE" ]; then
	echo "Usage: $0 [DRIVE]" >&2
	exit 1
fi

# 1. Audio: udev's cdrom_id knows the media type and audio track count without
#    any extra tools. cdparanoia is the fallback when udev has no media info.
PROPS="$(udev_props "$DRIVE")"
if grep -q '^ID_CDROM_MEDIA=1' <<< "$PROPS"; then
	if ! grep -qE '^ID_CDROM_MEDIA_(DVD|BD|HDDVD)' <<< "$PROPS" &&
		grep -qE '^ID_CDROM_MEDIA_TRACK_COUNT_AUDIO=[1-9]' <<< "$PROPS"; then
		echo "audio"
		exit 0
	fi
elif command -v cdparanoia >/dev/null 2>&1; then
	if cdparanoia -Q -d "$DRIVE" 2>&1 | grep -qE '^ +[0-9]+\. '; then
		echo "audio"
		exit 0
	fi
else
	echo "[WARN] $DRIVE: no udev media info and cdparanoia not installed; can't check for audio tracks" >&2
fi

# 2. Video vs data: list the filesystem without mounting and look for the
#    folders the video formats require. isoinfo reads ISO9660 (data CDs, and
#    the bridge filesystem on DVDs); 7z also reads UDF 2.5, which Blu-rays use.
VIDEO_DIRS='VIDEO_TS|BDMV|HVDVD_TS'
LISTING="$(mktemp)"
trap 'rm -f "$LISTING"' EXIT

if command -v isoinfo >/dev/null 2>&1 && isoinfo -f -i "$DRIVE" > "$LISTING" 2>/dev/null && [ -s "$LISTING" ]; then
	if grep -qiE "^/($VIDEO_DIRS)(/|;|$)" "$LISTING"; then
		echo "video"
		exit 0
	fi
	# An ISO9660 listing with no video folders could still be a Blu-ray with a
	# bridge filesystem, so only trust "data" if UDF can't be checked or agrees.
	ISO_SAYS_DATA=1
fi

for sz in 7z 7zz; do
	command -v "$sz" >/dev/null 2>&1 || continue
	if "$sz" l "$DRIVE" > "$LISTING" 2>/dev/null; then
		if grep -qiE "(^|[[:space:]])($VIDEO_DIRS)([/\\]|$)" "$LISTING"; then
			echo "video"
		else
			echo "data"
		fi
		exit 0
	fi
	break
done

if [ -n "$ISO_SAYS_DATA" ]; then
	echo "data"
	exit 0
fi

echo "[INFO] $DRIVE: couldn't list the filesystem (install genisoimage and/or p7zip-full for data disc detection)" >&2
echo "unknown"
