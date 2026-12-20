# SPDX-License-Identifier: MIT
#
# Wi-Fi Manager — reusable OpenWrt packages.
#
# Source layout:
#   backend/rpcd/ucode/wifi.manager.uc  -> wifi-manager
#   web/, acl/                         -> wifi-manager-ui
#
# Build against an OpenWrt SDK/buildroot matching the target (25.12+).
#   make package/wifi-manager/compile V=s
#   make package/wifi-manager-ui/compile V=s

include $(TOPDIR)/rules.mk

PKG_NAME:=wifi-manager
PKG_VERSION:=0.1.0
PKG_RELEASE:=15

PKG_LICENSE:=MIT
PKG_MAINTAINER:=Wi-Fi Manager maintainers

include $(INCLUDE_DIR)/package.mk

define Package/wifi-manager
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Wi-Fi management API (rpcd/ubus)
  URL:=https://github.com/ziguayungui/cookie-packages
  DEPENDS:=+rpcd +rpcd-mod-ucode +rpcd-mod-iwinfo \
	+ucode-mod-ubus +ucode-mod-uci +ucode-mod-fs +ucode-mod-uloop +ucode-mod-digest
  PKGARCH:=all
endef

define Package/wifi-manager/description
  Read-only Wi-Fi management API exposed as ubus object wifi.manager.
  Provides Radio, Interface, Network and runtime status queries.
endef

define Package/wifi-manager-ui
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Wi-Fi management web UI
  URL:=https://github.com/ziguayungui/cookie-packages
  DEPENDS:=+wifi-manager +uhttpd
  PKGARCH:=all
endef

define Package/wifi-manager-ui/description
  Standalone static web UI for wifi-manager, served by uhttpd at
  /wifi-manager/. Includes the rpcd ACL role for the UI.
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

define Package/wifi-manager-ui/install
	$(INSTALL_DIR) $(1)/www/wifi-manager
	$(CP) ./web/. $(1)/www/wifi-manager/
	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_DATA) ./acl/wifi-manager.json $(1)/usr/share/rpcd/acl.d/
endef

define Package/wifi-manager-ui/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /etc/init.d/rpcd restart
exit 0
endef

define Package/wifi-manager-ui/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /etc/init.d/rpcd restart
exit 0
endef

$(eval $(call BuildPackage,wifi-manager))
$(eval $(call BuildPackage,wifi-manager-ui))
