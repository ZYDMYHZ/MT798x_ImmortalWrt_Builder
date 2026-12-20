#!/usr/bin/env bash
# Prepare a checked-out ImmortalWrt tree for the build:
#   0. copy repo-local packages (packages/<name>/) into the source tree
#   1. append custom feeds (if any) and run feeds update/install
#   2. assemble .config from the common + device configs, run defconfig
#   3. disable bundling of custom feeds into the image
#   4. layer overlay files: common -> device (most specific wins)
#
# Required env:
#   OPENWRT_DIR   path to the checked-out ImmortalWrt source (a git work tree)
#   BUILDER_REPO  path to this repo
#   DEVICE        device group id (selects devices/<device>/)
#
# Optional env:
#   VARIANT       variant id (additionally selects devices/<device>/files.<variant>
#                 and patches/feeds/<variant>/); empty when there are no flavours
#   FEEDS         newline-separated `src-git <name> <url>` lines for feeds.conf;
#                 a name already in feeds.conf replaces that feed (fork stand-in).
#                 The MTK feeds ship inside the source tree, so this stays empty
#                 unless you add your own feed.
#   CONFIG_FRAGMENT  repo-relative .config fragment appended last (flavour)
#   COMMON        devices/<COMMON> holding the shared config and overlays
#                 (default: common)

set -euo pipefail

# shellcheck source=scripts/lib/log.sh
source "$(dirname -- "$0")/lib/log.sh"

: "${OPENWRT_DIR:?OPENWRT_DIR required}"
: "${BUILDER_REPO:?BUILDER_REPO required}"
: "${DEVICE:?DEVICE required}"

VARIANT="${VARIANT:-}"
FEEDS="${FEEDS:-}"
CONFIG_FRAGMENT="${CONFIG_FRAGMENT:-}"
COMMON_DIR="$BUILDER_REPO/devices/${COMMON:-common}"
DEVICE_DIR="$BUILDER_REPO/devices/$DEVICE"

[[ -f "$DEVICE_DIR/config" ]] || log::die "$DEVICE_DIR/config not found"
[[ -f "$COMMON_DIR/config" ]] || log::die "$COMMON_DIR/config not found"

# Least to most specific; the last file wins on a symbol set in several.
CONFIGS=("$COMMON_DIR/config" "$DEVICE_DIR/config")
if [[ -n "$CONFIG_FRAGMENT" ]]; then
  [[ -f "$BUILDER_REPO/$CONFIG_FRAGMENT" ]] ||
    log::die "CONFIG_FRAGMENT $CONFIG_FRAGMENT not found in $BUILDER_REPO"
  CONFIGS+=("$BUILDER_REPO/$CONFIG_FRAGMENT")
fi

cd "$OPENWRT_DIR"

# 0. Drop repo-local packages into the source tree before the first package
#    metadata scan, so prepare-tmpinfo/Kconfig can see them.
if [[ -d "$BUILDER_REPO/packages" ]]; then
  shopt -s nullglob
  for pkg in "$BUILDER_REPO/packages"/*/; do
    pkg_name="$(basename "$pkg")"
    log::info "Installing local package: $pkg_name"
    mkdir -p "package/$pkg_name"
    cp -a "$pkg/." "package/$pkg_name/"
  done
  shopt -u nullglob
fi

# 1. Configure feeds.
[[ -f feeds.conf ]] || cp feeds.conf.default feeds.conf

if [[ -n "$FEEDS" ]]; then
  log::info "Appending custom feeds:"
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    log::info "  $line"
    # Idempotent: this script is re-run over an existing tree, and a plain
    # append duplicates every custom feed on each pass - which then makes
    # `feeds update` fetch the same feed repeatedly under one name.
    feed_name="$(awk '{print $2}' <<<"$line")"
    if ! grep -qxF "$line" feeds.conf; then
      # Same name as an existing feed: the line replaces it, so a fork can
      # stand in for a default feed.
      sed -i -E "/^src-\S+[[:space:]]+${feed_name}[[:space:]]/d" feeds.conf
      echo "$line" >>feeds.conf
    fi
  done <<<"$FEEDS"
fi

# Update every feed before installing any of them. `scripts/feeds install`
# triggers prepare-tmpinfo, which scans the in-tree package/ tree; the
# in-tree LuCI apps include $(TOPDIR)/feeds/luci/luci.mk. Installing a
# custom feed first would scan them before feeds/luci exists, cache an
# empty stamp and make defconfig silently drop those packages later.
log::info "Updating all feeds"
./scripts/feeds update -a

# 1a. Feed fixups that must land before `feeds install` (it scans the
#     Makefiles into tmp/.config-package.in).
#     The small feed's xray-core builds with `golang/host` (default Go 1.26)
#     while xray-core >= v26.11.9 requires Go 1.27 (go.mod). Point it at the
#     packages feed's golang1.27 instead; guarded so a feed rename fails loudly.
if [[ -f feeds/small/xray-core/Makefile ]]; then
  log::info "Feed fixup: small/xray-core -> golang1.27/host"
  sed -i 's#^PKG_BUILD_DEPENDS:=golang/host$#PKG_BUILD_DEPENDS:=golang1.27/host#' feeds/small/xray-core/Makefile
  grep -q '^PKG_BUILD_DEPENDS:=golang1\.27/host$' feeds/small/xray-core/Makefile ||
    log::die "small/xray-core Makefile layout changed: could not point it at golang1.27/host"
fi
#     small's shadowsocksr-libev ships a hand-written ss-check helper whose
#     alarm_func is declared `static void alarm_func()` (no args); GCC 15
#     rejects passing it to signal() (which wants void (*)(int)). Give it
#     the standard signature and silence the unused argument.
if [[ -f feeds/small/shadowsocksr-libev/src/server/check.c ]]; then
  f=feeds/small/shadowsocksr-libev/src/server/check.c
  log::info "Feed fixup: small/shadowsocksr-libev check.c signal prototype"
  sed -i 's/^static void alarm_func()$/static void alarm_func(int sig)/' "$f"
  sed -i '/^static void alarm_func(int sig)$/,/^}$/ s/^{$/{\n    (void)sig;/' "$f"
  grep -q '^static void alarm_func(int sig)$' "$f" ||
    log::die "small/shadowsocksr-libev check.c layout changed: could not fix signal prototype"
fi
if [[ -n "$FEEDS" ]]; then
  log::info "Installing custom feeds:"
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    feed_name="$(awk '{print $2}' <<<"$line")"
    log::info "  $feed_name"
    ./scripts/feeds install -a -p "$feed_name"
  done <<<"$FEEDS"
fi

log::info "Installing all feeds"
./scripts/feeds install -a

# 1b. Apply local patches to feed packages
#     (patches/feeds/<variant>/<feed>/*.patch, paths relative to the feed
#     root), so a patch rides only the flavour it is for.
if [[ -n "$VARIANT" ]]; then
  shopt -s nullglob
  for p in "$BUILDER_REPO/patches/feeds/$VARIANT"/*/*.patch; do
    feed="feeds/$(basename "$(dirname "$p")")"
    if patch -p1 -d "$feed" --dry-run --forward <"$p" >/dev/null 2>&1; then
      log::info "Patching $feed with $(basename "$p")"
      patch -p1 -d "$feed" --forward <"$p"
    elif patch -p1 -d "$feed" --dry-run --reverse <"$p" >/dev/null 2>&1; then
      log::info "Skipping $(basename "$p") (already applied)"
    else
      log::die "$(basename "$p") does not apply to $feed"
    fi
  done
  shopt -u nullglob
fi

# 2. Assemble .config from the common + device configs, then resolve.
log::info "Assembling .config from ${CONFIGS[*]#"$BUILDER_REPO"/}"
cat "${CONFIGS[@]}" >.config
make defconfig

# 2b. Verify defconfig honoured the requested config. Kconfig silently drops a
#     requested symbol whose dependencies are unmet - a build that quietly
#     leaves a package out is worse than one that stops. Only the requested-on
#     symbols are asserted: a requested "=n" legitimately comes back on when
#     another selected package depends on it.
log::info "Verifying defconfig kept the requested symbols"
dropped=()
while IFS= read -r req; do
  grep -qxF "$req" .config || dropped+=("$req")
done < <(cat "${CONFIGS[@]}" |
  grep -E '^CONFIG_[A-Za-z0-9_-]+=' |
  awk -F= '{ last[$1] = $0 } END { for (s in last) print last[s] }' |
  grep -vE '=n$')

if ((${#dropped[@]})); then
  log::error "defconfig dropped ${#dropped[@]} requested symbol(s) for device group '$DEVICE':"
  printf '  %s\n' "${dropped[@]}" >&2
  log::die "add the missing dependency or remove the line - do not ship a silently reduced image"
fi

# 3. Disable bundling of custom feeds into the image (declared src-git, but we only want
#    the packages explicitly enabled in .config — not every package in the feed).
if [[ -n "$FEEDS" ]]; then
  log::info "Disabling CONFIG_FEED_<custom> entries"
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    feed_name="$(awk '{print $2}' <<<"$line")"
    # A fork standing in for a default feed keeps that feed's distfeed entry.
    grep -qE "^src-\S+[[:space:]]+${feed_name}[[:space:]]" feeds.conf.default && continue
    sed -i "s/^CONFIG_FEED_${feed_name}=.*/# CONFIG_FEED_${feed_name} is not set/" .config || true
  done <<<"$FEEDS"
fi
sed -i 's/^CONFIG_FEED_luci_extra=.*/# CONFIG_FEED_luci_extra is not set/' .config || true

# 4. Layer overlay files: common -> device, variant on top of each (most
#    specific wins).
log::info "Applying overlay files"
mkdir -p files
overlay_dirs=("$COMMON_DIR/files" "$DEVICE_DIR/files")
if [[ -n "$VARIANT" ]]; then
  overlay_dirs=("$COMMON_DIR/files" "$COMMON_DIR/files.$VARIANT"
    "$DEVICE_DIR/files" "$DEVICE_DIR/files.$VARIANT")
fi
for src in "${overlay_dirs[@]}"; do
  if [[ -d "$src" ]]; then
    log::info "  $src"
    rsync -a "$src/" files/
  fi
done

# Lock down sshd_config if shipped.
if [[ -f files/etc/ssh/sshd_config ]]; then
  chmod 0600 files/etc/ssh/sshd_config
fi

log::info "Build environment ready for device group '$DEVICE'."
