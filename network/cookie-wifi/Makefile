# SPDX-License-Identifier: MIT
#
# Cookie Wi-Fi Manager — reusable OpenWrt packages.
#
# Source layout:
#   backend/rpcd/ucode/cookie.wifi.uc  -> cookie-wifi
#   web/, acl/                         -> cookie-wifi-ui
#
# Build against an OpenWrt SDK/buildroot matching the target (25.12+).
#   make package/cookie-wifi/compile V=s
#   make package/cookie-wifi-ui/compile V=s

include $(TOPDIR)/rules.mk

PKG_NAME:=cookie-wifi
PKG_VERSION:=0.1.0
PKG_RELEASE:=1

PKG_LICENSE:=MIT
PKG_MAINTAINER:=Cookie Gateway

include $(INCLUDE_DIR)/package.mk

define Package/cookie-wifi
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Cookie Wi-Fi management API (rpcd/ubus)
  URL:=https://github.com/ziguayungui/cookie-packages
  DEPENDS:=+rpcd +rpcd-mod-ucode +rpcd-mod-iwinfo \
	+ucode-mod-ubus +ucode-mod-uci +ucode-mod-fs
  PKGARCH:=all
endef

define Package/cookie-wifi/description
  Read-only Wi-Fi management API exposed as ubus object cookie.wifi.
  Provides Radio, Interface, Network and runtime status queries.
endef

define Package/cookie-wifi-ui
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Cookie Wi-Fi management web UI
  URL:=https://github.com/ziguayungui/cookie-packages
  DEPENDS:=+cookie-wifi +uhttpd
  PKGARCH:=all
endef

define Package/cookie-wifi-ui/description
  Standalone static web UI for cookie-wifi, served by uhttpd at
  /cookie-wifi/. Includes the rpcd ACL role for the UI.
endef

define Build/Compile
endef

define Package/cookie-wifi/install
	$(INSTALL_DIR) $(1)/usr/share/rpcd/ucode
	$(INSTALL_BIN) ./backend/rpcd/ucode/cookie.wifi.uc $(1)/usr/share/rpcd/ucode/
endef

define Package/cookie-wifi/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /etc/init.d/rpcd reload
exit 0
endef

define Package/cookie-wifi/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /etc/init.d/rpcd reload
exit 0
endef

define Package/cookie-wifi-ui/install
	$(INSTALL_DIR) $(1)/www/cookie-wifi
	$(CP) ./web/. $(1)/www/cookie-wifi/
	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_DATA) ./acl/cookie-wifi.json $(1)/usr/share/rpcd/acl.d/
endef

define Package/cookie-wifi-ui/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /etc/init.d/rpcd reload
exit 0
endef

define Package/cookie-wifi-ui/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /etc/init.d/rpcd reload
exit 0
endef

$(eval $(call BuildPackage,cookie-wifi))
$(eval $(call BuildPackage,cookie-wifi-ui))
