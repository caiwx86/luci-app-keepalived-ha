# v2.0 改动清单

> 版本：1.0-r4 → 2.0.0-r1
> 目标：可用于生产环境的双路由 VRRP 高可用套件
> 分支：`v2.0`　｜　测试报告见 `docs/TEST-REPORT.md`

---

## 0. 一句话总结

v1 是“能跑起来”的脚本集合（bash 依赖、手写 keepalived.conf、tcpdump 解析报文、Lua CBI）；v2 把控制面重做为 **UCI 生成 + procd 托管 + keepalived 原生健康检查**，修掉 8 类会在生产上直接翻车的问题，并补齐单播/IPv6/多实例/通知/诊断/打包。

---

## 1. 变更总览

| 领域 | 文件 | 变更 |
|---|---|---|
| 配置生成 | `usr/libexec/keepalived-ha/genconf.sh`（新增） | UCI → keepalived.conf，严格校验后才落盘；写出实例 sidecar 供 UI 使用 |
| 服务管理 | `etc/init.d/keepalived-ha`（重写） | rc.common → procd；`keepalived -t` 预校验；SIGHUP 热加载；watchdog 作为第二实例 |
| 健康检查 | `check.sh`（新增） | 支持 ping/tcp/http/cmd；总预算控制；结果落状态文件 |
| 状态/通知 | `notify.sh`、`status.sh`、`logs.sh`（新增） | 状态机落盘、hotplug、Webhook（异步）、服务联动（去重） |
| 主机准备 | `setup.sh`（新增） | sysctl.d、nftables.d 持久化规则、运行时兜底、rp_filter |
| 守护 | `watchdog.sh`（新增） | 对端存活、防火墙回填、VIP 自愈、可选脑裂检测 |
| 迁移 | `etc/uci-defaults/90_luci-app-keepalived-ha`（新增） | v1 配置迁移、协议版本保持 v2、清理旧文件 |
| 前端 | `htdocs/.../view/keepalived-ha/*.js`（新增） | Lua CBI → LuCI JS，4 个页面 + menu.d + acl.d |
| 打包 | `Makefile`（重写） | 依赖收敛、conffiles、postinst/prerm、apk/ipk 同源 |
| 测试 | `tests/`（新增） | 41 项断言 + keepalived 指令 lint |
| 发布 | `.github/workflows/build.yml`（新增） | 23.05 / 24.10 SDK 双版本产物 |
| 删除 | `etc/init.d/failover_watchdog`、`etc/keepalived/**`、`usr/lib/lua/**` | v1 实现全部移除 |

删除行数 ≈ 1.1k，新增脚本与前端约 1.75k 行，测试与文档约 1.3k 行。

---

## 2. 逐项改动（对应 O1–O8）

### O1 兼容性修复（P0）

| 问题（v1） | 后果 | v2 处理 |
|---|---|---|
| `#!/bin/bash` + `[[ ]]` + `/dev/tcp` | 原生 OpenWrt 无 bash，watchdog 直接不启动（静默） | 全部改 POSIX sh；`tests/run.sh` 用 dash 全量解析并扫描 bashism |
| 主路由模板 `control_openclash 1` | 非 keepalived 指令，解析报错/启动失败 | 删除；新增指令白名单 lint，同类问题在测试期即可拦截 |
| UI 的 `preempt` 选项从未参与模板渲染 | 改了不生效 | 真正映射为 `nopreempt` / `preempt_delay N` |
| `grep -qw $VIP` | VIP 192.168.1.5 误匹配 192.168.1.50 | 改 `ip -o addr` 精确比对（`ka_vip_bound`） |
| `log $! > /var/run/*.pid` | PID 文件里是日志文本 | 由 procd 接管，不再自管 PID |
| 组播放行规则 `nft add` / 重写 `/etc/nftables.conf` | fw4 reload 后规则丢失 → 脑裂 | 写入 `/etc/nftables.d/30-keepalived-ha-vrrp.nft` + 防火墙 hotplug + 运行时兜底 |
| VIP 掩码 /24 与 README /32 混用 | 漂移后绑定行为不一致 | 掩码可配（`vip_prefix`），VIP 交由 keepalived 统一管理 |
| 依赖 `bash/tcpdump/procps-ng-pkill` | 镜像体积与安装失败面 | 依赖收敛为 keepalived/ip-full/nftables/rpcd/luci-base |

### O2 原生健康检查（P0）

- 用 `vrrp_script chk_ha + track_script + weight + fall/rise` 替代 tcpdump 解析 VRRP 报文与自研 ping 循环。
- 语义从“探测对端是否活着”（VRRP 本来就会做）改为“**探测本机服务是否健康**”，不健康就降权让位——这是主路由 WAN/代理故障时真正能切换的唯一方式。
- 检查脚本受 `check_interval - 1` 的预算约束，超时目标计为失败，不会被 keepalived 的硬超时杀掉。
- `genconf.sh --check` 会校验 `priority + weight < 对端优先级`，否则告警（配置了检查却永远切不过去是 v1 用户最常见的隐性故障）。

### O3 拓扑适配

- **单播**：`unicast=1` + `peer_ip`（IPv6 用 `peer_ip6`），解决 IGMP snooping / AP 客户端隔离导致的组播不通。
- **IPv6**：单独生成 `native_ipv6` 实例（v4/v6 不能混在同一个实例），并自动放宽重复 VRID 检查。
- **多实例**：`config instance 'vlan20'`，每 VLAN 一个 VRID；UI 单独一页管理。

### O4 UCI 化与共存

- 生成物固定为 `/var/etc/keepalived-ha.conf`，`keepalived -f` 指定，**永不覆盖** `/etc/keepalived/keepalived.conf`（v1 会直接覆盖，且安装时禁用官方服务）。
- 安装时仍禁用官方 `/etc/init.d/keepalived`（两个 VRRP 进程会抢 112 端口），但保留其文件，卸载后可恢复。
- 通知统一走 `hotplug-call keepalived-ha`，与官方包的 hotplug 约定一致，便于脚本复用。

> **与 O4 原始提案的偏差**：没有改为生成 `/etc/config/keepalived`（官方 UCI schema）。原因是官方 schema 随版本漂移，且不支持 `weight/preempt_delay/unicast_peer/native_ipv6` 等本方案必需的能力。采用“独立配置文件 + hotplug 约定”的方式达到同样的共存目标，风险更低。

### O5 可观测与诊断

- 状态页：服务状态、每实例 MASTER/BACKUP、持续时间、VIP 绑定、对端在线、防火墙 112 放行、健康检查结果、脑裂告警。
- `status.sh --json` 供 UI 轮询；`diagnose.sh` 输出一页式排查报告（配置语法、接口、nft、sysctl、对端、日志）。
- 日志页直接读 `logread`，不再维护 /tmp 下自轮转的日志文件（v1 轮转后只剩 20 行）。

### O6 通知与通用联动

- 服务联动从“写死 OpenClash + 9090 端口”改为 `control_service_name` + `control_cmd_master/backup`，支持任意 init 服务与自定义命令。
- 状态变化 → `notify.sh` → hotplug / Webhook（后台执行，5 秒超时）/ 服务动作（flock + 去重，避免重复 start）。
- 不再依赖“tcpdump 观察到对端报文”来推断状态。

### O7 工程化与发布

- Lua CBI → LuCI JS（4 个视图：概览/设置/实例/日志），无 `luci-compat` 依赖，适配 23.05+ 与 25.x。
- 中英文文案：运行时 `T(zh, en)`，不引入 po 构建链（降低编译失败面）；需要完整 gettext 时可在后续版本补 `po/`。
- Makefile：`PKG_LICENSE/MAINTAINER`、conffiles、postinst/prerm、空 `Build/Compile`；同一份 Makefile 由 SDK 产出 ipk 或 apk。
- GitHub Actions：23.05.5 与 24.10.0 双 SDK 构建并上传产物。

### O8 进阶/实验

- `splitbrain_detect=1`：MASTER 状态下抓 VRRP 通告，若看到“非本机源”的 Master 通告则告警（需要 tcpdump，默认关闭）。
- `conntrack=1`：成为 MASTER 时执行 `conntrackd -c`，配合用户自建 conntrackd 做会话同步；**默认关闭**，文档说明代理架构下收益有限。
- VRRPv3 无认证的风险写入 README 安全章节，并提供 v2 + PASS/AH 选项。

---

## 3. 不兼容变更

| 变更 | 影响 | 兼容策略 |
|---|---|---|
| 移除 Lua CBI 页面 | 老书签 `/admin/services/keepalived-ha/basic` 失效 | 新入口为 `/admin/services/keepalived-ha/overview`，菜单不变 |
| 移除 `failover_watchdog` 服务 | 手工启用过该服务的用户会看到服务消失 | uci-defaults 主动 stop/disable 并删除 |
| 移除 `/etc/keepalived/template` 与 `vip_manager.sh` | 自定义脚本引用会失效 | uci-defaults 清理；README 说明替代方案（hotplug） |
| 生成的配置路径变为 `/var/etc/keepalived-ha.conf` | 习惯改 `/etc/keepalived/keepalived.conf` 的用户改了无效 | README 明确“不要改生成文件”，改 UCI |
| 默认 `vrrp_version=3`（仅新装） | 与仍在 v2 的旧节点混跑会双主 | 升级场景由迁移强制保持 v2；新装两端一起装 |

---

## 4. 升级与回滚

升级步骤：

1. 备份 `/etc/config/keepalived-ha` 与 `/etc/keepalived/`。
2. 先升级当前 **BACKUP** 的一侧；观察 `status.sh --json` 中 `state` 仍为 BACKUP。
3. 再升级持有 VIP 的一侧；升级过程中 keepalived 会被 stop（安装后 procd 启动），VIP 会漂移一次，属预期。
4. 两端都升级完成后，可选统一切 v3。

回滚：

- 重装 v1 的 ipk 即可；v2 写入的 `/etc/sysctl.d`、`/etc/nftables.d` 文件保留（无害，且对 v1 有帮助）。
- 若 v1 依赖 `failover_watchdog`，需重新 `/etc/init.d/failover_watchdog enable`（文件已随 v1 包恢复）。

---

## 5. 风险登记

| 风险 | 触发条件 | 缓解 | 残余风险 |
|---|---|---|---|
| 配置写错导致服务不启动 | 用户手改 UCI | `genconf --check` + `keepalived -t` 双重校验，失败不启动且保留上次配置 | 低 |
| 升级窗口双主 | 两端 `vrrp_version` 不一致 | 迁移强制保持 v2；文档要求先升 BACKUP | 中（依赖操作顺序） |
| fw4 不加载 `/etc/nftables.d` 片段 | 非 fw4 系统/异常 | 运行时 `nft insert` 兜底 + 防火墙 hotplug 回填 | 低 |
| 通知/服务联动阻塞 keepalived | Webhook 慢 | 全部后台执行 + 超时 | 低 |
| 看门狗与 keepalived 抢 VIP | MASTER 但 VIP 未绑定 | 连续 3 次（约 30s）才补绑，且 `ip addr add` 幂等 | 低 |
| LuCI JS 未在真机验证 | 浏览器/rpcd ACL | 通过 `status.sh` 等 CLI 也可完整运维；测试报告列为待验收项 | 中 |
| CI 未实跑 | Actions 环境差异 | 提供本地 SDK 编译命令；workflow 仅作模板 | 低 |

---

## 6. 后续（未纳入本次）

- `vrrp_sync_group`（多实例同进同退）
- 完整 gettext `po/` 与英文文档
- conntrackd 一键配置生成（当前只做 MASTER 钩子）
- 端到端集成测试（QEMU 双 OpenWrt + 真实 keepalived）
