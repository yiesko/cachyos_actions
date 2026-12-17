#!/usr/bin/env bash
# cachyos-update.sh - check for a newer CachyOS kernel release and, if
# found, download, install and sign it with the enrolled MOK.
#
# Companion to contrib/fetch-kernel.sh and contrib/sign-kernel-mok.sh;
# all three are expected side by side (repo contrib/ dir, or installed
# together under /usr/local/libexec/cachyos/).
#
# Usage:
#   cachyos-update.sh [--check] [--force]
#     --check   only report whether an update is available (no writes)
#     --force   reinstall and re-sign even if the version is current
#   With no flags: when the installed kernel is already the latest
#   signed build this exits 0 without downloading anything. Re-running
#   is safe and idempotent.
#
# Config: /etc/cachyos-updater.conf (KEY=value, root-owned), defaults:
#   VARIANT=cachyos-bore ISA= KEEP=2 REBOOT=never
#   STATE_DIR=/var/lib/cachyos-updater MOKDIR=/etc/pki/cachyos-mok
# The updater never reboots the machine; reboot manually when ready.
# The stock Fedora kernels and the shim/PK/KEK/db are never touched.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FETCH_SCRIPT="${FETCH_SCRIPT:-$SCRIPT_DIR/fetch-kernel.sh}"
SIGN_SCRIPT="${SIGN_SCRIPT:-$SCRIPT_DIR/sign-kernel-mok.sh}"
CONFIG_FILE="${CONFIG_FILE:-/etc/cachyos-updater.conf}"
STATE_DIR="${STATE_DIR:-/var/lib/cachyos-updater}"
MOKDIR="${MOKDIR:-/etc/pki/cachyos-mok}"
VARIANT="cachyos-bore"
ISA=""
KEEP=2
REBOOT="never"

CHECK_ONLY=0
FORCE=0
for arg in "$@"; do
  case "$arg" in
    --check) CHECK_ONLY=1 ;;
    --force) FORCE=1 ;;
    -h|--help)
      sed -n '2,20p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    *) echo "error: unknown argument: $arg (use --check/--force)" >&2; exit 2 ;;
  esac
done

die() { echo "error: $*" >&2; exit 1; }
log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

# Parse (never source) the config: allowlisted KEY=value only, so a
# malformed config cannot execute code as root.
if [[ -f "$CONFIG_FILE" ]]; then
  while IFS='=' read -r key value || [[ -n "$key" ]]; do
    key="$(printf '%s' "$key" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    [[ -z "$key" || "$key" == \#* ]] && continue
    value="$(printf '%s' "$value" | sed -E 's/\r$//; s/^[[:space:]]+//; s/[[:space:]]+$//')"
    case "$value" in
      \"*\") value="${value#?}"; value="${value%?}" ;;
      \'*\') value="${value#?}"; value="${value%?}" ;;
    esac
    case "$key" in
      VARIANT) VARIANT="$value" ;;
      ISA) ISA="$value" ;;
      KEEP) KEEP="$value" ;;
      REBOOT) REBOOT="$value" ;;
      STATE_DIR) STATE_DIR="$value" ;;
      MOKDIR) MOKDIR="$value" ;;
      *) die "unknown config key in $CONFIG_FILE: $key" ;;
    esac
  done < "$CONFIG_FILE"
fi

[[ "$VARIANT" =~ ^[a-z0-9-]+$ ]] || die "invalid VARIANT: $VARIANT"
[[ "$ISA" =~ ^(v[1-4])?$ ]] || die "invalid ISA: $ISA (use v1..v4 or empty)"
[[ "$KEEP" =~ ^[0-9]+$ ]] && (( KEEP >= 1 )) || die "invalid KEEP: $KEEP (positive integer)"
[[ "$REBOOT" == "never" ]] || die "invalid REBOOT: $REBOOT (auto-reboot is never allowed; use never)"

MOKPRIV="$MOKDIR/MOK.priv"
MOKPEM="$MOKDIR/MOK.pem"
MOKDER="$MOKDIR/MOK.der"

list_kvers() {
  local d name
  for d in /lib/modules/*/; do
    [[ -d "$d" ]] || continue
    name="${d%/}"
    name="${name##*/}"
    case "$name" in
      *"-${VARIANT}-"*) printf '%s\n' "$name" ;;
    esac
  done | sort -V
}
installed_kver() {
  list_kvers | tail -n1
}
ver_of_kver() { printf '%s' "${1%%-cachyos-*}"; }

version_gt() { # version_gt <a> <b> : true if a > b (version sort)
  [[ "$1" != "$2" ]] && [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}
read_state_tag() {
  [[ -f "$STATE_DIR/last-release" ]] || return 0
  sed -n 's/^tag=//p' "$STATE_DIR/last-release" | head -n1
}
write_state() { # write_state <tag> <kver> (atomic via temp file + mv)
  mkdir -p "$STATE_DIR"
  local tmp
  tmp="$(mktemp "$STATE_DIR/.last-release.XXXXXX")"
  printf 'tag=%s\nkver=%s\ndate=%s\n' "$1" "$2" "$(date -u +%FT%TZ)" > "$tmp"
  mv "$tmp" "$STATE_DIR/last-release"
}

# Remove cachyos kernels beyond the newest KEEP (never the running
# kernel), plus their boot artifacts, extracted sign-file trees and old
# download directories. Safe to run when there is nothing to prune.
prune_old_kernels() {
  local running_kver
  running_kver="$(uname -r)"
  mapfile -t all_kvers < <(list_kvers)
  (( ${#all_kvers[@]} )) || return 0
  local start=0
  (( ${#all_kvers[@]} > KEEP )) && start=$(( ${#all_kvers[@]} - KEEP ))
  local -a kept=("${all_kvers[@]:start}")
  is_kept() {
    local cand="$1" k
    for k in "${kept[@]}"; do
      [[ "$k" == "$cand" ]] && return 0
    done
    return 1
  }
  local old old_ver old_suffix nevra
  for old in "${all_kvers[@]}"; do
    is_kept "$old" && continue
    [[ "$old" != "$running_kver" ]] || continue
    old_ver="$(ver_of_kver "$old")"
    old_suffix="${old#*-}"
    nevra="$(rpm -qa --queryformat '%{NEVRA}\n' 2>/dev/null | grep -F -- "-${old_ver}_${old_suffix//-/_}-" | head -n1 || true)"
    if [[ -n "$nevra" ]]; then
      log "pruning old kernel package $nevra"
      dnf remove -y "$nevra" || log "warning: dnf remove $nevra failed - continuing"
    fi
    [[ -d "/lib/modules/$old" ]] && rm -rf "/lib/modules/$old"
  done
  # Orphan boot artifacts for kernels no longer kept, including ones
  # whose package is already gone.
  shopt -s nullglob
  local img img_kver
  for img in /boot/initramfs-*.img; do
    img_kver="$(basename "$img" .img)"
    img_kver="${img_kver#initramfs-}"
    case "$img_kver" in
      *"-${VARIANT}-"*) : ;;
      *) continue ;;
    esac
    is_kept "$img_kver" && continue
    [[ "$img_kver" != "$running_kver" ]] || continue
    log "pruning orphan boot artifacts for $img_kver"
    grubby --remove-kernel="/boot/vmlinuz-$img_kver" >/dev/null 2>&1 || true
    rm -f "/boot/initramfs-$img_kver.img" "/boot/vmlinuz-$img_kver" "/boot/vmlinuz-$img_kver.unsigned" "/boot/config-$img_kver" "/boot/System.map-$img_kver"
  done
  shopt -u nullglob
  # Extracted sign-file trees for pruned kernels.
  if [[ -d "$STATE_DIR/sign-file" ]]; then
    local d d_kver
    for d in "$STATE_DIR/sign-file"/*/; do
      [[ -d "$d" ]] || continue
      d_kver="$(basename "$d")"
      is_kept "$d_kver" && continue
      [[ "$d_kver" != "$running_kver" ]] || continue
      log "pruning stale sign-file tree $d"
      rm -rf "$d"
    done
  fi
  # Download cache: keep only the current release directory.
  if [[ -d "$STATE_DIR/downloads" ]]; then
    find "$STATE_DIR/downloads" -mindepth 1 -maxdepth 1 -type d -name 'weekly-*' ! -name "$LATEST_TAG" -exec rm -rf {} + 2>/dev/null || true
  fi
}

# --- compare installed vs latest release (no downloads yet) ---
INSTALLED_KVER="$(installed_kver)"
INSTALLED_VER=""
[[ -n "$INSTALLED_KVER" ]] && INSTALLED_VER="$(ver_of_kver "$INSTALLED_KVER")"

[[ -f "$FETCH_SCRIPT" ]] || die "fetch script not found: $FETCH_SCRIPT"
LIST_OUT="$(bash "$FETCH_SCRIPT" --list "$VARIANT" ${ISA:+"$ISA"} 2>&1)" \
  || die "could not resolve the latest release (fetch --list failed)"
LATEST_TAG="$(printf '%s\n' "$LIST_OUT" | grep -oE '# weekly-[0-9]+' | head -n1 | awk '{print $2}')"
ASSET="$(printf '%s\n' "$LIST_OUT" | grep -oE 'kernel-[0-9][^ ]*\.rpm' | grep -vE '^kernel-(devel|headers)-' | head -n1 || true)"
[[ -n "$LATEST_TAG" && -n "$ASSET" ]] || die "could not parse latest release from fetch output"
LATEST_VER="$(printf '%s' "$ASSET" | sed -E 's/^kernel-([0-9]+\.[0-9]+\.[0-9]+)_.*/\1/')"
log "installed: ${INSTALLED_KVER:-none} | latest: $LATEST_VER ($LATEST_TAG, $ASSET)"
STATE_TAG="$(read_state_tag)"

# --- is the installed kernel already signed with the enrolled MOK? ---
SIGNED_OK=0
MOK_FP16=""
if [[ -r "$MOKDER" ]]; then
  MOK_FP16="$(openssl x509 -in "$MOKDER" -inform DER -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 | tr -d ':' | cut -c1-16 || true)"
fi
if [[ -n "$INSTALLED_KVER" && -n "$MOK_FP16" && -f "/lib/modules/$INSTALLED_KVER/.mok-signed-$MOK_FP16" ]]; then
  if [[ -r "$MOKPEM" ]] && command -v sbverify >/dev/null 2>&1; then
    sbverify --cert "$MOKPEM" "/boot/vmlinuz-$INSTALLED_KVER" >/dev/null 2>&1 && SIGNED_OK=1
  else
    # Non-root --check cannot read the root-only key; version+marker is
    # the best evidence available without privileges.
    SIGNED_OK=1
  fi
elif (( CHECK_ONLY )) && [[ -n "$INSTALLED_KVER" ]] && compgen -G "/lib/modules/$INSTALLED_KVER/.mok-signed-*" >/dev/null; then
  # Non-root --check cannot read the root-only MOK; any signature marker
  # from a previous sign run is the best available evidence here.
  SIGNED_OK=1
fi

if (( CHECK_ONLY )); then
  if [[ -n "$INSTALLED_VER" ]] && version_gt "$INSTALLED_VER" "$LATEST_VER"; then
    log "STATUS: local kernel is newer than the latest release (installed=$INSTALLED_KVER latest=$LATEST_VER) - nothing to do"
  elif [[ "$INSTALLED_VER" == "$LATEST_VER" && $SIGNED_OK == 1 && ( -z "$STATE_TAG" || "$STATE_TAG" == "$LATEST_TAG" ) ]]; then
    log "STATUS: up to date ($INSTALLED_KVER)"
  else
    log "STATUS: update available (installed=${INSTALLED_VER:-none} latest=$LATEST_VER tag=${STATE_TAG:-none}->$LATEST_TAG signed=$SIGNED_OK)"
  fi
  exit 0
fi

# --- apply mode from here: root required ---
(( EUID == 0 )) || die "run as root (sudo $0) or via the systemd service"

if (( FORCE == 0 )) && [[ -n "$INSTALLED_VER" ]] && version_gt "$INSTALLED_VER" "$LATEST_VER"; then
  log "installed $INSTALLED_KVER is newer than the latest release $LATEST_VER - nothing to do"
  prune_old_kernels
  exit 0
fi

if [[ "$INSTALLED_VER" == "$LATEST_VER" && $SIGNED_OK == 1 && $FORCE == 0 && ( -z "$STATE_TAG" || "$STATE_TAG" == "$LATEST_TAG" ) ]]; then
  log "already up to date: $INSTALLED_KVER ($LATEST_TAG) - nothing to do"
  write_state "$LATEST_TAG" "$INSTALLED_KVER"
  prune_old_kernels
  exit 0
fi
for cmd in curl python3 dnf rpm2cpio cpio openssl sbverify flock; do
  command -v "$cmd" >/dev/null 2>&1 || die "missing required tool: $cmd"
done
[[ -f "$SIGN_SCRIPT" ]] || die "sign script not found: $SIGN_SCRIPT"
for f in "$MOKPRIV" "$MOKDER" "$MOKPEM"; do
  [[ -f "$f" ]] || die "MOK file missing: $f (generate+enroll once with: sudo bash $SIGN_SCRIPT --enroll <kernel-version>)"
done

# The MOK public half must already be enrolled; signing with an
# unenrolled key would produce a kernel Secure Boot still rejects.
MOK_SHA1="$(openssl x509 -in "$MOKDER" -inform DER -noout -fingerprint -sha1 | cut -d= -f2 | tr 'A-F' 'a-f')"
mokutil --list-enrolled 2>/dev/null | grep -qi "$(printf '%s' "$MOK_SHA1" | sed 's/../&:/g;s/:$//')" \
  || die "MOK $MOK_SHA1 is not enrolled - enroll it once (see error hint above), then re-run"

exec 9>"/run/lock/cachyos-update.lock"
flock -n 9 || die "another cachyos-update instance is already running"

DOWNLOAD_DIR="$STATE_DIR/downloads/$LATEST_TAG"
mkdir -p "$DOWNLOAD_DIR"
log "downloading $LATEST_TAG to $DOWNLOAD_DIR"
bash "$FETCH_SCRIPT" --release "$LATEST_TAG" --dir "$DOWNLOAD_DIR" "$VARIANT" ${ISA:+"$ISA"}

KERNEL_RPM="$(ls "$DOWNLOAD_DIR"/kernel-[0-9]*.rpm 2>/dev/null | head -n1 || true)"
DEVEL_RPM="$(ls "$DOWNLOAD_DIR"/kernel-devel-[0-9]*.rpm 2>/dev/null | head -n1 || true)"
[[ -n "$KERNEL_RPM" && -f "$KERNEL_RPM" ]] || die "kernel RPM not found in $DOWNLOAD_DIR"
[[ -n "$DEVEL_RPM" && -f "$DEVEL_RPM" ]] || die "kernel-devel RPM not found in $DOWNLOAD_DIR (needed for sign-file)"

log "installing $KERNEL_RPM"
if [[ "$INSTALLED_VER" == "$LATEST_VER" ]]; then
  dnf reinstall -y "$KERNEL_RPM"
else
  dnf install -y "$KERNEL_RPM"
fi

NEW_KVER="$(installed_kver)"
[[ -n "$NEW_KVER" ]] || die "no $VARIANT kernel under /lib/modules after install"
log "installed modules tree: $NEW_KVER"

SIGN_FILE_DIR="$STATE_DIR/sign-file/$NEW_KVER"
mkdir -p "$SIGN_FILE_DIR"
( cd "$SIGN_FILE_DIR" && rpm2cpio "$DEVEL_RPM" | cpio -idmv "./usr/src/kernels/$NEW_KVER/scripts/sign-file" >/dev/null 2>&1 ) \
  || die "failed to extract sign-file from $DEVEL_RPM"
SIGN_FILE="$SIGN_FILE_DIR/usr/src/kernels/$NEW_KVER/scripts/sign-file"
[[ -x "$SIGN_FILE" ]] || die "sign-file not extracted at $SIGN_FILE"

# binrpm-pkg normally triggers kernel-install, but verify instead of assuming.
shopt -s nullglob
BLS_ENTRIES=("/boot/loader/entries/"*"$NEW_KVER"*.conf)
shopt -u nullglob
if [[ ! -f "/boot/initramfs-$NEW_KVER.img" || ${#BLS_ENTRIES[@]} == 0 ]]; then
  log "initramfs/boot entry missing for $NEW_KVER - running kernel-install"
  kernel-install add "$NEW_KVER" "/boot/vmlinuz-$NEW_KVER"
fi

log "signing kernel $NEW_KVER with enrolled MOK"
bash "$SIGN_SCRIPT" --mok-dir "$MOKDIR" --sign-file "$SIGN_FILE" "$NEW_KVER"
sbverify --cert "$MOKPEM" "/boot/vmlinuz-$NEW_KVER" >/dev/null 2>&1 \
  || die "post-sign sbverify failed for /boot/vmlinuz-$NEW_KVER"

# --- prune older cachy kernels (keep newest KEEP, never the running one) ---
prune_old_kernels

write_state "$LATEST_TAG" "$NEW_KVER"
log "update complete: $NEW_KVER (from $LATEST_TAG)"

log "reboot manually when ready; stock Fedora entries remain as fallback"
