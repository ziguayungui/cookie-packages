# SPDX-License-Identifier: MIT
#
# Wi-Fi Manager backend for OpenWrt 25.12+.
#   backend/rpcd/ucode/wifi.manager.uc  -> wifi-manager
#   LuCI frontend + ACL                  -> cookie-packages-luci (luci-app-wifi-manager)
#
# Build with:
#   make package/wifi-manager/compile V=s

include $(TOPDIR)/rules.mk

PKG_NAME:=wifi-manager
PKG_VERSION:=0.1.0
PKG_RELEASE:=35

PKG_LICENSE:=MIT
PKG_MAINTAINER:=Wi-Fi Manager maintainers

include $(INCLUDE_DIR)/package.mk

define Package/wifi-manager
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Wi-Fi Manager backend API (rpcd/ubus)
  URL:=https://github.com/ziguayungui/cookie-packages
  DEPENDS:=+rpcd +rpcd-mod-ucode +rpcd-mod-iwinfo +iw \
	+ucode-mod-ubus +ucode-mod-uci +ucode-mod-fs +ucode-mod-uloop +ucode-mod-digest
  PKGARCH:=all
endef

define Package/wifi-manager/description
  Wi-Fi Manager backend exposed as ubus object wifi.manager.
  Provides input validation, radio capability queries, transactional
  Radio and Interface writes, confirmation, rollback and runtime verification.
endef

define Build/Compile
endef

define Package/wifi-manager/install
	$(INSTALL_DIR) $(1)/usr/share/rpcd/ucode
	$(INSTALL_BIN) ./backend/rpcd/ucode/wifi.manager.uc $(1)/usr/share/rpcd/ucode/
endef

define Package/wifi-manager/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /etc/init.d/rpcd restart
exit 0
endef

define Package/wifi-manager/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /etc/init.d/rpcd restart
exit 0
endef

$(eval $(call BuildPackage,wifi-manager))
