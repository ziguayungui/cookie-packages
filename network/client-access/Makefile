# SPDX-License-Identifier: MIT
include $(TOPDIR)/rules.mk

PKG_NAME:=client-access
PKG_VERSION:=0.1.0
PKG_RELEASE:=1
PKG_LICENSE:=MIT

include $(INCLUDE_DIR)/package.mk

define Package/client-access
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Temporary LAN client Internet pause (rpcd/ubus)
  DEPENDS:=+rpcd +rpcd-mod-ucode +ucode-mod-fs +nftables-json +firewall4
  PKGARCH:=all
endef

define Build/Compile
endef

define Package/client-access/install
	$(INSTALL_DIR) $(1)/usr/share/rpcd/ucode $(1)/usr/libexec $(1)/etc/hotplug.d/iface $(1)/etc/init.d
	$(INSTALL_BIN) ./client.access.uc $(1)/usr/share/rpcd/ucode/
	$(INSTALL_BIN) ./client-access.uc $(1)/usr/libexec/
	$(INSTALL_BIN) ./hotplug $(1)/etc/hotplug.d/iface/21-client-access
	$(INSTALL_BIN) ./init $(1)/etc/init.d/client-access
endef

define Package/client-access/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /etc/init.d/rpcd restart
exit 0
endef

define Package/client-access/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /usr/libexec/client-access.uc cleanup
endef

define Package/client-access/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || /etc/init.d/rpcd restart
exit 0
endef

$(eval $(call BuildPackage,client-access))
