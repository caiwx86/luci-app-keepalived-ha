# 会话同步（conntrackd）接入说明

> 状态：**可选 / 实验**。默认关闭（`keepalived-ha.general.conntrack=0`）。

## 为什么默认关闭

VRRP 只切换 VIP，**不会迁移已建立的连接**。切换瞬间：

- 走 NAT 的普通连接：五元组不变，通常能继续（新连接也可能被 RST）
- 终结在本机的代理连接（OpenClash/tproxy）：本机一挂必然断

如果两台都是“路由器 + NAT”，会话同步收益明显；如果是“主路由 NAT + 旁路由代理”的架构，
被代理的流量在旁路由重启时本来就会断，conntrackd 救不回来。因此不默认开启。

## 本项目提供了什么

只提供一个钩子：当本机进入 MASTER 且 `conntrack=1` 时，执行

```
conntrackd -c
```

把对端同步过来的连接表提交到内核。其余（守护进程、配置、抓包过滤）需要你自己部署。

## 最小部署步骤

1. 两台都安装 conntrackd：

```
opkg install conntrackd
```

2. 两台各写一份 `/etc/conntrackd/conntrackd.conf`。示例（A 机 192.168.1.2，B 机 192.168.1.3，
   UDP 3780，同步接口 br-lan）：

```
General {
	Syslog on
	LockFile /var/lock/conntrack.lock
	UNIX {
		Path /var/run/conntrackd.ctl
		Backlog 20
	}
	NetlinkBufferSize 2097152
	NetlinkBufferSizeMaxGrowth 8388608
	Filter {
		AcceptProtocol [ tcp udp icmp ]
	}
	HashSize 32768
	HashLimit 131072
}

Sync {
	Mode FTFW {
		ResendWindow 300
		AckWindow 300
	}
	UDP {
		IPv4_address 192.168.1.3
		IPv4_interface 192.168.1.2
		Port 3780
		Interface br-lan
	}
}
```

> `IPv4_address` 是**对端**地址，`IPv4_interface` 是本机地址；两台互换。
> 不同 conntrack-tools 版本的字段略有差异，以本机 `man 5 conntrackd.conf` 为准。

3. 两台启动并设为开机自启：

```
/etc/init.d/conntrackd enable
/etc/init.d/conntrackd start
```

4. 打开本项目的钩子：

```
uci set keepalived-ha.general.conntrack='1'
uci commit keepalived-ha
/etc/init.d/keepalived-ha reload
```

5. 验证：

```
conntrackd -s        # 本机同步状态
conntrackd -c        # 提交到内核（与钩子相同）
```

## 防火墙

conntrackd 走 UDP 3780，需要放行：

```
uci add firewall rule
uci set firewall.@rule[-1].name='Allow-conntrackd'
uci set firewall.@rule[-1].src='lan'
uci set firewall.@rule[-1].proto='udp'
uci set firewall.@rule[-1].dest_port='3780'
uci set firewall.@rule[-1].target='ACCEPT'
uci commit firewall
/etc/init.d/firewall reload
```

## 风险

- 同步表本身有 CPU/内存开销，弱设备（MT7981 等）建议先观察 `conntrackd -s` 的统计
- 配置写错时 conntrackd 可能起不来，但不影响 VRRP（两者是独立进程）
- 不要把 `conntrack=1` 当成“切换不断线”的保证：代理架构下依然会断

参考：OpenWrt Wiki – High availability <https://openwrt.org/docs/guide-user/network/high-availability>
