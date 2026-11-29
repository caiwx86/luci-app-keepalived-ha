# luci-app-keepalived-ha

OpenWrt / ImmortalWrt 双路由 **VRRP 高可用（VIP 漂移）** 管理套件，v2.0 为完全重写版本。

- 一台设备持有虚拟 IP（VIP），另一台随时待命；持有方故障时 VIP 在秒级内漂移
- 配置由 UCI 生成，**不改写**你已有的 /etc/keepalived/keepalived.conf（升级时自动备份为 .v1.bak）
- keepalived 由 procd 托管，进程异常自动拉起；改配置用 SIGHUP 热加载，**不丢 VIP**

---

## 1. 架构

```
 LuCI (JS)  ──fs.exec──▶  /usr/libexec/keepalived-ha/status.sh   (JSON)
     │                    /usr/libexec/keepalived-ha/diagnose.sh  (文本)
     └──uci──▶ /etc/config/keepalived-ha
                        │
                 genconf.sh  (校验 + 生成)
                        ▼
              /var/etc/keepalived-ha.conf  ──▶  keepalived (procd 托管)
                        ▲                              │
                   keepalived -t 校验               notify.sh
                                                       ├─ 状态文件（给 UI）
                                                       ├─ hotplug-call keepalived-ha
                                                       ├─ Webhook
                                                       └─ 服务联动（start/stop）

   watchdog.sh（procd 托管）：对端存活、防火墙规则回填、VIP 自愈、脑裂检测（可选）
```

关键设计取舍：

| 设计 | 原因 |
|---|---|
| 用 keepalived 原生 `vrrp_script + track_script + weight` 做健康检查 | v1 用 `tcpdump` 解析 VRRP 报文 + 自研 ping 循环，脆弱且无法把“本机服务故障”变成真正的切换 |
| 生成独立的 `/var/etc/keepalived-ha.conf`，`-f` 指定 | 不与官方 `luci-app-keepalived`（UCI 驱动）争抢 `/etc/keepalived/keepalived.conf` |
| procd 托管 + `keepalived -t` 预校验 | 配置写错时宁可不启动，也不要 respawn 死循环 |
| 改配置走 SIGHUP | `restart` 会**主动释放 VIP**，对生产是可感知的中断 |

---

## 2. 兼容性

| 系统 | 包格式 | 状态 |
|---|---|---|
| OpenWrt 23.05.x | `.ipk` | 支持 |
| OpenWrt 24.10.x | `.apk` | 支持（同一份 Makefile，由 SDK 决定产物） |
| ImmortalWrt 23.05 / 24.10 | 同上 | 支持 |
| OpenWrt 25.x snapshot | `.apk` | 预期可用（LuCI JS，无 Lua 依赖） |
| v1.x | — | 升级时自动迁移配置，见 §9 |

依赖：`keepalived`、`ip-full`、`nftables`、`rpcd`、`luci-base`。
不再依赖 `tcpdump`、`bash`、`procps-ng-pkill`。

---

## 3. 安装

```
# 23.05
opkg install luci-app-keepalived-ha_2.0.0-r1_all.ipk

# 24.10+
apk add --allow-untrusted luci-app-keepalived-ha-2.0.0-r1.apk
```

安装后自动：禁用官方 keepalived 服务（避免两个进程抢 VRRP）、启用本服务、执行配置迁移。

手工编译（SDK）：

```
ln -s /path/to/luci-app-keepalived-ha package/luci-app-keepalived-ha
make package/luci-app-keepalived-ha/compile V=s
```

---

## 4. 五分钟配置

两台设备都要装，且 **VRID / 版本 / 通告间隔 / VIP 完全一致**。

**主路由**（备用，优先级低）：

```
uci set keepalived-ha.general.role='main'
uci set keepalived-ha.general.priority='50'
uci set keepalived-ha.general.vip='192.168.1.5'
uci set keepalived-ha.general.interface='br-lan'
uci set keepalived-ha.general.vrid='51'
uci set keepalived-ha.general.peer_ip='192.168.1.3'
uci commit keepalived-ha
/etc/init.d/keepalived-ha restart
```

**从路由**（默认持有 VIP，优先级高）：同上，把 `role` 改为 `peer`（优先级会自动填 150）、`peer_ip` 填主路由。

VIP 必须是 **第三个地址**，不能等于任何一台设备的真实 IP（生成配置时会直接拒绝）。

---

## 5. 配置项

`/etc/config/keepalived-ha` 的 `general` 段：

| 选项 | 默认 | 说明 |
|---|---|---|
| `enabled` | 1 | 服务总开关 |
| `role` | main | `main` / `peer`，只影响默认值与界面提示 |
| `interface` | br-lan | 承载 VIP 的接口（界面为下拉框，列出本机网口） |
| `vip` / `vip_prefix` | 192.168.1.5 / 24 | 虚拟 IPv4 与掩码长度 |
| `vip6` | - | 虚拟 IPv6，会额外生成 `native_ipv6` 实例 |
| ~B~ipv6~B~ | 0 | IPv6 VIP 总开关；关闭时忽略 ~B~vip6~B~（界面中也会隐藏 IPv6 字段） |
| `vrid` | 51 | 1-255，两端必须一致 |
| `priority` | 50 / 150 | 数值大的一方持有 VIP；界面按角色自动填默认值 |
| `advert_int` | 1 | 通告间隔（秒），两端一致 |
| `vrrp_version` | 3 | 2 或 3；**两端必须一致**，否则双主 |
| `auth_type` / `auth_pass` | none / - | 仅 v2 支持 PASS/AH，密码 ≤8 位字母数字 |
| `preempt` / `preempt_delay` | 1 / 0 | 抢占及抢占延迟（吸收重启抖动，建议 30-60） |
| `unicast` / `peer_ip` / `peer_ip6` | 0 / - / - | 单播模式，解决 IGMP snooping、AP 隔离导致组播不通 |
| `instance_name` | VI_LAN | 实例名，出现在状态文件和日志里 |
| `check_targets` | - | 健康检查目标，逗号分隔，见 §6 |
| `check_mode` | all | `all` 全部通过才健康 / `any` 任一通过 |
| `check_interval` | 3 | 检查间隔，同时是 keepalived `interval` |
| `check_timeout` | 2 | 单个目标超时 |
| `fail_threshold` / `recover_threshold` | 3 / 2 | keepalived `fall` / `rise` |
| `health_weight` | -60 | 检查失败时的降权值，必须让 `priority + weight` 低于对端优先级 |
| `control_service` | 1 | 服务联动总开关 |
| `control_service_name` | openclash | `/etc/init.d/<名字>` |
| `control_cmd_master` / `control_cmd_backup` | start / stop | 成为 MASTER / 回到 BACKUP 时执行 |
| `control_custom_<动作>` | - | 自定义命令，优先于服务名 |
| `notify_hotplug` | 1 | 触发 `hotplug-call keepalived-ha` |
| `notify_webhook` / `notify_webhook_data` | - | POST 回调，支持 `@HOST@ @INSTANCE@ @STATE@` |
| `watchdog_interval` | 10 | 看门狗周期 |
| `splitbrain_detect` | 0 | 脑裂检测（需要 tcpdump，默认关闭） |
| `anti_rp_filter` | 1 | 接口 rp_filter 设为宽松模式（2） |
| `conntrack` | 0 | MASTER 时执行 `conntrackd -c`（实验） |

多 VLAN：新增 `config instance 'vlan20'` 段，字段 `interface`、`vip`、`vip6`、`vrid`、`priority`、`peer_ip`、`vip_prefix`、`enabled`。

---

## 6. 健康检查

`check_targets` 逗号分隔，任一格式：

```
ping:223.5.5.5         # 也可 ping:host:次数
tcp:192.168.1.2:9090
http:http://127.0.0.1:8080/health
cmd:pgrep -f openclash
```

语义：**检查失败 → 本机优先级下降 → 对端接管 VIP**。这才是“主路由 WAN 断了，流量自动切到备机”的正确做法。

注意：

- `health_weight` 必须足够大。例：从路由优先级 100、主路由 50，`weight` 至少要 ≤ -51 才能在故障时让位（默认 -60）。
- 检查总耗时受 `check_interval - 1` 约束，超出预算的目标按失败处理，不会拖死 keepalived。
- 不要配一堆远端探测，本机服务探活最可靠。

---

## 7. 服务联动与通知

- **服务联动**：成为 MASTER 时 `start`，回到 BACKUP 时 `stop`，默认对 `openclash`。可换成 `mwan3`、`adguardhome`、`nginx` 等任意 init 服务；也可用 `control_custom_start` 等自定义命令。
- **hotplug**：`ACTION`（MASTER/BACKUP/FAULT）、`INSTANCE`、`HOST` 环境变量，脚本放 `/etc/hotplug.d/keepalived-ha/`。
- **Webhook**：POST JSON，负载里可用 `@HOST@ @INSTANCE@ @STATE@`。Telegram 示例：

```
uci set keepalived-ha.general.notify_webhook='https://api.telegram.org/bot<TOKEN>/sendMessage'
uci set keepalived-ha.general.notify_webhook_data='{"chat_id":"<ID>","text":"@HOST@ @INSTANCE@ -> @STATE@"}'
```

Webhook 在后台执行，超时默认 5 秒，**不会阻塞 keepalived**。

---

## 8. 命令行

```
/usr/libexec/keepalived-ha/genconf.sh --check      # 只校验配置
/usr/libexec/keepalived-ha/genconf.sh --stdout     # 打印生成的 keepalived.conf
/usr/libexec/keepalived-ha/status.sh --json        # 状态 JSON
/usr/libexec/keepalived-ha/diagnose.sh             # 一页式诊断
/usr/libexec/keepalived-ha/logs.sh 200             # 最近日志
```

---

## 9. 从 v1 升级

1. 备份：`cp /etc/config/keepalived-ha /etc/config/keepalived-ha.bak`
2. 两端都升级（建议先升级当前 **BACKUP** 的一侧）
3. 安装新包，`uci-defaults` 会自动：
   - 保留 v1 的 **VRRPv2 + PASS/1111** 线上协议，避免升级窗口内版本不一致 → 双主
   - 迁移 `main.priority` / `main.peer_ip` / `peer.priority` / `peer.main_ip`
   - 主路由保留 OpenClash 联动，从路由关闭联动（与 v1 行为一致）
   - 清掉 `failover_watchdog` 和 `/etc/keepalived/template`
4. 升级完成后，建议在两端同时切到 v3：`uci set keepalived-ha.general.vrrp_version='3'`（无认证更简单）

**回滚**：重新安装 v1 的 ipk 即可，v2 新增的 UCI 选项对 v1 无害；v1 的 `failover_watchdog` 需要重新启用。

---

## 10. 故障排查

| 现象 | 检查 | 处理 |
|---|---|---|
| 两端都 MASTER（脑裂） | `tcpdump -i br-lan -nn vrrp -c 5` | 对齐 `vrrp_version` / `vrid` / `advert_int` / VIP；确认 112 已放行；确认在同一广播域 |
| 两端都 BACKUP | `logread \| grep keepalived` 看是否有 invalid advertisement | v2 时认证密码、VIP 列表必须一致 |
| 切换后网页打不开 | VIP 上 53/网关是否可用 | DNS 也要跟着 VIP 走 |
| 组播不通 | `nft list table inet keepalived_ha`；交换机 IGMP snooping | 开 `unicast=1` 并填 `peer_ip` |
| 改了配置不生效 | `genconf.sh --check`；`diagnose.sh` | 配置非法时服务**不会**重启，日志里有原因 |
| 健康检查永远不触发切换 | 算 `priority + weight` 是否低于对端 | 调大 `health_weight` 的绝对值 |
| 升级后立刻双主 | 两端 `vrrp_version` 是否一致 | 先两端都升到 v2.0，再统一改 v3 |

---

## 11. 安全

- VRRPv3 **没有认证**：同广播域内任何人都能发 `priority=255` 抢走 VIP。生产环境请做端口隔离 / 独立 VLAN。
- 需要认证时用 v2：`vrrp_version=2`、`auth_type=PASS`、`auth_pass`（≤8 位字母数字）。
- `cmd:` 健康检查以 root 执行，UCI 只有 root 可写，不要把它暴露给非可信来源。
- 本项目会写 `/etc/sysctl.d/90-keepalived-ha.conf`，并创建独立的 nft 表 `inet keepalived_ha`（只放行 112），不碰 fw4 的规则集。

---

## 12. 生产树与测试资产

生产树只保留运行所需内容（脚本、LuCI 页面、UCI 配置、Makefile、CI 构建），**不包含测试代码**。

测试资产（桩程序、46 项断言、LuCI 运行时 mock、keepalived 指令 linter）归档在标签 `v2.0.0-tests`：

```
git fetch --tags
git diff --stat v2.0.0-tests -- tests | tail -1     # 看一眼归档内容
git checkout v2.0.0-tests -- tests                   # 需要时恢复
```

历史测试报告见 `docs/TEST-REPORT.md`（归档时 46 / 46 通过）。改动明细见 `docs/CHANGE-LIST.md`；会话同步见 `docs/CONNTRACKD.md`。

## License

MIT
