# SMB3 配置微调实测方案（tc-webshare）

| 项目 | 内容 |
| --- | --- |
| 日期 | 2026-11-30 |
| 范围 | **只做设计与文档落盘；不改设备、不改代码、不 push** |
| 设备现状 | Apple Time Capsule Gen5 / NetBSD 6 / 1 GHz 单核 Cortex-A9 / 256 MB RAM / dk2 HFS+ |
| 运行栈 | 上游 TimeCapsuleSMB v3.8.9 / Samba 4.25.1，官方 `tcapsule deploy` 部署，开机自启 |
| 当前实测 | 读 **30.8** / 写 **24.6** MB/s；原生 SMB 读 17.9 / 写 22.9；裸盘上限读 107 / 写 73 |
| 上游源码 | `/tmp/tcsmb_upstream/`（v3.8.9，**本地副本，仅只读分析；`.env` 含设备密码，未读取、未写入本报告**） |
| 关联文档 | `docs/smb3-cutover-design.md` §11；`docs/nfs-vs-samba-benchmark.md` |

标记约定：**【源码】**=上游源码逐行确认；**【实证】**=此前真机实测；**【推断】**=基于源码/实测推导；**【外部】**=本机 man page / 上游文档。

---

## 0. 一句话结论

> **配置层面基本已经到顶，剩余空间预计 0–5%。** 上游 v3.8.9 把 RCVBUF 2 MiB、发送缓冲自动调优、aio_fork 2 helper、签名/加密算法按 CPU 成本排序、max smbd processes 12 全部**硬编码**在 smb.conf 模板生成器里，且这些值都是上游实测选出的最优点；当前 30.8 / 24.6 MB/s 正是这套默认值的产物。签名/加密在当前配置下**已经不生效**（macOS 默认不签名、不加密），没有"关掉可提速"的空间。
>
> 真正值得做的只有两件事：**（T0）确认 Mac 侧 `nsmb.conf` 没开 `signing_required`**——若误开，去掉可拿回约 2× 读吞吐（零设备改动）；**（T1）aio_fork 开/关 A/B**——唯一还能通过官方途径改、且触及 I/O 路径的开关，预期中性或负收益。除此之外没有值得 restart 设备的配置项。

---

## 1. 配置可控性分析（基于上游 v3.8.9 源码）

### 1.1 smb.conf 是怎么来的（决定性链路）

**【源码】 渲染链路如下：**

```
Mac 端 .env（或 app 设备 profile / deploy 命令行 flag）
  └─ services/deploy.py :: render_flash_runtime_config()   [:1986]
       └─ 生成 /mnt/Flash/tcapsulesmb.conf（普通 key=value 文本，持久）
            └─ 设备开机 → /mnt/Flash/rc.local → boot.sh → exec /mnt/Flash/service manager  [assets/boot/samba4/boot.sh:117]
                 └─ manager 首次 stage → samba/staging.c :: tc_samba_stage()  [:562]
                      └─ tc_runtime_config_load() 读 Flash 配置  [samba/config.c:41]
                      └─ tc_samba_render() **逐行写出** /mnt/Memory/samba4/etc/smb.conf  [samba/config.c:82]
```

结论三条：

1. **tmpfs 里的 smb.conf 是渲染产物，不是配置源**。直接改它会被下次 stage 覆盖，重启必失——与 lead 的只读探测判断一致。
2. **manager 不监听 Flash 配置文件变化**：`tc_runtime_config_load()` 只在 stage 时调用（staging.c:87 → config.c:41）；manager 主循环只因 hostname 变化等触发 restage（manager.c:456），**没有配置热重载**。改持久配置必须让 manager 重新 stage，可靠方式是**重启设备**。
3. **smb.conf 的每一个性能相关行都来自 C 模板 `build/native/samba/config.c`，不是某个可填的配置文件**。

### 1.2 官方可持久修改的全部 13 个 managed 键

**【源码】** `core/runtime_settings.py::COMPARED_SETTINGS[:40]`、`services/deploy.py::render_flash_runtime_config()[:2024]`。这是 deploy 会写进 `/mnt/Flash/tcapsulesmb.conf`、doctor 会比对的**完整集合**：

| Flash 键 | .env 键 | CLI deploy flag | 对 smb.conf 的实际作用 | 与吞吐相关？ |
| --- | --- | --- | --- | --- |
| `REQUIRE_SMB_SIGNING` | `TC_REQUIRE_SMB_SIGNING` | `--require-smb-signing` / `--no-...` | 开→`server signing = mandatory` | ⚠️ 开则大幅变慢 |
| `REQUIRE_SMB_ENCRYPTION` | `TC_REQUIRE_SMB_ENCRYPTION` | `--require-smb-encryption` / `--no-...` | 开→`server smb encrypt = required` + 强制 SMB3 | ⚠️ 开则大幅变慢 |
| `DISABLE_SMB_ENCRYPTION` | `TC_DISABLE_SMB_ENCRYPTION` | `--disable-smb-encryption` / `--no-...` | 开→`server smb encrypt = off`（仅停止**提供**加密） | ⚠️ 当前已无成本，见 §2 |
| `ANY_PROTOCOL` | `TC_ANY_PROTOCOL` | `--any-protocol` / `--no-...` | 开→SMB1 + NTLMv1（`min protocol = NT1`） | ⚠️ 开则更慢且不安全 |
| `VFS_AIO_FORK_ENABLED` | `TC_VFS_AIO_FORK_DISABLED`（**反向**） | `--disable-vfs-aio-fork` / `--enable-vfs-aio-fork` | 开→vfs objects 加 `aio_fork`；`aio read/write size = 1`；`aio_fork:max_children = 2`；关→三项全去掉/改 0 | ✅ **唯一真正的 I/O 路径开关** |
| `FRUIT_METADATA_NETATALK` | `TC_FRUIT_METADATA_NETATALK` | `--netatalk` / `--no-netatalk` | `fruit:metadata = netatalk\|stream`；**HFS+ 一律用原生 resource fork** | ❌ 对 dk2 无影响 |
| `SMB_BROWSE_COMPATIBILITY` | `TC_SMB_BROWSE_COMPATIBILITY` | `--smb-browse-compatibility` / `--no-...` | `restrict anonymous = 0\|2` | ❌ |
| `INTERNAL_SHARE_USE_DISK_ROOT` | `TC_INTERNAL_SHARE_USE_DISK_ROOT` | `--internal-share-use-disk-root` / `--no-...` | 共享路径 `ShareRoot` ↔ 磁盘根 | ❌ 且用户要求不动数据 |
| `MDNS_ADVERTISE_AFP` | `TC_MDNS_ADVERTISE_AFP` | `--mdns-advertise-afp` / `--no-...` | Bonjour 是否宣告 AFP | ❌ |
| `ATA_IDLE_SECONDS` | `TC_ATA_IDLE_SECONDS` | （无 CLI flag，改 .env） | 设备 `ata_idle`，默认 300 s | ❌ 只影响冷盘唤醒，见 §7 |
| `ATA_STANDBY` | `TC_ATA_STANDBY` | （无 CLI flag，改 .env） | 设备 standby 计时 | ❌ |
| `RSYNC_ENABLED` | 无 .env 键 | `--enable-rsync` | 873 端口 rsync daemon | ❌ 开了多占资源 |
| `SMBD_DEBUG_LOGGING` / `MDNS_DEBUG_LOGGING` | `TC_DEBUG_LOGGING` | `--debug-logging` / `--no-...` | `log level = 10`、`max log size = 2097151` | ⚠️ 开则日志写盘拖慢，**绝不用于测速** |

> 此外 `TC_DEPLOY_RELEASE_TAG` / `TC_DEPLOY_CLI_VERSION_CODE` / `TELEMETRY` / `DISKD_USE_VOLUME_ATTEMPTS` 会写进 Flash 文件，但不属于用户可调的设置项。

### 1.3 硬编码在模板里、官方途径**无法改**的性能参数

**【源码】** `build/native/samba/config.c:135-171` 与 `build/native/samba/runtime.h`：

| 参数 | 当前值 | 为何不能改 / 为何不该改 |
| --- | --- | --- |
| `socket options = TCP_NODELAY SO_RCVBUF=2097152` | NetBSD 6 RCVBUF 2 MiB | **【源码】config.c:136-140 直接 fprintf 写死**；RCVBUF 来自 `TC_SMBD_RCVBUF()` 宏（runtime.h:47），值 2 MiB 是 issue 386 用 1/2/4/8/12 连接对照实验选出的。**`SO_SNDBUF` 在 NetBSD 6 被刻意留空**——config.c:137 注释："NetBSD 6 autosizes sends; an explicit SO_SNDBUF would disable it"，runtime.h:48-53 说明 manager 启动前已把 sbmax 从 256 KiB 抬到 2 MiB。**追加 SO_SNDBUF 会关掉自动调优，大概率负收益**。 |
| `aio read size = 1` / `aio write size = 1` | 1（所有 I/O 都走 aio_fork） | **【源码】config.c:158-161**：只由 `aio_fork` 布尔决定 1 或 0。**1 已经是"最小阈值=全量异步"**，调大只会减少异步覆盖、降低收益，不是调大更好。 |
| `aio_fork:max_children = 2` | 2 | **【源码】config.c:195-199** 写死；注释：一台 Mac 最多用 2 个 helper，"more were no faster"，2 还把内存限制在 16 MiB/客户端/共享。 |
| `max smbd processes = 12` | 12 | **【源码】config.c:166** 写死；注释：为 8 个备份客户端的 durable reconnect 留槽位。调大反而撞 16 MB tmpfs 的 TDB 上限（【实证】基准文档 §3.2 并发 2-3 流就 smbd panic）。 |
| `server smb3 signing algorithms` | `HMAC-SHA256 AES-128-CMAC AES-128-GMAC` | **【源码】config.c:153** 写死；顺序按真机 CPU 秒数排序（runtime.h:141-152 注释：NetBSD 6 HMAC-SHA256 9.4 / AES-128-CMAC 12.0 / AES-128-GMAC 38.4 CPU 秒/128 MiB）。 |
| `server smb3 encryption algorithms` | `AES-128-CCM AES-256-CCM AES-128-GCM AES-256-GCM` | 同上，AES-128-CCM 20.9 CPU 秒/128 MiB 最优先。 |
| `min/max protocol = SMB2/SMB3`、`smb3 directory leases = no`、`server multi channel support = no`、`deadtime = 720`、`max open files = 512`、`fruit:*`、`tc:native symlinks = yes`、`veto files` | 全部固定 | 无 CLI / .env / Flash 键；均经上游实测选择。 |
| `read raw` / `write raw` | 不存在 | SMB1 时代参数，对 SMB 3.1.1 无效；模板根本不生成。 |

### 1.4 确切的持久修改方法（三选一）

**方法 A（推荐，官方 CLI）——编辑 `.env` 后重新 deploy：**

```bash
cd /tmp/tcsmb_upstream
# 1) 备份（.env 含设备密码，副本放仓库外，chmod 600，绝不提交）
cp .env "$HOME/tcsmb-tuning-backup/.env.$(date +%Y%m%d-%H%M)"
ssh root@<device> 'cp /mnt/Flash/tcapsulesmb.conf /mnt/Memory/tcapsulesmb.conf.bak && cat /mnt/Memory/tcapsulesmb.conf.bak'

# 2) 先 dry-run 看计划
./tcapsule deploy --dry-run

# 3) 单项修改，用 per-deploy flag（仅本次生效，不改 .env）：
./tcapsule deploy --disable-vfs-aio-fork --yes
# 或持久改 .env 里的 TC_VFS_AIO_FORK_DISABLED=true 后：
./tcapsule deploy --yes
```

- **生效条件**：deploy 上传新的 `/mnt/Flash/tcapsulesmb.conf` → **重启设备** → boot.sh → manager 重新 stage → 新 smb.conf 生效。
- **上游已知**：deploy 期间设备可能 reset（Apple 配置被重置，**用户数据不丢**，与 §11 实证一致）。必须保留 ACP 5009 救命通道与 `tcapsule uninstall` / `flash --restore` 兜底。
- **doctor 行为**：per-deploy flag 只改 Flash 文件、不改 `.env`，doctor 会 **WARN `settings_not_applied`**（不是 FAIL），提示"run deploy again or `tcapsule configure` to save device values"。这是**预期现象**，不是故障；若要静默，用 `tcapsule configure` 把设备当前值写回 `.env`，或把 flag 对应的 `.env` 键改成同值。

**方法 B（官方 macOS app）**：设备页 → "Install / Update Samba"，profile 里的开关走同一 `render_flash_runtime_config()`，同样重启生效、同样 doctor 比对。适合不熟悉 CLI 的场景。

**方法 C（设备端直接改 Flash 文件，不推荐）**：`/mnt/Flash/tcapsulesmb.conf` 是普通文本，SSH 进去改键后**必须重启设备**才会被 manager 读取；下次任何官方 deploy/app 安装会**整文件覆盖**你的改动。doctor 只比对已知键，你加的未知键**既不生效也不报警**——最容易造成"以为改了其实没改"。

### 1.5 改了会破坏 doctor / 无效的操作

| 操作 | doctor 反应 | 实际后果 |
| --- | --- | --- |
| 只改 `.env` 不 deploy | WARN `settings_not_applied`（"尚未生效，未损坏"） | 设备无变化，白测 |
| 只给 deploy 传 flag，不改 `.env` | WARN `settings_not_applied` | 设备已变，但下次 deploy 若不传 flag 会**悄悄回退**——必须记录 |
| 手改 tmpfs `smb.conf` | 不报警（doctor 只从 smb.conf 解析 `log level`） | 下次 stage/重启即失；测出来的数据无效 |
| Flash 配置里加未知键（如 `SOCKET_OPTIONS=...`） | 不报警 | `config.c` 的 `items[]` 不读它 → **完全无效**；下次 deploy 被清掉 |
| 开 `TC_DEBUG_LOGGING=true` | 与 app profile 不一致会 WARN；CLI doctor 不比对 | `log level = 10` 大量写盘，测速结果失真 |
| 开 `TC_REQUIRE_SMB_SIGNING` / `TC_REQUIRE_SMB_ENCRYPTION` | 一致则无警告 | 吞吐砍半到 1/3（见 §2），测速无意义 |

---

## 2. 当前配置的源码语义解读（把探测结果翻译清楚）

lead 的只读探测显示 smb.conf **没有** `server signing` / `server smb encrypt` 行，`.env` 四个安全开关全 false。**这完全符合源码预期，且正是上游推荐的最快状态：**

- **【源码】config.c:116-121**：只有 `REQUIRE_SMB_SIGNING` 为真才写 `server signing = mandatory`；只有 `DISABLE_SMB_ENCRYPTION` 为真才写 `server smb encrypt = off`。四个开关全 false → 两行都不生成。
- **签名实际状态 = 客户端决定**。config.c:112-115 注释："Samba 在客户端要求时对 SMB2/3 签名，standalone 默认把签名交给客户端；'disabled' 对 SMB2/3 没有任何效果"。**【外部】DETAIL.md:509**：Mac 只有 `/etc/nsmb.conf` 或 `~/Library/Preferences/nsmb.conf` 含 `signing_required=yes` 时才要求签名；**"There is no option to turn signing off, because Samba cannot turn it off for SMB2 or SMB3."**
- **【实证+源码交叉验证，签名确定是 OFF】**：上游 DETAIL.md:511-518 实测签名读 9.9 MiB/s、加密读 5.9 MiB/s、不签名读 21.9 MiB/s；当前读 **30.8 MB/s ≫ 10 MB/s**，若签名或加密在生效不可能是这个数。历史基准 `smbutil statshares` 也显示 encryption OFF。
- **加密实际状态 = 服务端提供（`if_required`）但客户端未选用**，因此**没有 CPU 开销**。设 `TC_DISABLE_SMB_ENCRYPTION=true` 只是"不再提供"，对当前 Mac **零收益**，还会让将来要求加密的客户端连不上。

**结论：所谓"签名/加密确认与关闭"已经是完成态，不是优化项。** 剩下唯一要做的动作是 §3 的 T0 诊断（确认 Mac 侧没开 `signing_required`）。

---

## 3. 实测矩阵（按预期收益排序）

> 所有改设备项都遵循：**单项独立改 → 重启 → doctor → 复测 → 无收益立即回滚再试下一项**。上限 2 项设备改动（继承 §11 "两次失败即停"闸门）。

### T0 — 客户端签名/加密状态确认（P0，零设备改动，预期收益：条件性最高）

| 项 | 内容 |
| --- | --- |
| 改什么 | **不改设备**。Mac 上检查 `/etc/nsmb.conf` 与 `~/Library/Preferences/nsmb.conf` 是否含 `signing_required=yes`；挂载后 `smbutil statshares -a \| grep -A20 <share>` 记录 `SMB_VERSION`、签名/加密字段 |
| 官方途径 | 仅客户端；若误开 `signing_required`，先备份 nsmb.conf 再删除该行（或设 no），umount/remount |
| 预期收益 | **若误开：读 ~10 → ~30 MB/s（≈3×），全项目最大**；【实证】当前吞吐反推几乎可以确定没开，故**大概率 0** |
| 风险 | 极低；关闭签名降低中间人防护，仅可信 LAN 可接受；改前备份 nsmb.conf |
| 回滚 | 恢复备份的 nsmb.conf + remount |
| 测量方法 | 与基线同一套（§5）；改前/改后各 3 次 |
| 判定 | 若发现 `signing_required=yes` → 视为配置错误，直接修正并进入复测；若不存在 → **记录"已是最优"，不进设备改动流程** |

### T1 — aio_fork 开/关 A/B（P1，唯一触及 I/O 路径的官方开关）

| 项 | 内容 |
| --- | --- |
| 改什么 | `TC_VFS_AIO_FORK_DISABLED=true`（持久）或 `tcapsule deploy --disable-vfs-aio-fork`（仅本次）。效果：`vfs objects` 去掉 `aio_fork`、`aio read/write size` 从 1→0、`aio_fork:max_children` 消失 |
| 官方途径 | 方法 A（§1.4）；deploy + 重启（约数分钟） |
| 预期收益 | **中性或负**。上游理由【源码】config.c:195-199：这些内核无线程，aio_fork 是必需的异步 I/O 手段；helper ≤2、内存受控。但本机是**单客户端大文件顺序读写**（不是 Time Machine 多流），fork 开销占比可能与上游场景不同——这是唯一值得一测的理由。**估计 0–5%，乐观上限 10%** |
| 风险 | 中：一次完整 deploy + 重启（上游已知可能 reset Apple 配置，数据不丢）；关闭后若遇大量小文件/并发，性能与稳定性可能变差；doctor 会 WARN（flag 方式） |
| 回滚 | `tcapsule deploy --enable-vfs-aio-fork --yes`（或 `.env` 改回 `TC_VFS_AIO_FORK_DISABLED=false` 再 deploy）+ 重启；回滚后 doctor + 基线复测确认恢复 |
| 测量方法 | 冷/热盘分开；重点看读（aio read）与写（aio write）各自的 us/sy 变化——若 sy 占比明显下降而吞吐上升，说明 fork 开销曾是瓶颈 |
| 判定 | 达到 §5.2 的 10% 阈值才保留；否则回滚 |

### T2 — 关闭加密提供（P2，可选确认性测试，默认跳过）

| 项 | 内容 |
| --- | --- |
| 改什么 | `tcapsule deploy --disable-smb-encryption --yes` → `server smb encrypt = off` |
| 官方途径 | 方法 A；deploy + 重启 |
| 预期收益 | **0**。§2 已证明当前加密未被使用，没有 CPU 成本可省；此测试只用于把"没用加密"从推断变成源码级确认 |
| 风险 | 低但非零：要求加密的客户端（如 `smbclient --client-protection=encrypt`）将连不上；又多一次 deploy+重启 |
| 回滚 | `--no-disable-smb-encryption` 再 deploy |
| 测量方法 | 同基线 |
| 判定 | **除非用户坚持，否则不做**——用一次重启换零收益不划算 |

### 执行后收尾

任一改动保留或回滚后，都要跑 `tcapsule doctor` + `smbutil statshares -a` + 一次基线复测，确认：445 是 smbd、SMB 3.1.1、共享可写、数据完好、doctor 无 FAIL。若 doctor WARN 是 flag 造成的，用 `tcapsule configure` 把设备值写回 `.env` 消除告警。

---

## 4. 不值得测的（明确列出，避免浪费时间与重启风险）

| 候选 | 不测的理由 |
| --- | --- |
| **签名/加密"关闭提速"** | 已关闭（§2）；Samba 对 SMB2/3 **根本没有关闭签名的选项**（DETAIL.md:509），上游只有"要求签名"开关，开了只会慢 2–3×。**无空间可挤**。 |
| **`aio read/write size` 调大** | 当前 =1 已是最小阈值（全量异步）；调大反而减少异步覆盖。且 **config.c:158-161 写死**，无官方途径。 |
| **追加 `SO_SNDBUF`** | **config.c:137-140 对 NetBSD 6 刻意留空**以保留发送自动调优；manager 已把 sbmax 抬到 2 MiB（runtime.h:48-58）。追加固定值会关闭自动调优 → 预计负收益，且无官方途径。 |
| **`max smbd processes` 调大** | config.c:166 写死；12 已为 8 客户端留余量；【实证】并发 2–3 流就因 16 MB tmpfs TDB 打满而 smbd panic，调大只会更快撞墙。 |
| **`read raw` / `write raw`** | SMB1 参数，对 SMB 3.1.1 无意义；模板不生成。 |
| **客户端 `rsize/wsize`** | **【外部】本机 `man mount_smbfs` 全文无 `rsize`/`wsize`**——那是 NFS 的 `-o` 选项。mount_smbfs 可用的只有 `nobrowse`/`nostreams`/`nodatacache`/`nomdatacache`/`sessionencrypt`/`shareencrypt`/`filemode`/`dirmode` 等。`sessionencrypt`/`shareencrypt` 是**强制加密、会更慢**；`nodatacache` 只用于测量防缓存，不提速。 |
| **`TC_ANY_PROTOCOL=true`（SMB1）** | 更慢 + NTLMv1 不安全；上游明确建议保持 off。 |
| **`TC_REQUIRE_SMB_SIGNING` / `TC_REQUIRE_SMB_ENCRYPTION` 打开** | 上游实测读 21.9 → 9.9 / 5.9 MiB/s；自断一半到 2/3 吞吐。 |
| **`TC_DEBUG_LOGGING=true`** | `log level = 10` + 2 GiB 日志写盘，测速失真，纯负收益。 |
| **`TC_FRUIT_METADATA_NETATALK` 切换** | dk2 是 HFS+，resource fork 走原生路径（DETAIL.md:366/372），切换不影响大文件吞吐。 |
| **`TC_ATA_STANDBY` / `TC_SMB_BROWSE_COMPATIBILITY` / `TC_MDNS_ADVERTISE_AFP` / `TC_INTERNAL_SHARE_USE_DISK_ROOT`** | 前三个不影响 SMB 数据面；最后一个改共享根且违反"不动用户数据"约束。 |
| **MTU 9000 / Jumbo frame** | 基准文档 §2.3：Broadcom 驱动支持未知、千兆线速收益 <5%，且非官方管理范围。 |
| **Nginx/内核 TCP sysctl 二次调优** | manager 启动前已执行 `tc_samba_prepare_kernel()` 调整 sbmax/maxfiles/maxproc；重复设置无收益且可能触发内核表 panic（runtime.h:97-100 警告 maxproc 不能超 90）。 |
| **换 `smbclient` 等其他客户端测** | 会改变变量（客户端协议实现），无法与本基线可比；只作为交叉验证，不进调优矩阵。 |

---

## 5. 测试执行顺序与判定阈值

### 5.0 前置准备（任何改动之前，一次性）

1. **备份**：`/mnt/Flash/tcapsulesmb.conf`（SSH 读到 `/mnt/Memory` 并下载到本机）；`.env` 复制到仓库外目录并 `chmod 600`（内含密码，**绝不写入任何报告/仓库**）。
2. **验证救命通道**：确认 `/tmp/tcacp/` 的 ACP 5009 可达；当前 SSH 可用。二者任一不可用 → **停止调优**。
3. **记录环境**：`tcapsule doctor --json` 结果、`smbutil statshares -a` 的签名/加密字段、Mac 的两个 nsmb.conf、`netstat -i` 基线、`uname -r`（确认 NetBSD 6 以套用正确的缓冲常量）。
4. **控制变量固定**：Mac 用有线千兆（同一端口/交换机）；测试期间关闭 Time Machine、停止其他 SMB 客户端；dk2 保持挂载；每次只用**全新** 512 MiB+ 文件；每次 umount/remount；同一 `dd bs=1m`；同一挂载选项。

### 5.1 执行顺序

```
[前置备份 + ACP/SSH 验证 + doctor 绿]
        │
        ▼
S0  基线复测（热盘，3 次）── 确认 30.8/24.6 可复现（±5%）
        │  不可复现 → 先查环境（有线？缓存？其他客户端？），不要进入配置改动
        ▼
T0  Mac 侧 nsmb.conf / statshares 诊断（零设备改动）
        │  发现 signing_required=yes → 修正 + 复测 → 若回到 ~30 MB/s 则直接收工
        │  没发现 → 记录"已最优"，继续
        ▼
T1  aio_fork off：备份 → deploy flag → 重启 → doctor → 热盘 3 次 + 冷盘 1 次
        │  达标 → 保留（并把值写回 .env 消除 doctor WARN）
        │  未达标 → 立即回滚 + 重启 + doctor + 基线复测
        ▼
T2  仅当 lead/用户明确要求时做（默认跳过）
        ▼
收尾：doctor 无 FAIL / 数据完好 / 基线复测确认最终状态 / 更新本报告实测结果
```

**硬闸门**：最多 **2 次**设备配置改动（继承 §11.3）；任何一次出现黄灯、启动挂起、smbd panic、doctor FAIL → 立刻 `tcapsule uninstall` 或 `flash --restore`，**不再重试**。

### 5.2 判定阈值（防测量噪声误判）

历史噪声水平【实证】：读 38.4/38.2/38.3（±0.3%）、写 26.8/25.7/27.1（±5%）。据此：

| 判定 | 条件 |
| --- | --- |
| **有效（保留）** | 目标指标**中位数提升 ≥10%**，且 3 次中至少 2 次高于基线中位数，另一指标无 >5% 回退 |
| **可疑（加测）** | 提升 5–10% → 再加测 3 次；若合并中位数仍 <10%，判为无收益并回滚 |
| **无收益（回滚）** | 提升 ≤5% → 落在噪声带内，直接回滚 |
| **有害（立即回滚）** | 任一指标回退 ≥5%，或 doctor FAIL / smbd 崩溃 / 挂载失败 → 无条件回滚 |
| **冷/热分离** | 冷盘结果（等 >300 s 让 ATA_IDLE 生效）只记录，**不参与上述阈值判定**——冷盘唤醒抖动远大于 5% |

补充：每次对照都用**同一份文件的不同副本**不行——必须是**不同文件**（Mac 64 GB RAM 会缓存整个测试文件，重复读会伪造 20 GB/s）。用设备侧 `dd if=/dev/zero of=... conv=fsync` 生成，避免 Mac 写缓存；用 `netstat -i` 的 `bcmet` 行 `Opkts/Ipkts` 增量确认真实过线（512 MiB ≈ 350k 包）。设备端同时 `vmstat 1` 记录 us/sy/id 峰值。

---

## 6. 一句话回答用户"SMB3 还有提升空间吗"

> **配置层面：基本没有。** 官方工具链 v3.8.9 已把这台单核 ARM 上能调的参数调到实测最优点，签名/加密本来就没在耗 CPU；再折腾配置最多挤 0–5%，还要付出每次重启 + 可能 reset 的代价。
>
> **真正的瓶颈不是配置**：写侧 sy 68–78% 来自 HFS+ 同步写（`kern.fsync=1`）+ 单核协议栈，读侧也受同一颗 CPU 限制。要再快一个量级，只能改硬件/文件系统语义（例如换非同步写的存储、多核平台），或换传输方式（本地拷贝/打包），而这些都不属于"官方配置微调"。
>
> **唯一例外**：如果 Mac 的 `nsmb.conf` 被设了 `signing_required=yes`，去掉它可拿回约 3× 读吞吐——所以先做 T0 这个零风险诊断，再决定要不要动设备。

---

## 7. 未明确事项与假设

1. **未读取 `/tmp/tcsmb_upstream/.env`**（含设备密码），仅使用 lead 提供的四个开关值；报告不含任何凭据。
2. **当前签名状态的最终确认依赖 T0**：源码 + 吞吐反推 + 历史 statshares 三者一致指向"未签名/未加密"，但本轮未重新登录设备跑 `smbutil statshares`（任务是设计，不改设备）。
3. **冷盘（ATA_IDLE 300 s）未纳入调优判定**：若用户实际体验痛点是"首次访问慢"而非"大文件吞吐"，`TC_ATA_IDLE_SECONDS` 调大（保持磁盘常转）可能是更有效的体验改善，但这属于**行为折衷**（耗电/磨损），不是吞吐调优，建议单独立项。
4. **`TC_FRUIT_METADATA_NETATALK` 对小文件元数据场景可能影响**：本方案聚焦大文件顺序读写，未覆盖海量小文件（【实证】该场景本就病态慢，且受 16 MB tmpfs 限制，配置微调救不了）。
5. **CLI flag 与 `.env` 的一致性**：per-deploy flag 会让 doctor 产生 WARN `settings_not_applied`；这是设计内的提示而非故障。每次改动必须在执行记录里写明"用了哪个 flag"，否则下次 deploy 会静默回退。
6. **所有源码行号基于 `/tmp/tcsmb_upstream/` 当前 v3.8.9 副本**；若真机上的版本/构建与该副本不一致，需先 `./tcapsule --version` 复核再执行。
