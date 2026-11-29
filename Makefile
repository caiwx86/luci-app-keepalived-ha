include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-keepalived-ha
PKG_VERSION:=2.0.0
PKG_RELEASE:=10
PKG_LICENSE:=MIT
PKG_MAINTAINER:=caiwx86 <caiwenxiu0806@163.com>

include $(INCLUDE_DIR)/package.mk

define Package/$(PKG_NAME)
	SECTION:=luci
	CATEGORY:=LuCI
	SUBMENU:=9. Services
	TITLE:=Keepalived HA - dual router VIP failover
	DEPENDS:=+keepalived +ip-full +nftables +rpcd +luci-base
	PKGARCH:=all
endef

define Package/$(PKG_NAME)/description
	Production oriented Keepalived high availability for OpenWrt/ImmortalWrt.
	Runs a supervised keepalived instance generated from UCI, with native
	health tracking, unicast support, IPv6, multi VLAN instances, service
	hooks, notifications and a LuCI status page.
endef

define Package/$(PKG_NAME)/conffiles
/etc/config/keepalived-ha
endef

define Package/$(PKG_NAME)/install
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/etc/config/keepalived-ha $(1)/etc/config/keepalived-ha

	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/keepalived-ha $(1)/etc/init.d/keepalived-ha

	$(INSTALL_DIR) $(1)/etc/uci-defaults
	$(INSTALL_BIN) ./files/etc/uci-defaults/90_luci-app-keepalived-ha $(1)/etc/uci-defaults/90_luci-app-keepalived-ha

	$(INSTALL_DIR) $(1)/etc/hotplug.d/firewall
	$(INSTALL_BIN) ./files/etc/hotplug.d/firewall/30-keepalived-ha $(1)/etc/hotplug.d/firewall/30-keepalived-ha

	$(INSTALL_DIR) $(1)/usr/libexec/keepalived-ha
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/lib.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/genconf.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/check.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/notify.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/notify-master.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/notify-backup.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/notify-fault.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/status.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/diagnose.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/setup.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/fw.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/watchdog.sh $(1)/usr/libexec/keepalived-ha/
	$(INSTALL_BIN) ./files/usr/libexec/keepalived-ha/logs.sh $(1)/usr/libexec/keepalived-ha/

	$(INSTALL_DIR) $(1)/usr/share/luci/menu.d
	$(INSTALL_DATA) ./files/usr/share/luci/menu.d/luci-app-keepalived-ha.json $(1)/usr/share/luci/menu.d/

	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_DATA) ./files/usr/share/rpcd/acl.d/luci-app-keepalived-ha.json $(1)/usr/share/rpcd/acl.d/

	$(INSTALL_DIR) $(1)/www/luci-static/resources/view/keepalived-ha
	$(INSTALL_DATA) ./files/htdocs/luci-static/resources/view/keepalived-ha/overview.js $(1)/www/luci-static/resources/view/keepalived-ha/
	$(INSTALL_DATA) ./files/htdocs/luci-static/resources/view/keepalived-ha/settings.js $(1)/www/luci-static/resources/view/keepalived-ha/
	$(INSTALL_DATA) ./files/htdocs/luci-static/resources/view/keepalived-ha/instances.js $(1)/www/luci-static/resources/view/keepalived-ha/
	$(INSTALL_DATA) ./files/htdocs/luci-static/resources/view/keepalived-ha/logs.js $(1)/www/luci-static/resources/view/keepalived-ha/
endef

define Package/$(PKG_NAME)/postinst
#!/bin/sh
[ -n "$$IPKG_INSTROOT" ] && exit 0
[ -x /etc/uci-defaults/90_luci-app-keepalived-ha ] && /etc/uci-defaults/90_luci-app-keepalived-ha
# prerm stopped the service during an upgrade: bring the HA pair back now
# instead of waiting for the next reboot.
/etc/init.d/keepalived-ha enable 2>/dev/null
/etc/init.d/keepalived-ha restart >/dev/null 2>&1
exit 0
endef

define Package/$(PKG_NAME)/postrm
#!/bin/sh
[ -n "$$IPKG_INSTROOT" ] && exit 0
/etc/init.d/keepalived-ha disable 2>/dev/null
rm -f /etc/sysctl.d/90-keepalived-ha.conf
rm -f /var/etc/keepalived-ha.conf
rm -rf /var/run/keepalived-ha
if command -v nft >/dev/null 2>&1; then
	nft delete table inet keepalived_ha 2>/dev/null
fi
exit 0
endef

define Package/$(PKG_NAME)/prerm
#!/bin/sh
[ -n "$$IPKG_INSTROOT" ] && exit 0
/etc/init.d/keepalived-ha stop 2>/dev/null
exit 0
endef

# Pure file package: no compilation step.
define Build/Compile
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
