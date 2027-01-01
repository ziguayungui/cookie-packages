# SPDX-License-Identifier: MIT

include $(TOPDIR)/rules.mk

PKG_NAME:=client-oui
PKG_VERSION:=0.1.0
PKG_RELEASE:=1

PKG_LICENSE:=Public-Domain
PKG_MAINTAINER:=Client Manager maintainers

include $(INCLUDE_DIR)/package.mk

define Package/client-oui
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Offline IEEE MA-L vendor registry for Client Manager
  URL:=https://standards-oui.ieee.org/oui/oui.csv
  PKGARCH:=all
endef

define Package/client-oui/description
  Local mapping of 24-bit MAC prefixes to registered organizations.
  No runtime downloads or services.
endef

define Build/Compile
endef

define Package/client-oui/install
	$(INSTALL_DIR) $(1)/usr/share/client-manager
	$(INSTALL_DATA) ./files/oui.tsv $(1)/usr/share/client-manager/oui.tsv
endef

$(eval $(call BuildPackage,client-oui))
