# SPDX-License-Identifier: MIT
include $(TOPDIR)/rules.mk

PKG_NAME:=client-manager
PKG_VERSION:=0.1.0
PKG_RELEASE:=6
PKG_LICENSE:=MIT

include $(INCLUDE_DIR)/package.mk

define Package/client-manager
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Local client inventory (rpcd/ubus)
  DEPENDS:=+rpcd +rpcd-mod-ucode +ucode-mod-ubus +ucode-mod-uci +ucode-mod-fs +client-oui
  PKGARCH:=all
endef

define Package/client-manager/description
  Local client inventory with optional iwinfo and bridge discovery.
  Missing discovery tools are reported as overview warnings.
endef

define Package/client-manager/conffiles
/etc/client-manager.json
/etc/client-manager-history.json
endef

define Build/Compile
endef

define Package/client-manager/install
	$(INSTALL_DIR) $(1)/usr/share/rpcd/ucode $(1)/etc
	$(INSTALL_BIN) ./backend/rpcd/ucode/client.manager.uc $(1)/usr/share/rpcd/ucode/
	$(INSTALL_DIR) $(1)/etc/hotplug.d/dhcp $(1)/usr/libexec
	$(INSTALL_DATA) ./files/90-client-manager $(1)/etc/hotplug.d/dhcp/
	$(INSTALL_DATA) ./files/client-manager-dhcp.uc $(1)/usr/libexec/
	echo '{}' > $(1)/etc/client-manager.json
	echo '{}' > $(1)/etc/client-manager-history.json
	chmod 0600 $(1)/etc/client-manager.json $(1)/etc/client-manager-history.json
endef

define Package/client-manager/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /etc/init.d/rpcd restart
exit 0
endef

$(eval $(call BuildPackage,client-manager))
