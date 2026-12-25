#!/bin/bash
set -euo pipefail

usage() {
	cat <<'EOF'
Usage:
  bash tools/mk-twrp-zip.sh [--system <system.img|system.img.zst>] [--zstd <arm64-zstd-binary>] <boot.img> <out.zip>
  bash tools/mk-twrp-zip.sh --restore <out.zip>

Build a brick-safe 2-in-1 TWRP / OrangeFox flashable ZIP for HakiOS on Xiaomi Pad 5 (nabu)
that flashes BOTH the full iPadOS system image and boot.img together in a single recovery flash.

Options:
  --system <path>        Bundle a raw APFS system image (NXSB at offset 32) or zstd-compressed
                         system image (.zst) inside the ZIP using ZIP_STORED so recovery
                         streams it directly without needing gigabytes of /tmp RAM.
  --zstd <binary>        Bundle an aarch64 ELF zstd binary as bin/zstd so .zst and .zst.part*
                         streaming works in any TWRP/OrangeFox even without system zstd.
  --restore <out.zip>    Pack a 1-tap restore ZIP that flashes the backed-up Android boot
                         image (/data/media/0/hakios-android-boot<slot>-backup.img) back to
                         the active A/B boot slot.

Interactive Modes (or filename override: *dualboot* / *standalone*):
  Vol+ : Dual-Boot (DSU, keeps Android, updates/installs DSU system + auto-backs up & flashes boot<slot>)
  Vol- : Standalone iPadOS (streams system to super, prepares full-size HFS+ userdata, flashes boot<slot>)
EOF
}

if [ $# -eq 0 ]; then
	usage >&2
	exit 1
fi

MODE="install"
SYSTEM_PATH=""
ZSTD_PATH=""
POSITIONAL=()

while [ $# -gt 0 ]; do
	case "$1" in
	-h|--help)
		usage
		exit 0
		;;
	--restore)
		MODE="restore"
		shift
		;;
	--system)
		if [ $# -lt 2 ]; then
			echo "mk-twrp-zip: --system requires a file path" >&2
			exit 1
		fi
		SYSTEM_PATH="$2"
		shift 2
		;;
	--zstd)
		if [ $# -lt 2 ]; then
			echo "mk-twrp-zip: --zstd requires a binary path" >&2
			exit 1
		fi
		ZSTD_PATH="$2"
		shift 2
		;;
	--)
		shift
		while [ $# -gt 0 ]; do
			POSITIONAL+=("$1")
			shift
		done
		break
		;;
	-*)
		echo "mk-twrp-zip: unknown option: $1" >&2
		usage >&2
		exit 1
		;;
	*)
		POSITIONAL+=("$1")
		shift
		;;
	esac
done

BOOT_IMG=""
OUT_ZIP=""

if [ "$MODE" = "restore" ]; then
	if [ -n "$SYSTEM_PATH" ] || [ -n "$ZSTD_PATH" ]; then
		echo "mk-twrp-zip: --restore cannot be combined with --system or --zstd" >&2
		exit 1
	fi
	if [ "${#POSITIONAL[@]}" -ne 1 ]; then
		usage >&2
		exit 1
	fi
	OUT_ZIP="${POSITIONAL[0]}"
else
	if [ "${#POSITIONAL[@]}" -ne 2 ]; then
		usage >&2
		exit 1
	fi
	BOOT_IMG="${POSITIONAL[0]}"
	OUT_ZIP="${POSITIONAL[1]}"
fi

if ! command -v python3 > /dev/null 2>&1; then
	echo "mk-twrp-zip: python3 is required to pack the ZIP archive" >&2
	exit 1
fi

SYSTEM_KIND="none"
SYSTEM_ENTRY=""
SYSTEM_SHA=""
SYSTEM_RAW_SIZE=""
SYSTEM_ZST_SHA=""
SYSTEM_ZST_SIZE=""
ZSTD_EMBEDDED="0"

if [ "$MODE" = "install" ]; then
	if [ ! -f "$BOOT_IMG" ] || [ ! -s "$BOOT_IMG" ]; then
		echo "mk-twrp-zip: boot image not found or empty: $BOOT_IMG" >&2
		exit 1
	fi
	magic=$(LC_ALL=C head -c 8 "$BOOT_IMG" | tr -d '\0')
	if [ "$magic" != "ANDROID!" ]; then
		echo "mk-twrp-zip: $BOOT_IMG does not look like an Android boot image (missing ANDROID! magic)" >&2
		exit 1
	fi

	if [ -n "$SYSTEM_PATH" ]; then
		if [ ! -f "$SYSTEM_PATH" ] || [ ! -s "$SYSTEM_PATH" ]; then
			echo "mk-twrp-zip: system image not found or empty: $SYSTEM_PATH" >&2
			exit 1
		fi
		SYSTEM_KIND=$(python3 - "$SYSTEM_PATH" <<'PY'
import sys

with open(sys.argv[1], "rb") as fh:
    hdr = fh.read(64)

if len(hdr) >= 36 and hdr[32:36] == b"NXSB":
    print("raw")
elif len(hdr) >= 4 and hdr[0:4] == b"\x28\xb5\x2f\xfd":
    print("zst")
else:
    print("unknown")
PY
)
		case "$SYSTEM_KIND" in
		raw)
			SYSTEM_ENTRY="system.img"
			SYSTEM_SHA=$(sha256sum "$SYSTEM_PATH" | awk '{print $1}')
			SYSTEM_RAW_SIZE=$(wc -c < "$SYSTEM_PATH" | tr -d ' ')
			;;
		zst)
			SYSTEM_ENTRY="system.img.zst"
			SYSTEM_ZST_SHA=$(sha256sum "$SYSTEM_PATH" | awk '{print $1}')
			SYSTEM_ZST_SIZE=$(wc -c < "$SYSTEM_PATH" | tr -d ' ')
			;;
		*)
			echo "mk-twrp-zip: $SYSTEM_PATH is neither a valid APFS image (NXSB at offset 32) nor a zstd archive (28 b5 2f fd)" >&2
			exit 1
			;;
		esac
	fi

	if [ -n "$ZSTD_PATH" ]; then
		if [ ! -f "$ZSTD_PATH" ] || [ ! -s "$ZSTD_PATH" ]; then
			echo "mk-twrp-zip: zstd binary not found or empty: $ZSTD_PATH" >&2
			exit 1
		fi
		if ! python3 - "$ZSTD_PATH" <<'PY'
import struct
import sys

with open(sys.argv[1], "rb") as fh:
    hdr = fh.read(24)

if len(hdr) < 20 or hdr[:4] != b"\x7fELF" or hdr[4] != 2 or hdr[5] != 1:
    sys.exit(1)
e_machine = struct.unpack_from("<H", hdr, 18)[0]
if e_machine != 183:  # EM_AARCH64
    sys.exit(1)
PY
		then
			echo "mk-twrp-zip: $ZSTD_PATH is not a little-endian 64-bit aarch64 ELF binary" >&2
			exit 1
		fi
		ZSTD_EMBEDDED="1"
	fi
fi

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

mkdir -p "$TMPDIR/META-INF/com/google/android"

cat > "$TMPDIR/META-INF/com/google/android/updater-script" <<'EOF'
# HakiOS TWRP/OrangeFox flashable ZIP (executed via update-binary)
EOF

if [ "$MODE" = "install" ]; then
	cp "$BOOT_IMG" "$TMPDIR/boot.img"
	BOOT_SHA=$(sha256sum "$TMPDIR/boot.img" | awk '{print $1}')
	BOOT_SIZE=$(wc -c < "$TMPDIR/boot.img" | tr -d ' ')
	printf '%s  boot.img\n' "$BOOT_SHA" > "$TMPDIR/boot.img.sha256"

	if [ "$SYSTEM_KIND" = "raw" ]; then
		printf '%s  system.img\n' "$SYSTEM_SHA" > "$TMPDIR/system.sha256"
	fi

	cat > "$TMPDIR/metadata.env" <<EOF
FORMAT_VERSION=2
BOOT_SHA256=$BOOT_SHA
BOOT_SIZE=$BOOT_SIZE
SYSTEM_EMBEDDED=$SYSTEM_KIND
SYSTEM_ENTRY=$SYSTEM_ENTRY
SYSTEM_SHA256=$SYSTEM_SHA
SYSTEM_RAW_SIZE=$SYSTEM_RAW_SIZE
SYSTEM_ZST_SHA256=$SYSTEM_ZST_SHA
SYSTEM_ZST_SIZE=$SYSTEM_ZST_SIZE
ZSTD_EMBEDDED=$ZSTD_EMBEDDED
EOF

	cat > "$TMPDIR/META-INF/com/google/android/update-binary" <<'UPDATE_BINARY_EOF'
#!/sbin/sh
# HakiOS 2-in-1 TWRP / OrangeFox flasher for Xiaomi Pad 5 (nabu)
# Flashes BOTH full iPadOS system image and boot.img in a single recovery flash:
#   Vol+ : Dual-Boot (DSU, keeps Android)
#   Vol- : Standalone iPadOS (super + full-size HFS+ userdata, replaces Android)

OUTFD="$2"
ZIPFILE="$3"
WORKDIR="/tmp/hakios-twrp-$$"
MOUNTED_METADATA=0
ZSTD_BIN=""
SYS_SOURCE_TYPE=""
SYS_SOURCE_PATH=""
SYS_SOURCE_DIR=""
SYS_SOURCE_DESC=""
SYS_NEEDS_ZSTD=0
SYS_EXPECTED_SIZE=""

SYSTEM_EMBEDDED="none"
SYSTEM_ENTRY=""
SYSTEM_SHA256=""
SYSTEM_RAW_SIZE=""
ZSTD_EMBEDDED="0"

ui_print() {
	if [ -n "$OUTFD" ] && [ -e "/proc/self/fd/$OUTFD" ]; then
		printf 'ui_print %s\nui_print\n' "$1" > "/proc/self/fd/$OUTFD"
	else
		printf '%s\n' "$1"
	fi
}

cleanup() {
	if [ "$MOUNTED_METADATA" = "1" ]; then
		umount /metadata 2>/dev/null || true
		MOUNTED_METADATA=0
	fi
	rm -rf "$WORKDIR"
}

abort() {
	ui_print "! ERROR: $1"
	ui_print "! Installation aborted."
	cleanup
	exit 1
}

trap 'cleanup' EXIT

find_sha256() {
	if command -v sha256sum >/dev/null 2>&1; then
		echo "sha256sum"
	elif command -v busybox >/dev/null 2>&1 && busybox sha256sum </dev/null >/dev/null 2>&1; then
		echo "busybox sha256sum"
	else
		echo ""
	fi
}

hash_file() {
	$SHA256_BIN "$1" | while IFS= read -r line; do
		set -- $line
		printf '%s\n' "$1"
		break
	done
}

hash_device_bytes() {
	_dev="$1"
	_len="$2"
	if head -c 1 /dev/zero >/dev/null 2>&1; then
		head -c "$_len" "$_dev" | $SHA256_BIN | while IFS= read -r line; do
			set -- $line
			printf '%s\n' "$1"
			break
		done
	else
		_blocks=$(( _len / 4096 ))
		_rem=$(( _len % 4096 ))
		(
			if [ "$_blocks" -gt 0 ]; then
				dd if="$_dev" bs=4096 count="$_blocks" 2>/dev/null
			fi
			if [ "$_rem" -gt 0 ]; then
				dd if="$_dev" bs=1 skip=$(( _blocks * 4096 )) count="$_rem" 2>/dev/null
			fi
		) | $SHA256_BIN | while IFS= read -r line; do
			set -- $line
			printf '%s\n' "$1"
			break
		done
	fi
}

resolve_block_dev() {
	_name="$1"
	if [ -b "/dev/block/bootdevice/by-name/${_name}" ] || [ -e "/dev/block/bootdevice/by-name/${_name}" ]; then
		echo "/dev/block/bootdevice/by-name/${_name}"
	elif [ -b "/dev/block/by-name/${_name}" ] || [ -e "/dev/block/by-name/${_name}" ]; then
		echo "/dev/block/by-name/${_name}"
	else
		echo ""
	fi
}

zip_has_entry() {
	_target="$1"
	if command -v awk >/dev/null 2>&1; then
		unzip -l "$ZIPFILE" 2>/dev/null | awk -v e="$_target" '$NF == e { f=1 } END { exit !f }'
	else
		unzip -l "$ZIPFILE" 2>/dev/null | grep -Eq "(^|[[:space:]])${_target}\$"
	fi
}

setup_zstd() {
	ZSTD_BIN=""
	if [ "$ZSTD_EMBEDDED" = "1" ] || zip_has_entry "bin/zstd"; then
		if unzip -o "$ZIPFILE" bin/zstd -d "$WORKDIR" >/dev/null 2>&1 && [ -s "$WORKDIR/bin/zstd" ]; then
			chmod 755 "$WORKDIR/bin/zstd" 2>/dev/null || true
			if "$WORKDIR/bin/zstd" -V >/dev/null 2>&1; then
				ZSTD_BIN="$WORKDIR/bin/zstd"
				ui_print "- Using bundled aarch64 zstd"
				return 0
			fi
		fi
	fi
	if command -v zstd >/dev/null 2>&1; then
		ZSTD_BIN="zstd"
		ui_print "- Using recovery zstd: $(command -v zstd)"
	elif command -v busybox >/dev/null 2>&1 && busybox zstd -V >/dev/null 2>&1; then
		ZSTD_BIN="busybox zstd"
		ui_print "- Using recovery busybox zstd"
	fi
}

read_vol_key() {
	if ! command -v getevent >/dev/null 2>&1; then
		echo "unavailable"
		return 1
	fi
	_tmpkey="$WORKDIR/volkey.out"
	while true; do
		rm -f "$_tmpkey"
		getevent -lc 1 2>/dev/null > "$_tmpkey" || {
			echo "unavailable"
			return 1
		}
		if grep -qE 'KEY_VOLUMEUP.*DOWN|0001 0073 00000001' "$_tmpkey"; then
			echo "up"
			return 0
		elif grep -qE 'KEY_VOLUMEDOWN.*DOWN|0001 0072 00000001' "$_tmpkey"; then
			echo "down"
			return 0
		fi
	done
}

check_device_nabu() {
	_p_dev=$(getprop ro.product.device 2>/dev/null || true)
	_p_prod=$(getprop ro.build.product 2>/dev/null || true)
	_p_vdev=$(getprop ro.product.vendor.device 2>/dev/null || true)
	_dt_model=""
	if [ -r /proc/device-tree/model ]; then
		_dt_model=$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || true)
	fi

	ui_print "- Device props: device=${_p_dev:-<unset>} product=${_p_prod:-<unset>} vendor=${_p_vdev:-<unset>}"
	if [ -n "$_dt_model" ]; then
		ui_print "- Device tree model: $_dt_model"
	fi

	for _val in "$_p_dev" "$_p_prod" "$_p_vdev" "$_dt_model"; do
		case "$_val" in
		*[Ee]lish*|*[Ee]numa*|*[Dd]agu*|*[Pp]ipa*)
			abort "Unsupported device detected ($_val). This package is ONLY for Xiaomi Pad 5 (nabu)!"
			;;
		esac
	done

	_matched=0
	for _prop in "$_p_dev" "$_p_prod" "$_p_vdev"; do
		if [ -n "$_prop" ]; then
			case "$_prop" in
			nabu|NABU)
				_matched=1
				;;
			*)
				abort "Unsupported device '$_prop'. This package is ONLY for Xiaomi Pad 5 (nabu)!"
				;;
			esac
		fi
	done

	if [ "$_matched" = "0" ]; then
		case "$_dt_model" in
		*[Nn]abu*)
			_matched=1
			;;
		esac
	fi

	if [ "$_matched" != "1" ]; then
		abort "Could not verify device is Xiaomi Pad 5 (nabu). Refusing to flash."
	fi
	ui_print "- Device verified: Xiaomi Pad 5 (nabu)"
}

detect_slot() {
	SLOT=""
	if [ -r /proc/cmdline ]; then
		for _arg in $(cat /proc/cmdline 2>/dev/null); do
			case "$_arg" in
			androidboot.slot_suffix=*)
				SLOT="${_arg#androidboot.slot_suffix=}"
				;;
			esac
		done
	fi
	if [ -z "$SLOT" ]; then
		SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
	fi
	case "$SLOT" in
	a) SLOT="_a" ;;
	b) SLOT="_b" ;;
	_a|_b) ;;
	*)
		abort "Could not detect active A/B slot (got '${SLOT:-<empty>}')."
		;;
	esac
	ui_print "- Active A/B slot: $SLOT"
}

select_install_mode() {
	_zipbase=$(basename "$ZIPFILE" 2>/dev/null || echo "$ZIPFILE")
	case "$_zipbase" in
	*[Ss][Tt][Aa][Nn][Dd][Aa][Ll][Oo][Nn][Ee]*)
		INSTALL_MODE="standalone"
		ui_print "- Mode override from ZIP filename: Standalone iPadOS"
		return 0
		;;
	*[Dd][Uu][Aa][Ll][Bb][Oo][Oo][Tt]*)
		INSTALL_MODE="dualboot"
		ui_print "- Mode override from ZIP filename: Dual-Boot (DSU)"
		return 0
		;;
	esac

	ui_print " "
	ui_print "------------------------------------------------"
	ui_print " Select HakiOS Installation Mode:"
	ui_print "   [Vol+] Dual-Boot (DSU, keeps Android)"
	ui_print "          Flashes system + boot${SLOT}"
	ui_print "   [Vol-] Standalone iPadOS (super + userdata,"
	ui_print "          full storage, REPLACES Android)"
	ui_print "          Flashes system + boot${SLOT}"
	ui_print "------------------------------------------------"
	ui_print " Waiting for volume key..."

	_key=$(read_vol_key || echo "unavailable")
	case "$_key" in
	up)
		INSTALL_MODE="dualboot"
		ui_print "- Selected: Dual-Boot (DSU, keeps Android)"
		;;
	down)
		INSTALL_MODE="standalone"
		ui_print "- Selected: Standalone iPadOS (super + userdata)"
		;;
	*)
		INSTALL_MODE="dualboot"
		ui_print "! getevent unavailable; defaulting safely to Dual-Boot (DSU)."
		;;
	esac
}

check_raw_in_dir() {
	_dir="$1"
	[ -n "$_dir" ] && [ -d "$_dir" ] || return 1
	for _name in system.img system18-ipad.apfs system27-ipad.apfs; do
		if [ -f "$_dir/$_name" ] && [ -s "$_dir/$_name" ]; then
			SYS_SOURCE_TYPE="file_raw"
			SYS_SOURCE_PATH="$_dir/$_name"
			SYS_SOURCE_DESC="$_dir/$_name"
			SYS_NEEDS_ZSTD=0
			SYS_EXPECTED_SIZE=$(wc -c < "$SYS_SOURCE_PATH" | tr -d ' ')
			return 0
		fi
	done
	return 1
}

check_zst_in_dir() {
	_dir="$1"
	[ -n "$_dir" ] && [ -d "$_dir" ] || return 1
	for _name in system.img.zst system18-ipad.apfs.zst system27-ipad.apfs.zst; do
		if [ -f "$_dir/$_name" ] && [ -s "$_dir/$_name" ]; then
			SYS_SOURCE_TYPE="file_zst"
			SYS_SOURCE_PATH="$_dir/$_name"
			SYS_SOURCE_DESC="$_dir/$_name"
			SYS_NEEDS_ZSTD=1
			SYS_EXPECTED_SIZE=""
			return 0
		fi
	done
	return 1
}

check_zst_parts_in_dir() {
	_dir="$1"
	[ -n "$_dir" ] && [ -d "$_dir" ] || return 1
	if [ -f "$_dir/system.img.zst.part00" ] && [ -s "$_dir/system.img.zst.part00" ]; then
		SYS_SOURCE_TYPE="file_zst_parts"
		SYS_SOURCE_DIR="$_dir"
		SYS_SOURCE_DESC="$_dir/system.img.zst.part*"
		SYS_NEEDS_ZSTD=1
		SYS_EXPECTED_SIZE=""
		return 0
	fi
	return 1
}

locate_system_source() {
	SYS_SOURCE_TYPE=""
	SYS_SOURCE_PATH=""
	SYS_SOURCE_DIR=""
	SYS_SOURCE_DESC=""
	SYS_NEEDS_ZSTD=0
	SYS_EXPECTED_SIZE=""

	# Priority 1: Embedded system.img inside ZIP
	if [ "$SYSTEM_EMBEDDED" = "raw" ] || zip_has_entry "system.img"; then
		SYS_SOURCE_TYPE="zip_raw"
		SYS_SOURCE_DESC="embedded system.img in ZIP"
		SYS_NEEDS_ZSTD=0
		SYS_EXPECTED_SIZE="$SYSTEM_RAW_SIZE"
		return 0
	fi

	# Priority 2: Embedded system.img.zst inside ZIP
	if [ "$SYSTEM_EMBEDDED" = "zst" ] || zip_has_entry "system.img.zst"; then
		SYS_SOURCE_TYPE="zip_zst"
		SYS_SOURCE_DESC="embedded system.img.zst in ZIP"
		SYS_NEEDS_ZSTD=1
		SYS_EXPECTED_SIZE=""
		return 0
	fi

	_zipdir=$(dirname "$ZIPFILE" 2>/dev/null || echo "")

	# Priority 3: Raw system.img / system18-ipad.apfs / system27-ipad.apfs
	if check_raw_in_dir "$_zipdir"; then
		return 0
	fi
	for _d in /data/media/0/Download /data/media/0 /sdcard/Download /sdcard /external_sd /usb_otg; do
		if check_raw_in_dir "$_d"; then
			return 0
		fi
	done

	# Priority 4: Single system.img.zst
	if check_zst_in_dir "$_zipdir"; then
		return 0
	fi
	for _d in /data/media/0/Download /data/media/0 /sdcard/Download /sdcard /external_sd /usb_otg; do
		if check_zst_in_dir "$_d"; then
			return 0
		fi
	done

	# Priority 5: Split system.img.zst.part00 (+ part01, ...)
	if check_zst_parts_in_dir "$_zipdir"; then
		return 0
	fi
	for _d in /data/media/0/Download /data/media/0 /sdcard/Download /sdcard /external_sd /usb_otg; do
		if check_zst_parts_in_dir "$_d"; then
			return 0
		fi
	done

	return 1
}

print_system_search_help() {
	ui_print "! Could not find a HakiOS system image."
	ui_print "  Searched (in priority order):"
	ui_print "    1. Embedded system.img / system.img.zst in ZIP"
	ui_print "    2. Raw system.img / system18-ipad.apfs / system27-ipad.apfs"
	ui_print "    3. Single system.img.zst"
	ui_print "    4. Split system.img.zst.part00 (+ part01, ...)"
	ui_print "  Folders checked:"
	ui_print "    $(dirname "$ZIPFILE" 2>/dev/null || echo '<zip dir>')"
	ui_print "    /data/media/0/Download, /data/media/0"
	ui_print "    /sdcard/Download, /sdcard, /external_sd, /usb_otg"
}

stream_system_image() {
	case "$SYS_SOURCE_TYPE" in
	zip_raw)
		unzip -p "$ZIPFILE" system.img
		;;
	zip_zst)
		unzip -p "$ZIPFILE" system.img.zst | $ZSTD_BIN -dc
		;;
	file_raw)
		cat "$SYS_SOURCE_PATH"
		;;
	file_zst)
		$ZSTD_BIN -dc "$SYS_SOURCE_PATH"
		;;
	file_zst_parts)
		cat "$SYS_SOURCE_DIR"/system.img.zst.part* | $ZSTD_BIN -dc
		;;
	*)
		return 1
		;;
	esac
}

verify_system_stream_header() {
	if [ "$SYS_NEEDS_ZSTD" = "1" ] && [ -z "$ZSTD_BIN" ]; then
		ui_print "! System image ($SYS_SOURCE_DESC) is zstd-compressed,"
		ui_print "  but no zstd binary is available in recovery or in this ZIP."
		abort "zstd is required to stream $SYS_SOURCE_DESC. Use OrangeFox or build ZIP with --zstd."
	fi

	ui_print "- Verifying APFS container magic (NXSB) from stream..."
	rm -f "$WORKDIR/apfs_hdr.bin"
	stream_system_image 2>/dev/null | dd bs=4096 count=1 of="$WORKDIR/apfs_hdr.bin" 2>/dev/null || true

	if [ ! -s "$WORKDIR/apfs_hdr.bin" ]; then
		abort "Could not read APFS header from $SYS_SOURCE_DESC. No partitions were modified."
	fi

	_apfs_magic=$(dd if="$WORKDIR/apfs_hdr.bin" bs=1 skip=32 count=4 2>/dev/null | tr -cd 'A-Za-z0-9')
	if [ "$_apfs_magic" != "NXSB" ]; then
		abort "Invalid APFS image in $SYS_SOURCE_DESC (expected NXSB at offset 32, got '${_apfs_magic:-<none>}'). No partitions were modified."
	fi

	if [ -z "$SYS_EXPECTED_SIZE" ] && command -v od >/dev/null 2>&1; then
		_blk_sz=$(od -An -tu4 -j 36 -N 4 "$WORKDIR/apfs_hdr.bin" 2>/dev/null | tr -d ' \t\n\r')
		_blk_lo=$(od -An -tu4 -j 40 -N 4 "$WORKDIR/apfs_hdr.bin" 2>/dev/null | tr -d ' \t\n\r')
		_blk_hi=$(od -An -tu4 -j 44 -N 4 "$WORKDIR/apfs_hdr.bin" 2>/dev/null | tr -d ' \t\n\r')
		if [ -n "$_blk_sz" ] && [ -n "$_blk_lo" ] && [ "$_blk_hi" = "0" ] && [ "$_blk_sz" -gt 0 ] 2>/dev/null; then
			SYS_EXPECTED_SIZE=$(( _blk_sz * _blk_lo ))
		fi
	fi

	if [ -n "$SYS_EXPECTED_SIZE" ]; then
		ui_print "- Verified APFS container (NXSB, $SYS_EXPECTED_SIZE bytes)"
	else
		ui_print "- Verified APFS container header (NXSB)"
	fi
}

detect_dsu_state() {
	DSU_EXISTS=0
	DSU_SLOT=""
	_dsu_meta="/metadata/gsi/dsu"
	if [ ! -d "$_dsu_meta" ] && [ -d /metadata ]; then
		if ! grep -q ' /metadata ' /proc/mounts 2>/dev/null; then
			if mount -o ro /metadata 2>/dev/null; then
				MOUNTED_METADATA=1
			fi
		fi
	fi

	if [ -r "$_dsu_meta/active" ]; then
		DSU_SLOT=$(tr -d '\r\n \t' < "$_dsu_meta/active" 2>/dev/null || true)
	fi

	if [ -d "$_dsu_meta" ]; then
		for _entry in "$_dsu_meta"/*; do
			if [ -e "$_entry" ]; then
				DSU_EXISTS=1
				if [ -z "$DSU_SLOT" ] && [ -f "$_entry/lp_metadata" ]; then
					DSU_SLOT=$(basename "$_entry")
				fi
			fi
		done
	fi
}

find_existing_dsu_image() {
	DSU_IMG_TARGET=""
	for _cand in \
		"/data/gsi/dsu/${DSU_SLOT}/system_gsi.img.0000" \
		"/data/gsi/dsu/dsu/system_gsi.img.0000" \
		"/data/gsi/dsu/system_gsi.img.0000" \
		"/data/gsi/dsu/system_gsi.img"; do
		case "$_cand" in
		*"//"*) continue ;;
		esac
		if [ -f "$_cand" ] && [ -s "$_cand" ] && [ -w "$_cand" ]; then
			DSU_IMG_TARGET="$_cand"
			return 0
		fi
	done
	return 1
}

backup_android_boot() {
	BACKUP_DIR="/data/media/0"
	BACKUP_PATH="${BACKUP_DIR}/hakios-android-boot${SLOT}-backup.img"
	if [ -d "$BACKUP_DIR" ] && [ -w "$BACKUP_DIR" ]; then
		if [ -s "$BACKUP_PATH" ]; then
			ui_print "- Keeping existing Android boot backup:"
			ui_print "  $BACKUP_PATH"
		else
			ui_print "- Backing up current Android boot${SLOT} to:"
			ui_print "  $BACKUP_PATH"
			if dd if="$BOOT_DEV" of="$BACKUP_PATH" bs=4096 conv=fsync 2>/dev/null; then
				sync
				BACKUP_SHA=$(hash_file "$BACKUP_PATH")
				printf '%s  %s\n' "$BACKUP_SHA" "hakios-android-boot${SLOT}-backup.img" > "${BACKUP_PATH}.sha256"
				ui_print "- Backup complete (SHA-256: $BACKUP_SHA)"
			else
				rm -f "$BACKUP_PATH" "${BACKUP_PATH}.sha256"
				ui_print "! WARNING: Could not back up boot${SLOT} to $BACKUP_PATH (continuing)."
			fi
		fi
	else
		ui_print "! WARNING: $BACKUP_DIR is not mounted/writable."
		ui_print "  Skipping automatic Android boot backup."
	fi
}

flash_and_verify_boot() {
	ui_print "- Flashing HakiOS boot.img ($IMG_SIZE bytes) to boot${SLOT}..."
	dd if="$WORKDIR/boot.img" of="$BOOT_DEV" bs=4096 conv=fsync 2>/dev/null || abort "dd failed while writing $BOOT_DEV!"
	sync

	ui_print "- Verifying flashed bytes on boot${SLOT}..."
	WRITTEN_SHA=$(hash_device_bytes "$BOOT_DEV" "$IMG_SIZE")
	if [ "$WRITTEN_SHA" != "$EXPECTED_SHA" ]; then
		ui_print "! CRITICAL: Post-flash verification FAILED!"
		ui_print "! Expected: $EXPECTED_SHA"
		ui_print "! Readback: $WRITTEN_SHA"
		ui_print "! Do NOT reboot. Flash hakios-restore-android-twrp.zip"
		ui_print "! or restore your stock boot image via fastboot."
		abort "Post-flash SHA-256 verification failed."
	fi
	ui_print "- Post-flash boot${SLOT} verification passed!"
}

prompt_boot_only_or_abort() {
	_reason="$1"
	ui_print " "
	ui_print "************************************************"
	ui_print " $_reason"
	if [ "$DSU_EXISTS" = "1" ]; then
		ui_print " Existing DSU slot detected in /metadata/gsi/dsu."
		ui_print "   [Vol+] Flash boot.img only (keep existing DSU)"
		ui_print "   [Vol-] Abort (no partitions modified)"
		ui_print "************************************************"
		_bo_key=$(read_vol_key || echo "unavailable")
		if [ "$_bo_key" = "up" ]; then
			ui_print "- Continuing with boot.img-only flash (keeping existing DSU)."
			return 0
		fi
		abort "Cancelled by user. Decrypt /data in TWRP or update via HakiOS Installer APK."
	else
		ui_print " No existing DSU installation was found."
		ui_print " To complete Dual-Boot setup:"
		ui_print "   1. Decrypt /data in TWRP/OrangeFox (if encrypted), OR"
		ui_print "   2. Boot Android and run HakiOS Installer APK"
		ui_print "      (or 'bash scripts/install-dsu.sh') once to"
		ui_print "      create the DSU slot, then re-flash this ZIP."
		ui_print "   3. Or re-flash and press [Vol-] for Standalone."
		ui_print "************************************************"
		abort "DSU system image could not be installed in recovery. No partitions were modified."
	fi
}

run_dualboot_install() {
	detect_dsu_state

	DATA_WRITABLE=0
	if [ -d /data/media/0 ] && [ -w /data/media/0 ]; then
		DATA_WRITABLE=1
	elif [ -d /data/gsi ] && [ -w /data/gsi ]; then
		DATA_WRITABLE=1
	fi

	DSU_UPDATED=0

	if locate_system_source; then
		ui_print "- Found system image: $SYS_SOURCE_DESC"
		verify_system_stream_header

		if [ "$DATA_WRITABLE" = "1" ]; then
			if find_existing_dsu_image; then
				_split_sibling="${DSU_IMG_TARGET%.0000}.0001"
				_existing_dsu_size=$(wc -c < "$DSU_IMG_TARGET" | tr -d ' ')
				if [ "$_split_sibling" != "$DSU_IMG_TARGET" ] && [ -e "$_split_sibling" ]; then
					ui_print "! Existing DSU image uses multi-part extents ($_split_sibling)."
				elif [ -n "$SYS_EXPECTED_SIZE" ] && [ "$_existing_dsu_size" -gt 0 ] && [ "$SYS_EXPECTED_SIZE" -gt "$_existing_dsu_size" ]; then
					ui_print "! New system image ($SYS_EXPECTED_SIZE bytes) exceeds existing"
					ui_print "  DSU allocation ($_existing_dsu_size bytes); cannot overwrite in-place."
				elif [ "$_existing_dsu_size" -gt 0 ]; then
					ui_print "- Updating existing DSU image in-place (preserving userdata_gsi):"
					ui_print "  $DSU_IMG_TARGET"
					rm -f "$WORKDIR/stream.rc"
					(
						stream_system_image
						printf '%s\n' "$?" > "$WORKDIR/stream.rc"
					) | dd of="$DSU_IMG_TARGET" bs=4M conv=notrunc,fsync 2>/dev/null || abort "dd failed while updating $DSU_IMG_TARGET!"
					_stream_rc=$(cat "$WORKDIR/stream.rc" 2>/dev/null || echo "1")
					if [ "$_stream_rc" != "0" ]; then
						abort "System image stream failed (exit code $_stream_rc) while updating DSU!"
					fi
					sync
					DSU_UPDATED=1
					DSU_EXISTS=1
					ui_print "- DSU system image updated cleanly!"
				fi
			fi

			if [ "$DSU_UPDATED" = "0" ] && command -v gsi_tool >/dev/null 2>&1 && gsi_tool status >/dev/null 2>&1; then
				if [ -n "$SYS_EXPECTED_SIZE" ]; then
					ui_print "- Installing full system image to DSU via gsi_tool ($SYS_EXPECTED_SIZE bytes)..."
					if gsi_tool status 2>/dev/null | grep -q "^installed"; then
						gsi_tool wipe >/dev/null 2>&1 || true
					fi
					rm -f "$WORKDIR/stream.rc"
					(
						stream_system_image
						printf '%s\n' "$?" > "$WORKDIR/stream.rc"
					) | gsi_tool install --gsi-size "$SYS_EXPECTED_SIZE" --userdata-size 2147483648 >/dev/null 2>&1 || abort "gsi_tool install failed!"
					_stream_rc=$(cat "$WORKDIR/stream.rc" 2>/dev/null || echo "1")
					if [ "$_stream_rc" != "0" ]; then
						abort "System image stream failed (exit code $_stream_rc) during gsi_tool install!"
					fi
					gsi_tool disable >/dev/null 2>&1 || true
					sync
					DSU_UPDATED=1
					DSU_EXISTS=1
					ui_print "- DSU slot created and populated cleanly!"
				fi
			fi

			if [ "$DSU_UPDATED" = "0" ]; then
				prompt_boot_only_or_abort "Cannot create/resize DSU slot in recovery (no gsi_tool)."
			fi
		else
			prompt_boot_only_or_abort "/data is encrypted or not mounted; cannot update DSU."
		fi
	else
		print_system_search_help
		prompt_boot_only_or_abort "No system image found for Dual-Boot update."
	fi

	backup_android_boot
	flash_and_verify_boot

	ui_print "================================================"
	if [ "$DSU_UPDATED" = "1" ]; then
		ui_print "  Done! HakiOS Dual-Boot (system + boot${SLOT}) flashed."
	else
		ui_print "  Done! HakiOS Dual-Boot boot${SLOT} flashed."
	fi
	ui_print "  To revert to Android later, flash"
	ui_print "  hakios-restore-android-twrp.zip in TWRP."
	ui_print "================================================"
}

run_standalone_install() {
	SUPER_DEV=$(resolve_block_dev "super")
	USERDATA_DEV=$(resolve_block_dev "userdata")

	if [ -z "$SUPER_DEV" ]; then
		abort "super partition device not found (/dev/block/by-name/super)."
	fi
	if [ -z "$USERDATA_DEV" ]; then
		abort "userdata partition device not found (/dev/block/by-name/userdata)."
	fi

	if ! locate_system_source; then
		print_system_search_help
		abort "System image not found. No partitions were modified."
	fi
	ui_print "- Found system image: $SYS_SOURCE_DESC"

	verify_system_stream_header

	if [ -n "$SYS_EXPECTED_SIZE" ] && command -v blockdev >/dev/null 2>&1; then
		SUPER_SIZE=$(blockdev --getsize64 "$SUPER_DEV" 2>/dev/null || echo "")
		if [ -n "$SUPER_SIZE" ] && [ "$SYS_EXPECTED_SIZE" -gt "$SUPER_SIZE" ]; then
			abort "System image ($SYS_EXPECTED_SIZE bytes) is larger than super ($SUPER_SIZE bytes)!"
		fi
	fi

	ui_print " "
	ui_print "************************************************"
	ui_print " WARNING: STANDALONE MODE OVERWRITES ANDROID!"
	ui_print "   super      <- $SYS_SOURCE_DESC"
	ui_print "   boot${SLOT}     <- HakiOS boot.img"
	ui_print "   userdata   <- full-size HFS+ (16 MiB wipe"
	ui_print "                 if not already HFS+)"
	ui_print "************************************************"
	ui_print " Press [Vol-] again to CONFIRM, or [Vol+] to CANCEL."

	_confirm=$(read_vol_key || echo "unavailable")
	if [ "$_confirm" != "down" ]; then
		abort "Standalone install cancelled by user (no partitions were modified)."
	fi

	ui_print "- Streaming full APFS system image to super (this may take 1-3 minutes)..."
	rm -f "$WORKDIR/stream.rc"
	(
		stream_system_image
		printf '%s\n' "$?" > "$WORKDIR/stream.rc"
	) | dd of="$SUPER_DEV" bs=4M conv=fsync 2>/dev/null || abort "dd failed while writing $SUPER_DEV!"
	_stream_rc=$(cat "$WORKDIR/stream.rc" 2>/dev/null || echo "1")
	if [ "$_stream_rc" != "0" ]; then
		abort "System image stream failed (exit code $_stream_rc) while writing $SUPER_DEV!"
	fi
	sync
	ui_print "- Finished streaming APFS system image to super."

	ui_print "- Inspecting userdata for existing HFS+ volume..."
	_hfs_sig=$(dd if="$USERDATA_DEV" bs=1 skip=1024 count=2 2>/dev/null | tr -cd 'A-Za-z0-9+')
	_wipe_userdata=0
	if [ "$_hfs_sig" = "H+" ] || [ "$_hfs_sig" = "HX" ]; then
		ui_print " "
		ui_print "------------------------------------------------"
		ui_print " Existing HFS+ iPadOS userdata detected!"
		ui_print "   [Vol+] Keep existing iPadOS apps & data"
		ui_print "   [Vol-] Clean wipe (zero first 16 MiB for"
		ui_print "          fresh full-size HFS+ on first boot)"
		ui_print "------------------------------------------------"
		_ud_key=$(read_vol_key || echo "up")
		if [ "$_ud_key" = "down" ]; then
			_wipe_userdata=1
			ui_print "- Selected: Clean wipe userdata (16 MiB)"
		else
			_wipe_userdata=0
			ui_print "- Selected: Keeping existing HFS+ iPadOS data"
		fi
	else
		ui_print " "
		ui_print "------------------------------------------------"
		ui_print " Android userdata detected (non-HFS+)."
		ui_print "   [Vol-] Confirm wiping first 16 MiB so XNU"
		ui_print "          init creates full-size HFS+ on boot"
		ui_print "   [Vol+] Skip userdata wipe"
		ui_print "------------------------------------------------"
		_ud_key=$(read_vol_key || echo "down")
		if [ "$_ud_key" = "down" ]; then
			_wipe_userdata=1
			ui_print "- Confirmed: Zeroing first 16 MiB of userdata"
		else
			_wipe_userdata=0
			ui_print "- Skipped userdata wipe (per user choice)"
		fi
	fi

	if [ "$_wipe_userdata" = "1" ]; then
		umount /sdcard 2>/dev/null || true
		umount /data/media/0 2>/dev/null || true
		umount /data 2>/dev/null || true
		ui_print "- Zeroing first 16 MiB of userdata so XNU init creates full-size HFS+..."
		dd if=/dev/zero of="$USERDATA_DEV" bs=4M count=4 conv=fsync 2>/dev/null || abort "Failed to zero userdata header!"
		sync
	fi

	flash_and_verify_boot

	ui_print "================================================"
	ui_print "  Done! Standalone HakiOS (system + boot${SLOT}) installed!"
	ui_print "  Reboot System to boot straight into iPadOS."
	ui_print "  (First boot formats full-size HFS+ userdata.)"
	ui_print "================================================"
}

ui_print "================================================"
ui_print "  HakiOS 2-in-1 Flasher for Xiaomi Pad 5 (nabu)"
ui_print "================================================"

SHA256_BIN=$(find_sha256)
if [ -z "$SHA256_BIN" ]; then
	abort "sha256sum is not available in this recovery environment."
fi

check_device_nabu
detect_slot

BOOT_DEV=$(resolve_block_dev "boot${SLOT}")
if [ -z "$BOOT_DEV" ]; then
	abort "Boot partition device not found: boot${SLOT}"
fi
ui_print "- Target boot partition: $BOOT_DEV"

mkdir -p "$WORKDIR" || abort "Failed to create temporary directory $WORKDIR"

if zip_has_entry "metadata.env"; then
	if unzip -o "$ZIPFILE" metadata.env -d "$WORKDIR" >/dev/null 2>&1 && [ -r "$WORKDIR/metadata.env" ]; then
		. "$WORKDIR/metadata.env"
	fi
fi

setup_zstd

ui_print "- Extracting boot.img and checksum..."
unzip -o "$ZIPFILE" boot.img boot.img.sha256 -d "$WORKDIR" >/dev/null 2>&1 || abort "Failed to extract boot.img from ZIP."

if [ ! -s "$WORKDIR/boot.img" ] || [ ! -s "$WORKDIR/boot.img.sha256" ]; then
	abort "Extracted boot.img or boot.img.sha256 is missing or empty."
fi

read -r EXPECTED_SHA _ < "$WORKDIR/boot.img.sha256"
if [ -z "$EXPECTED_SHA" ]; then
	abort "Could not read expected SHA-256 from boot.img.sha256."
fi

ACTUAL_IMG_SHA=$(hash_file "$WORKDIR/boot.img")
if [ "$ACTUAL_IMG_SHA" != "$EXPECTED_SHA" ]; then
	abort "boot.img SHA-256 mismatch! Expected $EXPECTED_SHA, got $ACTUAL_IMG_SHA"
fi
ui_print "- Verified boot.img SHA-256: $EXPECTED_SHA"

IMG_SIZE=$(wc -c < "$WORKDIR/boot.img" | tr -d ' ')
if command -v blockdev >/dev/null 2>&1; then
	PART_SIZE=$(blockdev --getsize64 "$BOOT_DEV" 2>/dev/null || echo "")
	if [ -n "$PART_SIZE" ] && [ "$IMG_SIZE" -gt "$PART_SIZE" ]; then
		abort "boot.img ($IMG_SIZE bytes) is larger than $BOOT_DEV ($PART_SIZE bytes)!"
	fi
fi

select_install_mode

if [ "$INSTALL_MODE" = "standalone" ]; then
	run_standalone_install
else
	run_dualboot_install
fi

exit 0
UPDATE_BINARY_EOF
else
	cat > "$TMPDIR/META-INF/com/google/android/update-binary" <<'RESTORE_BINARY_EOF'
#!/sbin/sh
# HakiOS TWRP / OrangeFox 1-tap Android boot restorer for Xiaomi Pad 5 (nabu)

OUTFD="$2"

ui_print() {
	if [ -n "$OUTFD" ] && [ -e "/proc/self/fd/$OUTFD" ]; then
		printf 'ui_print %s\nui_print\n' "$1" > "/proc/self/fd/$OUTFD"
	else
		printf '%s\n' "$1"
	fi
}

abort() {
	ui_print "! ERROR: $1"
	ui_print "! Restore aborted."
	exit 1
}

find_sha256() {
	if command -v sha256sum >/dev/null 2>&1; then
		echo "sha256sum"
	elif command -v busybox >/dev/null 2>&1 && busybox sha256sum </dev/null >/dev/null 2>&1; then
		echo "busybox sha256sum"
	else
		echo ""
	fi
}

hash_file() {
	$SHA256_BIN "$1" | while IFS= read -r line; do
		set -- $line
		printf '%s\n' "$1"
		break
	done
}

hash_device_bytes() {
	_dev="$1"
	_len="$2"
	if head -c 1 /dev/zero >/dev/null 2>&1; then
		head -c "$_len" "$_dev" | $SHA256_BIN | while IFS= read -r line; do
			set -- $line
			printf '%s\n' "$1"
			break
		done
	else
		_blocks=$(( _len / 4096 ))
		_rem=$(( _len % 4096 ))
		(
			if [ "$_blocks" -gt 0 ]; then
				dd if="$_dev" bs=4096 count="$_blocks" 2>/dev/null
			fi
			if [ "$_rem" -gt 0 ]; then
				dd if="$_dev" bs=1 skip=$(( _blocks * 4096 )) count="$_rem" 2>/dev/null
			fi
		) | $SHA256_BIN | while IFS= read -r line; do
			set -- $line
			printf '%s\n' "$1"
			break
		done
	fi
}

resolve_block_dev() {
	_name="$1"
	if [ -b "/dev/block/bootdevice/by-name/${_name}" ] || [ -e "/dev/block/bootdevice/by-name/${_name}" ]; then
		echo "/dev/block/bootdevice/by-name/${_name}"
	elif [ -b "/dev/block/by-name/${_name}" ] || [ -e "/dev/block/by-name/${_name}" ]; then
		echo "/dev/block/by-name/${_name}"
	else
		echo ""
	fi
}

check_device_nabu() {
	_p_dev=$(getprop ro.product.device 2>/dev/null || true)
	_p_prod=$(getprop ro.build.product 2>/dev/null || true)
	_p_vdev=$(getprop ro.product.vendor.device 2>/dev/null || true)
	_dt_model=""
	if [ -r /proc/device-tree/model ]; then
		_dt_model=$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || true)
	fi

	for _val in "$_p_dev" "$_p_prod" "$_p_vdev" "$_dt_model"; do
		case "$_val" in
		*[Ee]lish*|*[Ee]numa*|*[Dd]agu*|*[Pp]ipa*)
			abort "Unsupported device detected ($_val). This package is ONLY for Xiaomi Pad 5 (nabu)!"
			;;
		esac
	done

	_matched=0
	for _prop in "$_p_dev" "$_p_prod" "$_p_vdev"; do
		if [ -n "$_prop" ]; then
			case "$_prop" in
			nabu|NABU)
				_matched=1
				;;
			*)
				abort "Unsupported device '$_prop'. This package is ONLY for Xiaomi Pad 5 (nabu)!"
				;;
			esac
		fi
	done

	if [ "$_matched" = "0" ]; then
		case "$_dt_model" in
		*[Nn]abu*)
			_matched=1
			;;
		esac
	fi

	if [ "$_matched" != "1" ]; then
		abort "Could not verify device is Xiaomi Pad 5 (nabu). Refusing to flash."
	fi
	ui_print "- Device verified: Xiaomi Pad 5 (nabu)"
}

detect_slot() {
	SLOT=""
	if [ -r /proc/cmdline ]; then
		for _arg in $(cat /proc/cmdline 2>/dev/null); do
			case "$_arg" in
			androidboot.slot_suffix=*)
				SLOT="${_arg#androidboot.slot_suffix=}"
				;;
			esac
		done
	fi
	if [ -z "$SLOT" ]; then
		SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
	fi
	case "$SLOT" in
	a) SLOT="_a" ;;
	b) SLOT="_b" ;;
	_a|_b) ;;
	*)
		abort "Could not detect active A/B slot (got '${SLOT:-<empty>}')."
		;;
	esac
	ui_print "- Active A/B slot: $SLOT"
}

ui_print "================================================"
ui_print "  HakiOS Android Boot Restorer (nabu)"
ui_print "================================================"

SHA256_BIN=$(find_sha256)
if [ -z "$SHA256_BIN" ]; then
	abort "sha256sum is not available in this recovery environment."
fi

check_device_nabu
detect_slot

BOOT_DEV=$(resolve_block_dev "boot${SLOT}")
if [ -z "$BOOT_DEV" ]; then
	abort "Boot partition device not found: boot${SLOT}"
fi
ui_print "- Target partition: $BOOT_DEV"

BACKUP_PATH="/data/media/0/hakios-android-boot${SLOT}-backup.img"
if [ ! -d /data/media/0 ]; then
	abort "/data/media/0 is not accessible. Decrypt/mount /data in TWRP first."
fi
if [ ! -s "$BACKUP_PATH" ]; then
	abort "Backup not found: $BACKUP_PATH. Flash your Android boot.img via fastboot instead."
fi

BACKUP_SIZE=$(wc -c < "$BACKUP_PATH" | tr -d ' ')
EXPECTED_SHA=$(hash_file "$BACKUP_PATH")
if [ -s "${BACKUP_PATH}.sha256" ]; then
	read -r SAVED_SHA _ < "${BACKUP_PATH}.sha256"
	if [ -n "$SAVED_SHA" ] && [ "$EXPECTED_SHA" != "$SAVED_SHA" ]; then
		abort "Backup file SHA-256 mismatch! Expected $SAVED_SHA, got $EXPECTED_SHA"
	fi
	ui_print "- Verified backup SHA-256: $EXPECTED_SHA"
else
	ui_print "- Backup SHA-256: $EXPECTED_SHA"
fi

if command -v blockdev >/dev/null 2>&1; then
	PART_SIZE=$(blockdev --getsize64 "$BOOT_DEV" 2>/dev/null || echo "")
	if [ -n "$PART_SIZE" ] && [ "$BACKUP_SIZE" -gt "$PART_SIZE" ]; then
		abort "Backup image ($BACKUP_SIZE bytes) is larger than $BOOT_DEV ($PART_SIZE bytes)!"
	fi
fi

ui_print "- Restoring $BACKUP_PATH ($BACKUP_SIZE bytes) to boot${SLOT}..."
dd if="$BACKUP_PATH" of="$BOOT_DEV" bs=4096 conv=fsync 2>/dev/null || abort "dd failed while restoring $BOOT_DEV!"
sync

ui_print "- Verifying restored bytes on boot${SLOT}..."
WRITTEN_SHA=$(hash_device_bytes "$BOOT_DEV" "$BACKUP_SIZE")
if [ "$WRITTEN_SHA" != "$EXPECTED_SHA" ]; then
	abort "Post-restore SHA-256 verification failed! Expected $EXPECTED_SHA, got $WRITTEN_SHA"
fi

ui_print "- Post-restore verification passed!"
ui_print "================================================"
ui_print "  Done! Android boot${SLOT} restored cleanly."
ui_print "  You can now reboot back into Android."
ui_print "================================================"
exit 0
RESTORE_BINARY_EOF
fi

chmod 755 "$TMPDIR/META-INF/com/google/android/update-binary"
chmod 644 "$TMPDIR/META-INF/com/google/android/updater-script"

mkdir -p "$(dirname "$OUT_ZIP")"

python3 - "$TMPDIR" "$OUT_ZIP" "$SYSTEM_PATH" "$SYSTEM_ENTRY" "$ZSTD_PATH" <<'PY'
import os
import shutil
import sys
import zipfile

src_dir = sys.argv[1]
out_zip = sys.argv[2]
system_path = sys.argv[3]
system_entry = sys.argv[4]
zstd_path = sys.argv[5]

entries = []
for root, _, files in os.walk(src_dir):
    for name in files:
        full = os.path.join(root, name)
        rel = os.path.relpath(full, src_dir).replace(os.sep, "/")
        entries.append((rel, full, zipfile.ZIP_DEFLATED, 0o100755 if rel.endswith("/update-binary") else 0o100644))

if zstd_path:
    entries.append(("bin/zstd", zstd_path, zipfile.ZIP_DEFLATED, 0o100755))

if system_path and system_entry:
    entries.append((system_entry, system_path, zipfile.ZIP_STORED, 0o100644))

entries.sort(key=lambda item: item[0])

with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6, allowZip64=True) as zf:
    for rel, full, compress_type, mode in entries:
        info = zipfile.ZipInfo(rel)
        info.date_time = (2025, 1, 1, 0, 0, 0)
        info.create_system = 3  # Unix
        info.compress_type = compress_type
        info.external_attr = mode << 16
        file_size = os.path.getsize(full)
        if compress_type == zipfile.ZIP_STORED:
            with open(full, "rb") as src, zf.open(info, "w", force_zip64=(file_size > zipfile.ZIP64_LIMIT)) as dst:
                shutil.copyfileobj(src, dst, 4 * 1024 * 1024)
        else:
            with open(full, "rb") as fh:
                zf.writestr(info, fh.read(), compress_type=compress_type)
PY

echo "mk-twrp-zip: created $OUT_ZIP ($(wc -c < "$OUT_ZIP" | tr -d ' ') bytes)"
