# Copyright (C) 2018-2022 Lienol <lawlienol@gmail.com>
#
# This is free software, licensed under the GNU General Public License v3.
#

include $(TOPDIR)/rules.mk

LUCI_TITLE:=Bootstrap Mod Theme By Lienol
LUCI_DEPENDS:=+luci-base
PKG_VERSION:=20220102
PKG_RELEASE:=2

# The stylesheet is hand-maintained; keep csstidy from rewriting it.
LUCI_MINIFY_CSS:=0

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
