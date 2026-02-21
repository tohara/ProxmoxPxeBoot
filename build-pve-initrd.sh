#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

ISO_PATH="${1}"
OUTPUT_DIR="${2:-${SCRIPT_DIR}/output}"
CUSTOM_INIT_DIR="${SCRIPT_DIR}/initrd"
CUSTOM_SBIN_DIR="${CUSTOM_INIT_DIR}/sbin"

REQUIRED_CMDS=(bsdtar cpio gzip unsquashfs awk grep find dd od tr)
for cmd in "${REQUIRED_CMDS[@]}"; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        echo "[ERROR] Missing required command: ${cmd}" >&2
        exit 1
    fi
done

if [[ ! -f "${ISO_PATH}" ]]; then
    echo "[ERROR] ISO not found: ${ISO_PATH}" >&2
    exit 1
fi

if [[ ! -d "${CUSTOM_SBIN_DIR}" ]]; then
    echo "[ERROR] Custom sbin folder not found: ${CUSTOM_SBIN_DIR}" >&2
    exit 1
fi

WORK_DIR="$(mktemp -d -t pve-build-XXXXXX)"
ISO_EXTRACT_DIR="${WORK_DIR}/iso"
INITRD_UNPACK_DIR="${WORK_DIR}/initrd"
SQUASH_EXTRACT_DIR="${WORK_DIR}/squash"
OUT_DIR="${WORK_DIR}/out"

cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

mkdir -p "${ISO_EXTRACT_DIR}" "${INITRD_UNPACK_DIR}" "${SQUASH_EXTRACT_DIR}" "${OUT_DIR}" "${OUTPUT_DIR}"

echo "[INFO] Reading ISO file list"
ISO_LIST_FILE="${WORK_DIR}/iso-list.txt"
bsdtar -tf "${ISO_PATH}" > "${ISO_LIST_FILE}"

find_iso_path() {
    local pattern="$1"
    awk -v p="$pattern" 'BEGIN{IGNORECASE=1} $0 ~ p {print; exit}' "${ISO_LIST_FILE}"
}

LINUX_PATH="$(find_iso_path '(^|/)boot/linux26$')"
INITRD_PATH="$(find_iso_path '(^|/)boot/initrd\.img$')"
SQUASH_PATH="$(find_iso_path '(^|/)pve-installer\.squashfs$')"

if [[ -z "${LINUX_PATH}" || -z "${INITRD_PATH}" || -z "${SQUASH_PATH}" ]]; then
    echo "[ERROR] Could not find one or more required files in ISO:" >&2
    echo "        boot/linux26=${LINUX_PATH:-<missing>}" >&2
    echo "        boot/initrd.img=${INITRD_PATH:-<missing>}" >&2
    echo "        pve-installer.squashfs=${SQUASH_PATH:-<missing>}" >&2
    exit 1
fi

echo "[INFO] Extracting kernel, initrd, and pve-installer.squashfs from ISO"
bsdtar -xf "${ISO_PATH}" -C "${ISO_EXTRACT_DIR}" "${LINUX_PATH}" "${INITRD_PATH}" "${SQUASH_PATH}"

EXTRACTED_LINUX="${ISO_EXTRACT_DIR}/${LINUX_PATH}"
EXTRACTED_INITRD="${ISO_EXTRACT_DIR}/${INITRD_PATH}"
EXTRACTED_SQUASH="${ISO_EXTRACT_DIR}/${SQUASH_PATH}"

if [[ ! -f "${EXTRACTED_LINUX}" || ! -f "${EXTRACTED_INITRD}" || ! -f "${EXTRACTED_SQUASH}" ]]; then
    echo "[ERROR] Extraction failed; expected files not present." >&2
    exit 1
fi

INITRD_MAGIC="$(dd if="${EXTRACTED_INITRD}" bs=4 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')"
case "${INITRD_MAGIC}" in
    28b52ffd)
        INITRD_COMPRESS="zstd"
        ;;
    1f8b08*)
        INITRD_COMPRESS="gzip"
        ;;
    *)
        echo "[ERROR] Unsupported initrd compression (magic=${INITRD_MAGIC})" >&2
        echo "        Expected zstd (28b52ffd) or gzip (1f8b08...)" >&2
        exit 1
        ;;
esac

if [[ "${INITRD_COMPRESS}" = "zstd" ]] && ! command -v zstd >/dev/null 2>&1; then
    echo "[ERROR] initrd is zstd-compressed, but 'zstd' command is missing" >&2
    exit 1
fi

echo "[INFO] Detected initrd compression: ${INITRD_COMPRESS}"

echo "[INFO] Unpacking initrd"
(
    cd "${INITRD_UNPACK_DIR}"
    if [[ "${INITRD_COMPRESS}" = "zstd" ]]; then
        zstd -dc "${EXTRACTED_INITRD}" | cpio -idmu --quiet
    else
        gzip -dc "${EXTRACTED_INITRD}" | cpio -idmu --quiet
    fi
)

echo "[INFO] Extracting /usr/lib/modules from pve-installer.squashfs"
unsquashfs -f -d "${SQUASH_EXTRACT_DIR}" "${EXTRACTED_SQUASH}" usr/lib/modules >/dev/null

if [[ ! -d "${SQUASH_EXTRACT_DIR}/usr/lib/modules" ]]; then
    echo "[ERROR] /usr/lib/modules not found in extracted squashfs" >&2
    exit 1
fi

echo "[INFO] Copying modules into initrd/lib/modules"
mkdir -p "${INITRD_UNPACK_DIR}/lib/modules"
cp -a "${SQUASH_EXTRACT_DIR}/usr/lib/modules/." "${INITRD_UNPACK_DIR}/lib/modules/"

echo "[INFO] Copying custom scripts into initrd/sbin"
mkdir -p "${INITRD_UNPACK_DIR}/sbin"
cp -a "${CUSTOM_SBIN_DIR}/." "${INITRD_UNPACK_DIR}/sbin/"

echo "[INFO] Patching original init in initrd"
INIT_FILE="${INITRD_UNPACK_DIR}/init"
if [[ ! -f "${INIT_FILE}" ]]; then
    echo "[ERROR] init not found in unpacked initrd: ${INIT_FILE}" >&2
    exit 1
fi

if ! grep -Fq 'sh /sbin/network-fetch-boot-assets.sh' "${INIT_FILE}"; then
    awk '
        !done && /^if \[ -n "\$lvm2root" \]; then$/ {
            print "sh /sbin/network-fetch-boot-assets.sh"
            print ""
            done=1
        }
        { print }
    ' "${INIT_FILE}" > "${INIT_FILE}.tmp"
    mv "${INIT_FILE}.tmp" "${INIT_FILE}"
fi

if ! grep -Fq '. /sbin/installer-cdrom-setup.sh' "${INIT_FILE}"; then
    if grep -Fq 'if ! mount --bind /mnt /mnt/.installer-mp/cdrom; then' "${INIT_FILE}"; then
        awk '
            BEGIN { skip=0; replaced=0 }
            {
                if (!replaced && $0 ~ /^[[:space:]]*if ! mount --bind \/mnt \/mnt\/\.installer-mp\/cdrom; then[[:space:]]*$/) {
                    print "    . /sbin/installer-cdrom-setup.sh"
                    skip=1
                    replaced=1
                    next
                }
                if (skip) {
                    if ($0 ~ /^[[:space:]]*fi[[:space:]]*$/) {
                        skip=0
                        next
                    }
                    next
                }
                print
            }
        ' "${INIT_FILE}" > "${INIT_FILE}.tmp"
        mv "${INIT_FILE}.tmp" "${INIT_FILE}"
    else
        awk '
            !done && /^    cp \/etc\/hostid \/mnt\/\.installer-mp\/etc\/$/ {
                print "    . /sbin/installer-cdrom-setup.sh"
                print ""
                done=1
            }
            { print }
        ' "${INIT_FILE}" > "${INIT_FILE}.tmp"
        mv "${INIT_FILE}.tmp" "${INIT_FILE}"
    fi
fi

chmod +x "${INIT_FILE}"

echo "[INFO] Repacking initrd"
(
    cd "${INITRD_UNPACK_DIR}"
    if [[ "${INITRD_COMPRESS}" = "zstd" ]]; then
        find . -print0 | cpio --null -o -H newc | zstd -19 -T0 -o "${OUT_DIR}/initrd.img"
    else
        find . -print0 | cpio --null -o -H newc | gzip -9 > "${OUT_DIR}/initrd.img"
    fi
)

echo "[INFO] Copying outputs to ${OUTPUT_DIR}"
cp "${EXTRACTED_LINUX}" "${OUTPUT_DIR}/vmlinuz"
cp "${OUT_DIR}/initrd.img" "${OUTPUT_DIR}/initrd.img"

echo "[INFO] Done"
echo "       Kernel : ${OUTPUT_DIR}/vmlinuz"
echo "       Initrd : ${OUTPUT_DIR}/initrd.img"
