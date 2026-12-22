# SPDX-License-Identifier: MIT
#
# Network Manager backend for OpenWrt 25.12+.
# Standalone from wifi-manager: ubus object network.manager.
# LuCI frontend and ACL live in cookie-packages-luci (luci-app-network-manager).

include $(TOPDIR)/rules.mk

PKG_NAME:=network-manager
PKG_VERSION:=0.1.0
PKG_RELEASE:=27

PKG_LICENSE:=MIT
PKG_MAINTAINER:=Network Manager maintainers

include $(INCLUDE_DIR)/package.mk

define Package/network-manager
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Network Manager backend API (rpcd/ubus)
  URL:=https://github.com/ziguayungui/cookie-packages
  DEPENDS:=+rpcd +rpcd-mod-ucode +ucode-mod-uci +ucode-mod-fs +ucode-mod-digest
  PKGARCH:=all
endef

define Package/network-manager/description
  Standalone Network Manager backend exposed as ubus object network.manager.
  Reads the network overview, edits the main LAN IPv4/DHCP configuration,
  and implements a durable commit-confirm transaction with automatic
  rollback and boot-time recovery.
endef

define Build/Compile
endef

define Package/network-manager/install
	$(INSTALL_DIR) $(1)/usr/share/rpcd/ucode
	$(INSTALL_BIN) ./backend/rpcd/ucode/network.manager.uc $(1)/usr/share/rpcd/ucode/
	$(INSTALL_DIR) $(1)/usr/libexec
	$(INSTALL_BIN) ./files/network-manager-pending $(1)/usr/libexec/network-manager-pending
	$(INSTALL_BIN) ./files/network-manager-wait $(1)/usr/libexec/network-manager-wait
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/network-manager.init $(1)/etc/init.d/network-manager
endef

define Package/network-manager/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	/etc/init.d/network-manager enable
	/etc/init.d/rpcd restart
}
exit 0
endef

define Package/network-manager/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	/etc/init.d/network-manager disable
	/etc/init.d/network-manager stop
	/etc/init.d/rpcd restart
}
exit 0
endef

$(eval $(call BuildPackage,network-manager))
