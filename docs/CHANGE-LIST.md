# v2.0 改动清单

> 版本：1.0-r4 → 2.0.0-r1
> 目标：可用于生产环境的双路由 VRRP 高可用套件
> 分支：`v2.0`（已合并到 `main`）　｜　测试报告见 `docs/TEST-REPORT.md`
> 说明：文中提到的 `tests/` 已从生产树移除，快照保存在标签 `v2.0.0-tests`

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
| 主机准备 | `setup.sh` + `fw.sh`（新增） | sysctl.d、独立 nft 表（不依赖 fw4 内部结构）、rp_filter |
| 守护 | `watchdog.sh`（新增） | 对端存活、防火墙回填、VIP 自愈、可选脑裂检测 |
| 迁移 | `etc/uci-defaults/90_luci-app-keepalived-ha`（新增） | v1 配置迁移、协议版本保持 v2、清理旧文件 |
| 前端 | `htdocs/.../view/keepalived-ha/*.js`（新增） | Lua CBI → LuCI JS，4 个页面 + menu.d + acl.d |
| 打包 | `Makefile`（重写） | 依赖收敛、conffiles、postinst/prerm、apk/ipk 同源 |
| 测试 | `tests/`（已移出生产树） | 归档于标签 `v2.0.0-tests`：46 项断言 + 指令 lint + LuCI 视图渲染 + shellcheck |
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
| 组播放行规则靠 `nft add` / 重写 `/etc/nftables.conf`，fw4 reload 后丢失 → 脑裂 | 独立表 `inet keepalived_ha`（hook input priority -10）+ 防火墙 hotplug 回填；不使用 `/etc/nftables.d`，因为 fw4 会在声明自己的 chain 之前 include 这些文件，裸 `chain input` 会让 fw4 启动失败 |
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

- 生成物固定为 `/var/etc/keepalived-ha.conf`，`keepalived -f` 指定，**不改写** `/etc/keepalived/keepalived.conf`（v1 升级时重命名为 `.v1.bak`）（v1 会直接覆盖，且安装时禁用官方服务）。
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

- 重装 v1 的 ipk 即可；`postrm` 会清理 `/etc/sysctl.d/90-keepalived-ha.conf` 与运行态目录。
- 若 v1 依赖 `failover_watchdog`，需重新 `/etc/init.d/failover_watchdog enable`（文件已随 v1 包恢复）。

---

## 5. 风险登记

| 风险 | 触发条件 | 缓解 | 残余风险 |
|---|---|---|---|
| 配置写错导致服务不启动 | 用户手改 UCI | `genconf --check` + `keepalived -t` 双重校验，失败不启动且保留上次配置 | 低 |
| 升级窗口双主 | 两端 `vrrp_version` 不一致 | 迁移强制保持 v2；文档要求先升 BACKUP | 中（依赖操作顺序） |
| fw4 重启后 nft 表被清 | `flush ruleset` 类操作 | 防火墙 hotplug + watchdog 每 60s 回填；表创建幂等 | 低 |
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

---

## 7. 独立代码评审驱动的修复

v2 提交前做了一次独立评审（只读、按 P0/P1/P2 分级），下列问题已全部修复并补了回归用例：

| 级别 | 问题 | 修复 |
|---|---|---|
| P0 | 往 `/etc/nftables.d` 写裸 `chain input`，fw4 会在自己的 chain 之前 include，重启后 fw4 直接失败 | 改为独立表 `inet keepalived_ha` |
| P0 | LuCI 的 `map.save()` 只暂存不落盘，改配置实际没生效 | 保存后补 `uci.apply()` |
| P0 | 用了不存在的 `L.poll`，概览/日志页渲染即抛异常 | 恢复 `require poll` |
| P0 | 配置校验失败时 reload 仍会 stop，一个笔误就把 VIP 打掉 | 校验失败直接返回，保持运行中的实例 |
| P0 | nft 会把 112 渲染成 `vrrp`，旧匹配永远失败，watchdog 每 60s 重复插规则 | 同时匹配 `112` 与 `vrrp` |
| P1 | 实例 sidecar 用 tab 分隔且含空字段，字段整体错位（VIP 显示成 51） | 改管道分隔并写入真实 VIP，补往返用例 |
| P1 | 概览页自动刷新一次后再也不更新 | 替换节点后重新赋值 |
| P1 | keepalived 已死但状态仍是 MASTER 时，watchdog 会补绑 VIP | 自愈前要求进程存活且状态在 60s 内 |
| P1 | watchdog 只在启动时读一次配置，改 VIP 后仍“治愈”旧地址 | 每轮重读 UCI |
| P1 | 服务联动去重是全局的，v6 实例的 BACKUP 会停掉主实例启动的服务 | 去重键按实例名 |
| P1 | 升级后 postinst 只 enable 不 start，服务一直停到重启 | postinst 直接 restart，并补 postrm 清理 |
| P1 | IPv6-only 配置无法生成（vip 必填） | 允许只配 `vip6`，v4 实例自动省略 |
| P1 | 不同接口复用同一 VRID 被误判为冲突 | 冲突键改为 `接口 + 地址族 + VRID` |
| P1 | Webhook 模板替换未转义 | 值先做 JSON 转义 |
| P1 | 生成的配置含 `auth_pass` 但权限 0644 | 改为 0600 |
| P1 | IPv6 健康检查被“端口”解析吃掉 | 支持 `[v6]:port` 与裸 v6 |
| P1 | 迁移脚本执行后不清理，每次启动都跑 | 执行成功自删除，旧 conf 备份为 `.v1.bak` |
| P2 | 对端一行把 DOM 节点拼进字符串，页面显示 `[object HTMLSpanElement]` | 改为节点数组 |
| P2 | `vip6_prefix` 缺 UI 与文档 | 补字段与说明 |
| P2 | VIP 自愈只覆盖主实例 | 遍历全部实例 |
| P2 | “是否运行”判断会误认可执行任意 keepalived | 只认带本配置文件进程 |

二审遗留项已在下一轮修复，见 §8。

---

## 8. 第二轮：已知问题与风险修复

| 问题 | 修复 | 验证 |
|---|---|---|
| 开机时接口未就绪，服务 4 秒内就放弃 | `genconf` 在“仅缺接口”时返回退出码 3；init 最多重试 10 次 × 3 秒（约 30 秒），其它配置错误立即失败 | genconf 退出码用例 |
| 关闭 `anti_rp_filter` 后，已经生效的宽松模式不会恢复 | 记录每个接口的原值到状态目录，关闭时用 `sysctl -w` 还原并清理记录 | setup 往返用例 |
| 卸载残留：nft 表、`/var/etc` 生成物 | `postrm` 删除表与生成物 | 代码审查 |
| CI 里 SDK 地址写死 `.tar.xz`，而 24.10 实际是 `.tar.zst` | 从发布目录动态解析文件名，并安装 `zstd` | CI 用例 + 真实目录核对 |
| LuCI 页面只能靠人眼验证 | 新增 Node 版 LuCI 运行时 mock，真实执行四个视图的 `load()` / `render()` / 按钮回调，断言 `uci.apply()` 与 `poll` 注册 | luci-js 用例（7 个断言） |
| SIGHUP 后进程异常退出时无人兜底 | reload 后 1 秒检查进程存活，异常则自动 `start` | 代码审查（待真机） |
| conntrack 只有一个钩子，没有使用说明 | 新增 `docs/CONNTRACKD.md`（含配置样例、防火墙、风险） | — |

补充：安装了 `shellcheck` 时测试会多跑一项静态检查（本地以 0.10.0 验证为 0 警告），未安装则跳过。

---

## 9. 生产化收尾

主线（main）只保留运行所需文件：

| 动作 | 说明 |
|---|---|
| 删除 `tests/` | 归档到标签 `v2.0.0-tests`，需要时 `git checkout v2.0.0-tests -- tests` 恢复 |
| 删除测试专用钩子 | `KA_DRY_RUN`、`KA_SYSCTL_FILE`、`KA_RP_FILTER_DIR`、未使用的 `KA_ETC_DIR` 与 `ka_num` |
| 固化路径 | `KA_SCRIPTS`、`/etc/sysctl.d/`、`/proc/sys/net/ipv4/conf` 改为常量，环境变量无法再把写入重定向到别处 |
| 就地化简 | `instance_prefix` 内联；`status.sh` 未使用字段标记为 `_` |
| 启动前置检查 | keepalived 未安装时直接报错，不再交给 procd 反复 respawn |
| CI | 只在 `main` 与 tag 上构建，产物为 ipk/apk |
| 修复 rpcd ACL | `file` 作用域必须写成 `"<路径>": ["exec"]`；原来的 `"exec": {路径: [...]}` 会被 rpcd 当作未知对象忽略，界面报“没有权限” |
| VIP 误判 | keepalived 自己绑定的 VIP 带 `proto keepalived`，reload 时被当成静态地址而拒绝配置（真机复现） | 只看静态地址；新增接口子网与 VIP 越界告警 |
| notify 无参数 | 部分 keepalived 构建调用 notify 脚本时不传参数，状态文件永远写不出来 | 改为按状态生成的三个入口脚本，显式传入 MASTER/BACKUP/FAULT |
| 状态页信息 | `status.sh` 增加 `config.subnet`，概览页在 VIP 越界时显示红色提示 |
| 功能开关联动 | 设置页新增 `ipv6` 总开关：关闭时隐藏并忽略 IPv6 字段；`control_service` 关闭时隐藏服务名/动作；对端 IPv6 仅单播 + IPv6 时显示 |
| 保存前探测 | 保存并应用时先用新目标做一次并行探测，不可达则拒绝保存并提示更换，避免写入不可用的检查目标 |
| 健康检查防抖 | 原实现顺序 ping 多个目标（最坏 2×2 秒），超过 keepalived 的 `timeout 2` 被判超时，优先级 150→40 导致 VIP 每 1-2 分钟来回切换；现改为并行探测（最坏 2 秒）+ keepalived 超时 = check_timeout+1 |
| 抢占延迟默认值 | `preempt_delay` 默认 30 秒（界面/UCI/genconf 同步） |
| 降权值调整 | 从路由优先级改为 150 后，`health_weight` 默认改为 -110，否则 150-60=90 仍高于主路由 50，健康检查无法触发切换 |
| 脚本安全自愈 | 个别镜像 `/`、`/usr` 属主不是 root，keepalived 会禁用所有 track 脚本；`setup.sh` 启动时自动 chown，失败时 init 会以“无健康检查”的配置降级启动而不是整体失败 |
| 真机验证 | LibWrt 25.12 / aarch64 / keepalived 2.3.3：reload 成功、SIGHUP 保 VIP、状态 MASTER/BACKUP 正确、VIP 越界告警生效 |
