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
| `ipv6` | 0 | IPv6 VIP 总开关；关闭时忽略 `vip6`（界面中也会隐藏 IPv6 字段） |
| `vrid` | 51 | 1-255，两端必须一致 |
| `priority` | 50 / 150 | 数值大的一方持有 VIP；界面按角色自动填默认值 |
| `advert_int` | 1 | 通告间隔（秒），两端一致 |
| `vrrp_version` | 3 | 2 或 3；**两端必须一致**，否则双主 |
| `auth_type` / `auth_pass` | none / - | 仅 v2 支持 PASS/AH，密码 ≤8 位字母数字 |
| `preempt` / `preempt_delay` | 1 / 30 | 抢占及抢占延迟（默认 30 秒，吸收重启抖动） |
| `unicast` / `peer_ip` / `peer_ip6` | 0 / - / - | 单播模式，解决 IGMP snooping、AP 隔离导致组播不通 |
| `instance_name` | VI_LAN | 实例名，出现在状态文件和日志里 |
| `check_targets` | `ping:223.5.5.5,ping:119.29.29.29` | 健康检查目标，逗号分隔，见 §6 |
| `check_mode` | any | `all` 全部通过才健康 / `any` 任一通过（默认，配合两个目标更稳） |
| `check_interval` | 3 | 检查间隔，同时是 keepalived `interval` |
| `check_timeout` | 2 | 单个目标超时 |
| `fail_threshold` / `recover_threshold` | 3 / 2 | keepalived `fall` / `rise` |
| `health_weight` | -110 | 检查失败时的降权值；默认值可让 150 的从路由降到 50 以下 |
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
| 日志反复出现 `VRRP_Script(chk_ha) timed_out`，VIP 来回切换 | 检查脚本耗时超过 keepalived 的脚本超时（旧版顺序 ping 两个目标，最坏 4 秒 > 2 秒） | 升级到 r12+：探测已并行化，keepalived 超时改为 check_timeout+1 |
| 日志出现 `Disabling track script ... due to insecure` | `/` 或 `/usr` 的属主不是 root（个别厂商镜像） | `setup.sh` 会自动修正；也可手动 `chown root:root / /usr` |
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

## 13. 界面说明


### 13.1 概览


- 运行状态：服务是否运行、角色、VIP 与所在接口、对端可达性、防火墙 VRRP 放行、健康检查结果
- VIP 不在接口子网时显示红色告警（LAN 客户端无法访问该 VIP）
- VRRP 实例表：实例名、接口、VIP、VRID、优先级、状态、VIP 是否已绑定、持续时间
- 操作按钮：启动服务 / 立即刷新 / 停止服务 / 重启服务

### 13.2 设置 · 基本参数


- 角色、接口（下拉框，列出本机真实网口）、VIP/掩码、VRID、优先级、通告间隔、VRRP 版本与认证
- 抢占开关与抢占延迟（默认 30 秒）
- 单播模式与对端地址
- “启用 IPv6 VIP”开关：关闭时 IPv6 字段自动隐藏，开启后才显示

### 13.3 设置 · 健康检查


- 检查目标支持 ping、tcp、http、cmd 四类，英文逗号分隔
- 判定方式：全部通过 / 任一通过
- 检查间隔、单次超时、失败次数、恢复次数、降权值（默认 -110）

### 13.4 设置 · 服务联动


- 成为 MASTER 时执行的动作（start/stop/restart/ignore），回到 BACKUP 时的动作
- 只有打开“启用服务联动”才显示服务名与动作选项

### 13.5 设置 · 通知


- hotplug 事件：状态变化时触发 /etc/hotplug.d/keepalived-ha/ 下的脚本
- Webhook：只接受 http:// 与 https://，负载支持 @HOST@、@INSTANCE@、@STATE@ 占位符

### 13.6 设置 · 高级


- 看门狗间隔（对端可达性与状态刷新）
- 脑裂检测（需要 tcpdump）
- 接口 rp_filter 宽松模式
- MASTER 时执行 conntrackd（实验）

### 13.7 实例（多 VLAN）


- 主实例在“设置”页；这里为每个额外 VLAN 添加一个 VRRP 实例
- 每个实例独立接口、VIP、VRID、优先级、对端 IP，VRID 不能重复

### 13.8 日志


- 实时显示最近的 keepalived 相关 syslog（默认 300 行，最多 2000 行）
- syslog 缓冲滚动时会回退显示 /var/log/keepalived-ha.log（最近 256 KB，自动轮转）

## 14. 功能详解

### 14.1 基本参数

| 选项 | 默认 | 说明 |
|---|---|---|
| enabled | 1 | 关闭后停止 keepalived 并释放 VIP |
| role | main | main 优先级 50；peer 优先级 150（切换角色时若仍是另一个默认值会自动跟着变） |
| interface | br-lan | 承载 VIP 的接口；界面是下拉框，选项来自本机网口 |
| vip / vip_prefix | - / 24 | 虚拟 IPv4；必须在接口子网内，且不能等于任一节点真实 IP |
| ipv6 | 0 | IPv6 总开关；关闭时忽略 vip6，界面也隐藏 IPv6 字段 |
| vip6 / vip6_prefix | - / 64 | 虚拟 IPv6，会额外生成 native_ipv6 实例（要求 VRRPv3） |
| vrid | 51 | 虚拟路由 ID，同一广播域内必须唯一，两端必须一致 |
| priority | 50 / 150 | 数值大的一方持有 VIP；健康检查失败时叠加 health_weight |
| advert_int | 1 | VRRP 通告间隔（秒），两端一致 |
| vrrp_version | 3 | 2 或 3；用 IPv6 必须选 3 |
| auth_type / auth_pass | none / - | VRRPv2 支持 PASS/AH，密码最多 8 位字母数字；VRRPv3 不支持认证 |
| preempt | 1 | 允许抢占；关闭后高优先级不会主动抢回 VIP |
| preempt_delay | 30 | 抢占延迟（秒），用于吸收重启抖动 |
| unicast | 0 | 单播模式；交换机禁组播/AP 隔离时使用 |
| peer_ip / peer_ip6 | - | 单播通告目标；peer_ip 同时用于对端可达性显示，peer_ip6 仅在“单播 + IPv6”时显示 |
| instance_name | VI_LAN | keepalived 实例名，只允许字母、数字、点、横线、下划线（最长 32） |

### 14.2 健康检查

目标语法（英文逗号分隔）：

    ping:223.5.5.5          # 默认 1 个包
    ping:223.5.5.5:3        # 3 个包
    ping:[fd00::1]:3        # IPv6 需要方括号
    tcp:10.0.10.1:53        # TCP 端口探测（需要 nc）
    http://10.0.10.1/health # HTTP 2xx/3xx 视为成功
    cmd:pgrep -f openclash  # 自定义命令，退出码 0 视为成功

- 判定方式：all 全部通过才健康；any 任一通过即健康
- 失败/恢复次数：连续失败 fail_threshold 次后降权；连续成功 recover_threshold 次后恢复
- 降权值：检查失败时 priority + health_weight 必须低于对端优先级，否则不会切换。默认 -110 可让 150 的从路由降到 40，低于主路由 50
- 超时预算：所有目标**并行**探测，单个探测受 check_timeout 限制，实际被限制在“检查间隔 - 1”秒内；keepalived 的脚本超时由 genconf 设为 check_timeout + 1，避免丢一个包就被判脚本超时
- 检查结果写入 /var/run/keepalived-ha/checks，概览页展示
- 保存并应用时，LuCI 会先用当前填写的目标做一次探测；不可达会拒绝保存并提示更换目标（不写入 UCI）

### 14.2.1 时间参数默认值与建议

| 参数 | 默认 | 建议范围 | 说明 |
|---|---|---|---|
| `advert_int` | 1 | 1-2 | VRRP 通告间隔，两端一致 |
| `check_interval` | 3 | 2-5 | 探测周期；越小切换越快，也越容易误判 |
| `check_timeout` | 2 | 1-3，且不超过间隔-1 | 单目标探测超时；代码会强制压到 interval-1 |
| keepalived 脚本 timeout | 3 | 自动 | 由 genconf 生成为 check_timeout+1，封顶 interval |
| `fail_threshold` | 3 | 2-5 | 连续失败次数，达到后降权 |
| `recover_threshold` | 2 | 1-3 | 连续成功次数，达到后恢复 |
| `preempt_delay` | 30 | 15-60 | 抢回 VIP 前的等待，吸收重启抖动 |
| `watchdog_interval` | 10 | 5-30 | 对端可达性探测周期 |
| `notify_webhook_timeout` | 5 | 3-10 | Webhook 发送超时 |

检测时间估算：(fail_threshold - 1) × check_interval + check_timeout，默认约 **8 秒**（再加 VRRP 切换约 3 秒）。
恢复时间估算：(recover_threshold - 1) × check_interval，默认约 **3 秒**。

不同场景的建议：

| 场景 | interval | timeout | fall | 检测时间 |
|---|---|---|---|---|
| 默认（LAN/WAN 双机主备） | 3 | 2 | 3 | 约 8 秒 |
| 追求快速切换 | 2 | 1 | 2 | 约 3-4 秒（更易误判） |
| 探测 HTTP / 慢目标 | 5 | 3 | 3 | 约 13 秒 |
| 稳定性优先 | 5 | 3 | 4 | 约 18 秒 |

### 14.3 服务联动

- 打开“启用服务联动”，填写 /etc/init.d/ 下的服务名（如 openclash）
- MASTER 动作与 BACKUP 动作：start / stop / restart / ignore
- 切换时由 notify 脚本调用，带超时；动作幂等，重复触发不会出错
- 典型用途：只有持有 VIP 的节点才启动 OpenClash/AdGuardHome 等单实例服务

### 14.4 通知

hotplug：状态变化时执行 hotplug-call keepalived-ha，脚本放在 /etc/hotplug.d/keepalived-ha/，可用环境变量 ACTION（MASTER/BACKUP/FAULT）、INSTANCE、HOST。

Webhook 负载示例：

    {"text":"@HOST@ @INSTANCE@ -> @STATE@"}

- 仅支持 http:// / https://，其他协议会被忽略并记录告警
- 超时 notify_webhook_timeout（默认 5 秒）
- Telegram 示例：URL 填 https://api.telegram.org/bot<token>/sendMessage，负载填 {"chat_id":"<id>","text":"@HOST@ @STATE@"}
- 钉钉/企业微信：按各自机器人格式填写 JSON 负载即可

### 14.5 高级

- 看门狗：定期 ping peer_ip 写 peer_alive 状态文件，并在服务异常时重启 keepalived
- 脑裂检测：需要 tcpdump，检测到两个节点同时 MASTER 时记录告警
- rp_filter：把 HA 接口的 rp_filter 设为宽松模式，避免严格反向路径过滤丢弃 VRRP 报文
- conntrack：MASTER 时执行 conntrackd -c（实验性，需自行安装 conntrackd）

### 14.6 多 VLAN 实例

- 每个 VLAN 一个 config instance，各自设置接口、VIP、VRID、优先级、对端
- 同一广播域内 VRID 必须唯一；IPv6 实例可以复用其 IPv4 兄弟实例的 VRID
- 实例名只允许字母、数字、点、横线、下划线

### 14.7 命令行工具

    /usr/libexec/keepalived-ha/status.sh --json   # 机器可读状态（概览页用）
    /usr/libexec/keepalived-ha/diagnose.sh        # 一键诊断
    /usr/libexec/keepalived-ha/check.sh           # 手动跑一次健康检查
    /usr/libexec/keepalived-ha/genconf.sh --check # 校验并生成配置
    /usr/libexec/keepalived-ha/logs.sh 500        # 最近 500 行日志

## 15. 使用教程

### 15.1 双机主备（推荐流程）

1. 两台路由器安装本插件，接入同一二层网络，各有一个同网段真实 IP（如 10.0.10.1 / 10.0.10.2）
2. 主路由：角色“主路由”，VIP 填 10.0.10.254、掩码 24，VRID 51，认证 PASS + 密码，对端 IP 填从路由真实 IP
3. 从路由：角色“从路由”（优先级自动 150），其余参数与主路由完全一致（VIP、VRID、认证、通告间隔）
4. 两台都点“保存并应用”：先 genconf 校验，再 keepalived -t 预检，最后 SIGHUP 平滑重载，VIP 不中断
5. 在概览页确认状态为 MASTER/BACKUP，ip addr show br-lan 能看到 VIP
6. 切换测试：在主路由执行 /etc/init.d/keepalived-ha stop，VIP 应漂移到从路由；重新启动后等待 preempt_delay（30 秒）再抢回

> 单播模式：交换机开启 IGMP snooping 或 AP 隔离导致组播不通时，打开“单播模式”，两端都填对方真实 IP。

### 15.2 IPv6 VIP

1. 基本参数里打开“启用 IPv6 VIP”
2. 填 IPv6 VIP（如 fd00::5）与掩码（64）
3. VRRP 版本必须为 3，两端 VRID/认证/通告间隔一致
4. 保存并应用后会多出一个 native_ipv6 实例，概览页可看到其状态
5. 单播 + IPv6 时，“对端 IPv6 地址”才会显示

### 15.3 健康检查接入 WAN

1. 健康检查页填 ping:223.5.5.5,ping:1.1.1.1，判定方式“全部通过”
2. 降权值保持 -110（150-110=40 < 主路由 50）
3. 保存并应用后，概览页“健康检查”变为正常
4. 拔掉 WAN 或在防火墙上丢弃这两个地址，等待 3 次失败后本机优先级降到 40，备机接管 VIP
5. 恢复 WAN 后 2 次成功即恢复优先级

### 15.4 服务联动（OpenClash 示例）

1. 服务联动页打开开关，服务名填 openclash
2. MASTER 动作 start，BACKUP 动作 stop
3. 保存并应用；切换后执行 /etc/init.d/openclash status 验证
4. 若服务启动较慢，可把动作改成 restart 或配合 hotplug 脚本自行处理

### 15.5 Webhook 通知

1. 通知页填 Webhook 地址（https）
2. 负载按机器人要求填写，例如 Telegram：{"chat_id":"123456","text":"@HOST@ @INSTANCE@ -> @STATE@"}
3. 保存并应用后手动触发一次切换（停止/启动服务）验证收到消息
4. 发送失败不会影响切换，只记录日志

### 15.6 多 VLAN

1. 实例页点“添加实例”，选择接口、填 VIP/VRID/优先级/对端
2. VRID 与主实例及其他实例都不能重复
3. 保存并应用，概览页会多出一行实例状态

### 15.7 升级、热更新与回滚

    # 命令行改配置
    uci set keepalived-ha.general.priority='150'
    uci commit keepalived-ha
    /etc/init.d/keepalived-ha reload

    # 热更新单个脚本（不重装包）
    scp files/usr/libexec/keepalived-ha/genconf.sh root@10.0.10.2:/usr/libexec/keepalived-ha/
    ssh root@10.0.10.2 /etc/init.d/keepalived-ha reload

    # 回滚
    cp /etc/config/keepalived-ha /etc/config/keepalived-ha.bak   # 升级前备份
    opkg install luci-app-keepalived-ha_<旧版本>.ipk

> 升级 LuCI 前端文件后如果界面没变化，刷新一次页面即可：资源 URL 带 ?v=<包数据库时间>，包更新后会自动变化。

## License

MIT
