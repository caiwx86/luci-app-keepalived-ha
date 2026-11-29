# v2.0 测试报告

> 被测版本：2.0.0-r1（已合并到 main）
> 归档说明：测试代码已从生产树移除，快照保存在标签 `v2.0.0-tests`（本文为归档时的报告）
> 测试时间：2026-11-29
> 结论：**46 / 46 断言通过**；代码级与配置级验证通过，**硬件/浏览器级待现场验收**（见 §7）。

---

## 1. 范围与方法

目标不是“把功能点一遍”，而是回答三个问题：

1. v1 已知的 8 类生产缺陷是否真的被修掉（回归测试）。
2. 生成的 keepalived 配置是否**语法合法**、参数自洽（指令白名单 + 语义校验）。
3. 边界条件下脚本是否会产生错误动作（超时、空配置、参数越界、升级迁移）。

四层验证：

| 层 | 手段 | 说明 |
|---|---|---|
| 静态 | `dash -n`、bashism 扫描、`node --check`、JSON 解析 | 抓语法/可移植性回归 |
| 单元/契约 | 桩程序（uci/ip/nft/ping/nc/logger/curl/hotplug-call/timeout/keepalived） | 在 macOS 上真实执行脚本逻辑 |
| 配置语法 | `tests/lib/lint_keepalived_conf.py` | 按 keepalived 指令白名单解析生成结果 |
| 迁移 | 用 v1 形态的 UCI 跑 `uci-defaults` | 断言协议版本、优先级、联动行为的迁移结果 |

测试脚本全部以 **dash** 执行，模拟 busybox ash 的 POSIX 约束。

---

## 2. 环境

| 项 | 值 |
|---|---|
| 主机 | macOS 27.2.1 (arm64) |
| Shell | dash（POSIX 模式） |
| Node | v20.20.2 |
| Python | 3.15.2 |
| Git | 2.56.1 |
| shellcheck | 未安装（改用 dash 解析 + 自写 bashism 扫描） |
| keepalived | 主机未安装（用桩 + 指令白名单替代） |
| OpenWrt 真机 | **无** |

环境记录见 `tests/results/environment.txt`，完整 TAP 输出见 `tests/results/latest.tap`。

---

## 3. 结果汇总

```
1..46
# pass 46, fail 0
```

| 组 | 断言数 | 结果 |
|---|---|---|
| genconf（配置生成/校验） | 18 | 全部通过 |
| check（健康检查） | 3 | 全部通过 |
| notify（状态/通知/联动） | 4 | 全部通过 |
| status（状态 JSON） | 3 | 全部通过 |
| setup（sysctl/防火墙） | 3 | 全部通过 |
| migrate（v1 迁移） | 4 | 全部通过 |
| static（语法/可移植性） | 4 | 全部通过 |
| shellcheck（静态检查） | 1 | 全部通过（0 警告） |
| lint（keepalived 语法） | 2 | 全部通过 |
| packaging（安装清单/版本一致性） | 2 | 全部通过 |
| luci-js（视图渲染） | 1 | 全部通过 |
| ci（工作流） | 1 | 全部通过 |
| **合计** | **46** | **46 pass / 0 fail** |

---

## 4. 用例明细

### 4.1 genconf（17）

1. 主路由角色默认值：`priority 50`、`state BACKUP`、VIP `/24`、`version 3`、无认证块。
2. 从路由角色默认值：`priority 100`（从 `peer.priority` 继承）。
3. 单播模式生成 `unicast_peer`。
4. v2 + PASS 认证块正确生成。
5. v3 + 认证 → **拒绝**（退出码非 0）。
6. VRID 300 → **拒绝**。
7. VIP 等于接口自身地址 → **拒绝**（对应“VIP 写成主路由 IP”的经典事故）。
8. IPv6 VIP 生成独立 `native_ipv6` 实例。
9. 额外 `instance` 段生成第二个实例。
10. 跨实例重复 VRID → **拒绝**（v4/v6 同 VRID 合法，已按地址族区分）。
11. 权重不足时告警（`priority + weight >= 对端优先级`）。
12. 未配置检查目标时**不生成** `vrrp_script/track_script`。
13. `preempt=0` → `nopreempt`。
14. `preempt_delay=30` → 正确输出。
15. `--stdout` 两次输出完全一致（确定性）。
16. 写入模式重复执行内容不变（幂等）。
17. `--check` 不写任何文件。

### 4.2 check（3）

1. ping 失败 → 退出码 1，状态文件 `ok=1`。
2. `cmd:` 成功 → 退出码 0（含空格命令按单个目标解析）。
3. `check_mode=any` 时“一失败一成功”判为健康。

### 4.3 notify（4）

1. 状态写入 `$STATE_DIR/<instance>.state`。
2. `hotplug-call` 收到 `ACTION/INSTANCE` 环境变量。
3. 同一状态重复通知只执行一次服务联动（去重）。
4. Webhook 异步发出（不阻塞）。

### 4.4 status（2）

1. 输出为合法 JSON。
2. 字段正确：role、实例 state、VIP 绑定、对端在线。

### 4.5 setup（3）

1. 写入 `ip_nonlocal_bind=1`。
2. 创建独立 nft 表 `inet keepalived_ha` 并添加 112 放行规则。
3. 表已存在时不再重复添加（幂等）。

### 4.6 migrate（4）

1. v1 配置迁移后保持 `vrrp_version=2`（防止滚动升级双主）。
2. 保持 `auth_type=PASS` / `auth_pass=1111`。
3. 优先级从 `main.priority` 迁移到 `general.priority`。
4. 全新安装不做任何迁移写入。

### 4.7 static（4）

1. 所有随包脚本在 dash 下解析通过。
2. 无 bashism（`[[`、`=` 正则、`/dev/tcp`、`function`、`echo -e`）。
3. 4 个 LuCI JS 视图 `node --check` 通过。
4. menu.d / acl.d 为合法 JSON。

### 4.8 packaging（2）

1. Makefile 里安装的每个文件都存在，并且 files 目录下没有漏装的孤儿文件。
2. PKG_VERSION 与 lib.sh 的 KA_VERSION 一致。

### 4.9 lint（2）

1. 生成的配置通过 keepalived 指令白名单与语义检查。
2. **反例**：v1 的 `control_openclash` 指令被明确判定为非法。

---

## 5. v1 缺陷 → 回归覆盖

| v1 缺陷 | 覆盖用例 |
|---|---|
| `#!/bin/bash` 在原生 OpenWrt 上不启动 | static-1/2 |
| `control_openclash` 非法指令 | lint-2、lint-1 |
| `preempt` 选项是死配置 | genconf-13/14 |
| `grep -qw $VIP` 子串误判 | status-2（精确绑定判定）、genconf-7 |
| PID 文件写入日志文本 | 由 procd 取代，static 全量解析 |
| fw4 reload 丢 VRRP 规则 | setup-2/3 |
| 无单播/IPv6/多实例 | genconf-3/8/9 |
| 升级后协议版本不一致导致双主 | migrate-1/2 |

---

## 6. 稳定性设计确认

| 稳定性措施 | 验证方式 | 结论 |
|---|---|---|
| 配置非法时**不**启动/不重启 | genconf 的 4 个拒绝用例 + `keepalived -t` 双校验 | 已验证 |
| 配置写错不会破坏上一次可用配置 | `--check` 不落盘、写入走原子替换 | 已验证（genconf-17） |
| 改配置不丢 VIP | reload 走 `kill -HUP`，失败才 restart | 代码审查通过，**待真机** |
| 进程崩溃自动拉起 | procd `respawn 3600 5 5` | 待真机 |
| 通知/服务联动不阻塞 VRRP 线程 | 全部后台子 shell + 超时 + flock | 已验证（notify-4） |
| 健康检查不会拖死 keepalived | 总预算 `check_interval - 1`，超预算记失败 | 已验证（check-1..3） |
| 看门狗不与 keepalived 抢 VIP | 连续 3 次缺失才补绑，`ip addr add` 幂等 | 代码审查通过，待真机 |
| 防火墙规则持久化 | 独立 nft 表 + firewall hotplug + watchdog 回填 | 已验证创建/幂等逻辑，**待真机** |

---

## 7. 未覆盖项（需现场验收）

| # | 项目 | 原因 | 验收方法 |
|---|---|---|---|
| 1 | procd 启动/重载/respawn | macOS 无 rc.common/procd | 真机 `/etc/init.d/keepalived-ha restart`，`ps` 看 procd 子进程 |
| 2 | rpcd ACL | 无 rpcd | 非 root 会话打开页面，确认 403/正常 |
| 3 | LuCI 页面渲染 | 无浏览器 | 4 个页面逐页点开，改一项配置保存并应用 |
| 4 | 独立 nft 表与 fw4 共存 | 无 fw4 | `fw4 reload` 后 `nft list table inet keepalived_ha` |
| 5 | SIGHUP 热加载保持 VIP | 无 keepalived | 改 priority → `ip a` 观察 VIP 不消失 |
| 6 | apk postinst/conffiles | 无 apk | 24.10 安装/卸载/重装，确认配置不被覆盖 |
| 7 | 真实 VRRP 切换 | 无对端 | 见下方清单 |
| 8 | IPv6 VIP/RA | 无 IPv6 环境 | 双栈环境验证 ND 与 RA |
| 9 | conntrackd 钩子 | 实验能力 | 装 conntrackd 后观察 `-c` 执行 |
| 10 | GitHub Actions | 未触发 | 推 tag 后检查产物 |

### 真机验收清单（建议按序执行）

```
# 1. 安装与配置校验
opkg install luci-app-keepalived-ha_2.0.0-r1_all.ipk
/usr/libexec/keepalived-ha/genconf.sh --check
keepalived -t -f /var/etc/keepalived-ha.conf

# 2. 服务与状态
/etc/init.d/keepalived-ha enable && /etc/init.d/keepalived-ha start
/usr/libexec/keepalived-ha/status.sh --json | jsonfilter -e '@.service.running'

# 3. 报文
tcpdump -i br-lan -nn vrrp -c 5

# 4. 切换（在持有 VIP 的一侧执行）
kill -TERM $(pgrep -f keepalived); sleep 1; ip -4 a show br-lan | grep <VIP>
# 期望：VIP 在对端出现，业务中断 < 3s

# 5. 热加载不丢 VIP
uci set keepalived-ha.general.preempt_delay=30 && uci commit
/etc/init.d/keepalived-ha reload
sleep 2; ip -4 a show br-lan | grep <VIP>   # 期望：仍在本机

# 6. 健康检查降权
uci set keepalived-ha.general.check_targets='cmd:false'
/etc/init.d/keepalived-ha reload
# 期望：fall 次数后本机变 BACKUP，VIP 漂到对端

# 7. 防火墙
fw4 reload; nft list ruleset | grep 'ip protocol 112'

# 8. 页面
浏览器打开 服务 → Keepalived HA，依次检查 概览/设置/实例/日志

# 9. 回滚
opkg install --force-reinstall luci-app-keepalived-ha_1.0-r4_all.ipk
/etc/init.d/failover_watchdog enable && /etc/init.d/failover_watchdog start
```

---

## 8. 放行建议

- **可进入灰度**：单台先升级（优先升级当前 BACKUP 的一侧），观察 30 分钟：
  - `status.sh --json` 中 `state` 稳定
  - `logread | grep keepalived` 无非预期 MASTER/BACKUP 抖动
  - 页面对端显示在线
- **再升级持 VIP 的一侧**：会造成一次毫秒级 VIP 漂移，建议在维护窗口执行。
- 两端升级完成后，按需统一切 `vrrp_version=3`，一次只改一端会双主——**必须同时改**或短时间内先后改（间隔 < Master_Down 3s 不可行，故建议先停掉一侧再改）。
- 出现异常时优先收集：`diagnose.sh` 输出、`status.sh --json`、`logread -e keepalived`。

---

## 9. 复现

```
git clone https://github.com/caiwx86/luci-app-keepalived-ha.git
cd luci-app-keepalived-ha
git checkout v2.0.0-tests -- tests       # 先恢复归档的测试
dash tests/run.sh                       # 46 项
cat tests/results/latest.tap            # 已保存的完整输出
```

---

## 10. 评审回归

提交前做了一次独立只读评审，发现 5 个 P0、12 个 P1；修复后新增/调整的用例：

| 回归点 | 用例 |
|---|---|
| 防火墙改为独立 nft 表（不再依赖 fw4 include 语义） | setup-1..4 |
| sidecar 分隔符与字段顺序 | status-3（genconf → status 往返） |
| 迁移不再强行把新装环境降级到 v2 | migrate-4 |
| 重复 VRID 只按“同接口 + 同地址族”判定 | genconf-10 |
| 生成的配置通过指令白名单 | lint-1/2 |

评审中未能由自动化验证的部分（LuCI 渲染、procd、真实 nft/fw4）仍列在 §7，需真机验收。

---

## 11. 第二轮修复验证（已知问题）

| 修复点 | 用例 / 方式 | 结果 |
|---|---|---|
| 接口晚就绪时延长重试，且只对“缺接口”重试 | genconf 退出码 3 用例 | 通过 |
| `rp_filter` 原值记录与还原 | setup 往返用例 | 通过 |
| LuCI 四视图可渲染、按钮可用、`uci.apply()` 被调用 | luci-js（Node mock，真实执行视图源码） | 通过 |
| CI 工作流结构、矩阵、动态 SDK 解析 | ci 用例（Ruby YAML 解析 + 内容断言） | 通过 |
| 重复 VRID 判定、迁移、防火墙幂等 | 既有用例回归 | 通过 |

仍未闭环（必须真机）：SIGHUP 后进程存活与 VIP 保持、procd 重启策略、真实 fw4/nft 加载、浏览器实际渲染。

补充：`shellcheck 0.10.0 -s sh -S warning` 对 13 个随包脚本为 **0 警告**（排除 rc.common 与版本常量相关的 SC2034 误报）。
