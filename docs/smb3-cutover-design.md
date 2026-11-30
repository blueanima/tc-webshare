# SMB3 正式切换架构设计（卸载 Web + Samba 4.25 持久主共享）

| 项目 | 内容 |
| --- | --- |
| 设备 | Apple AirPort Time Capsule（J28/A1470，固件 7.9.1 / AirPortFW-79100.2） |
| 系统 | NetBSD 6.0 evbarm / earmv4，1 GHz 单核 Cortex-A9，256 MB RAM |
| 设计日期 | 2026-11-30（UTC+8） |
| 范围 | **只做架构设计 + 任务分解**，不改设备、不写部署实现代码（脚本由工程师实现） |
| 凭据 | 只读取证；本报告不含任何口令内容 |
| 关联文档 | `docs/storage-performance-research.md`、`docs/nfs-vs-samba-benchmark.md`（NFS 已被否决，本设计不涉及 NFS） |

标记约定：**【实证】**=真机命令输出/仓库源码/本地备份文件；**【推断】**=基于实证推导；**【决策】**=本设计给出的方案。

---

## 0. 一句话结论

> **配置模板放 Flash（持久），开机 hook 从 Flash 读模板 → 检测并 acp 挂载 dk2 → 渲染 smb.conf 到 tmpfs → `pkill wcifsfs` + 给 `/sbin/wcifsfs` 打 no-op guard → 用 dk2 上的 10 MB smbd 起 445；整个 hook 用独立的 `TC_SMB3` marker 挂在 boot.sh 原生 manager 之前并全程 `|| true`。必须先卸载 Web 再插 SMB3 marker（否则 Web 卸载的逐行校验会失败）。**

三大难题的解法分别是：

| 难题 | 解法 |
| --- | --- |
| **持久化**（重启后自动生效） | 配置模板 + hook 脚本落 Flash；hook 由 boot.sh marker 每次开机自动执行；运行时状态重建在 tmpfs |
| **时序**（smbd 在按需挂载的 dk2 上） | hook 先用 `acp rpc diskd.useVolume "path:s:/Volumes/dkN"` 挂载并轮询，确认就绪后再 exec smbd；dkN 编号动态解析 |
| **445 竞争**（wcifsfs 被 ACPd 拉回） | `pkill wcifsfs` 杀当前实例 + 仿照 boot.sh `tc_guard` 用 `mv` 断硬链写 no-op guard，让 ACPd 后续拉起变成空操作 |

---

## 1. 现状与风险分析

### 1.1 当前 SMB3 为什么是"临时"的

**【实证】2026-11-30 11:00 只读探测：**

| 观察 | 实证值 |
| --- | --- |
| 445 监听者 | smbd（PID 3697/8581），命令行 `/Volumes/dk2/.samba4/smbd -s /mnt/Memory/samba4/smb.conf -D`，启动于当天 09:40（手动） |
| wcifsnd / wcifsfs | 均为 **Z（僵尸）** 状态（PID 332/341），不持有 445；但 ACPd 会在开机时重新拉起 |
| smb.conf | `/mnt/Memory/samba4/smb.conf`，1051 B，位于 **tmpfs，重启即失** |
| smbd 二进制 | `/Volumes/dk2/.samba4/smbd`，**10,258,272 B（≈10 MB）**，在硬盘上 |
| 运行时状态 | `/mnt/Memory/samba4/{sbin,etc,var,private}` 中，`sbin/smbd`、`etc/smb.conf` **不存在**（未走原生 staged 路径，是手动直接从 dk2 跑的） |
| Manager | 当前无 `service manager` 进程在跑（boot.sh 末尾 `exec` 的产物未在运行态呈现，或被手动环境替代） |
| Flash 空闲 | 868 KB（`/mnt/Flash` 2.7 MB，用 1.7 MB） |
| 命令矩阵 | `pkill`/`ps`/`sed`/`cat`/`cp`/`dd`/`mkdir`/`ln`/`mv`/`fstat`/`sysctl` 有；`pgrep`/`wc`/`head`/`grep`/`mount`/`dirname` **无** |

由此得出"临时"的四个根因：

1. **配置在 tmpfs**：`/mnt/Memory/samba4/smb.conf` 重启即消失。
2. **smbd 手动启动**：无固定开机钩子，重启后不会自动拉起。
3. **445 竞争未根治**：当前 wcifsfs 是僵尸所以 smbd 能占 445；开机后 ACPd 重新拉起 wcifsfs，谁先绑 445 不确定。boot.sh 已有 `tc_guard diskd`、`tc_guard wcifsnd`，**唯独没有 `tc_guard wcifsfs`**（这是缺口）。
4. **dk2 按需挂载**：smbd 二进制在 dk2，`ATA_IDLE_SECONDS=300` 空闲会卸载；开机时 dk2 未必挂载，且 dkN 编号每次可能变（dk2/dk3）。

### 1.2 关键约束（工程师必须遵守）

| 约束 | 影响 |
| --- | --- |
| Apple 固件 `service manager` 深度耦合 | boot.sh 属 TimeCapsuleSMB；我们只在其上插**独立 marker 块**，不改任何原厂行 |
| boot.sh 在 `set -eu` 下运行 | hook 内任何失败都不能中断原生 manager 启动 → 整个调用 `\|\| true` 包裹，hook 内自行吞错 |
| Flash 仅 868 KB（卸载 Web 后约 2 MB） | 只放小文件（hook 脚本 ~5 KB + 配置模板 ~1.5 KB）；**10 MB smbd 绝不进 Flash** |
| 硬盘 dk2 按需挂载、编号可变 | hook 必须主动 mount + 轮询 + 动态解析 dkN |
| 无 `modload`/`modprobe` | 不能装内核模块；SMB3 只能走用户态 Samba（已验证可行） |
| 设备无 `grep`/`wc`/`head`/`pgrep` | 脚本只能用 POSIX shell 内建 + `sed`/`ps`/`pkill`/`dd`/`fstat` 等已确认存在的命令 |
| `/sbin/*` 在 rootfs（md0a），重启重置 | no-op guard 是**每次开机重建**的，正好由 hook 完成；无需持久化到 Flash |

### 1.3 被调研报告否决、本设计不做的项

- **NFS**：内核无 `nfssvc`（SIGSYS 实证），userspace unfs3 慢 64–120 倍，每次重启要重推二进制 → 已否决（`nfs-vs-samba-benchmark.md`）。
- **SMB3 加密 / MTU 9000 / socket options 硬编码**：CPU 单核翻倍、收益 <5%、Samba 官方不推荐 → 不做。
- **替换 Apple `wcifsnd` 二进制**：10 MB 闭源、与 ACPd/diskd/Bonjour 深耦合 → 不做；改用"no-op guard 让它拉起无效果"的软抑制。

---

## 2. 持久化架构设计（重点）

### 2.1 总体结构

```
Flash (持久)                         tmpfs /mnt/Memory (每次开机重建)      dk2/dk3 (按需挂载)
┌─────────────────────────┐          ┌──────────────────────────┐        ┌──────────────────────┐
│ /mnt/Flash/.tc_smb3/    │          │ samba4/                  │        │ .samba4/smbd (10 MB) │
│   bin/boot_hook.sh      │─copy────▶│   smb.conf (rendered)    │        │ share/smb3/ (SMB3共享)│
│   etc/smb.conf.template │─render──▶│   var/{*.tdb,pid,log}    │◀───────│ ShareRoot/ (视频等)   │
│   state/manifest        │          │   private/               │  state │                      │
│   state/boot.nonweb     │          └──────────────────────────┘        └──────────────────────┘
└─────────────────────────┘
          │ boot.sh marker (TC_SMB3) 每次开机调用
          ▼
   pkill wcifsfs → guard /sbin/wcifsfs → acp mount dk2 → 渲染 config → smbd -D → 验证 445
```

### 2.2 smb.conf 放哪里 —— 决策：模板放 Flash，渲染件放 tmpfs

**【决策】** 持久化**真相源（source of truth）**放 Flash：`/mnt/Flash/.tc_smb3/etc/smb.conf.template`（参数化、无口令，约 1.5 KB）。开机 hook 读取模板，注入当前解析出的共享路径/用户名，**渲染**到 tmpfs `/mnt/Memory/samba4/smb.conf`，再让 smbd 用 `-s` 指向渲染件。

理由与取舍：

| 方案 | 评价 |
| --- | --- |
| 整份 smb.conf 放 Flash（`/mnt/Flash/.../smb.conf`） | 可行（1 KB 放得下，Flash 只在安装时写一次，~1 KB/s 可接受），但 **dkN 编号会变**，硬编码 `path=/Volumes/dk2/...` 在 dk2 变 dk3 时会失效 |
| 整份 smb.conf 放 dk2 | 拒绝：dk2 空闲会卸载，smbd 启动时读不到配置；且用户数据盘不应混放程序配置 |
| **模板放 Flash + 开机渲染到 tmpfs（选定）** | 兼顾持久化（模板在 Flash）与动态性（共享路径开机按实际 dkN 渲染）；tmpfs 渲染件随 smbd 状态一起重建，语义一致 |

模板参数（安装/渲染时注入，无口令）：

| 占位符 | 含义 | 默认值 |
| --- | --- | --- |
| `{{SHARE_PATH}}` | 共享根目录（hook 按实际挂载卷渲染） | `<vol>/share/smb3`（vol 由挂载探测决定；原 Web docroot `share/web` 不变） |
| `{{SHARE_NAME}}` | SMB 共享名 | `share` |
| `{{NETBIOS_NAME}}` | NetBIOS 名 | `TIME CAPSULE`（避免与 Apple wcifsnd 注册冲突，见 §2.4） |
| `{{MAX_PROCS}}` | `max smbd processes` | `8`（从基准的 16 下调，缓解 16 MB tmpfs 的 TDB 打满 panic） |

模板正文从当前 `/mnt/Memory/samba4/smb.conf`（1051 B，实证）提炼，保留已验证的性能参数：`server min/max protocol = SMB3_00 / SMB3`、`server signing = off`、`server smb encrypt = off`、`smb3 directory leases = no`、`socket options = TCP_NODELAY`、`read/write raw = yes`、`aio read/write size = 0`、`guest ok = yes`、`force user = root`、`force group = wheel`。**口令不入库**：沿用 guest 免密共享（基准即如此），与 Web 的 htpasswd 完全解耦。

### 2.3 smbd 二进制在 dk2、开机未必挂载 —— 决策：先挂载再 exec，二进制不进 Flash

**【实证】** smbd = 10,258,272 B，Flash 空闲 868 KB（卸载 Web 后约 2 MB）——**无论怎么算都放不下**，排除"复制到 Flash"选项。

**【决策】** 运行时二进制就在 dk2 上原地执行（基准已验证可行：当前 smbd 正是从 `/Volumes/dk2/.samba4/smbd` 跑的）。hook 保证"exec 之前 dk2 一定挂载好"：

1. 复用 `deploy/common.sh` 的 `mount_data_volume()` 逻辑（**实证有效**：`/usr/bin/acp rpc diskd.useVolume "path:s:/Volumes/dk2"`，`path:s:` 类型前缀必须带，裸路径报 `-6742`）：对候选卷 `dk2`、`dk3` 逐个调用 `acp rpc`，轮询 `df_fs` 判断已挂载且可写（`df_fs` 与 `/Volumes` 的 fs 不同）。
2. 用 `data_volume_ready()` 确认挂载成功后，**才**渲染 smb.conf 并 exec smbd。这样规避"开机 dk2 未挂载 → smbd 读不到二进制/配置"的时序坑。
3. **dkN 编号变化**：解析出的实际卷（如 `/Volumes/dk3`）注入 `{{SHARE_PATH}}`，共享自动指向新卷，无需改 Flash 模板。
4. 为何不把 10 MB smbd stage 到 16 MB tmpfs（原生 manager 的做法）：tmpfs 已被 boot.sh RAM 目录 + TDB 状态占用，再塞 10 MB 会加剧基准发现的 `NO_MEMORY` panic（并发时 TDB 状态表被打满）。**保留 smbd 在 dk2、TDB 在 tmpfs** 是基准实测过的稳定组合。且进程 exec 后代码页已在内存，dk2 空闲卸载不会杀死运行中的 smbd；fork 的 worker 共享父进程代码页，也不需重读二进制。

### 2.4 抑制 wcifsfs 抢 445 —— 决策：pkill + no-op guard（选项 A 强化版）

三个选项的可行性分析：

| 选项 | 可行性 | 风险 |
| --- | --- | --- |
| B：smbd 绑不同端口再转发 | **不现实**：smbd 固定 `smb ports = 445`，客户端 445 端口写死；转发需额外 daemon 与端口重定向能力，设备无此设施 | 高 |
| C：改 Apple 配置让它不启 SMB | **不可控**：wcifsfs 由 ACPd（`acpd=YES`）按内部状态拉起，无公开的"禁用 SMB"开关；改固件配置=动原厂 | 高 |
| **A：开机先 kill wcifsfs 再起 smbd（选定，并强化）** | 可行：`pkill` 存在【实证】；boot.sh 已有同款 guard 模式可复用 | 低（见下） |

**【决策】** 两层保险：

1. **瞬时层**：hook 先 `pkill wcifsfs`（当前若在跑会占 445）。注意**不要 kill wcifsnd**——它只是 UDP 137/138/922 发现 helper，boot.sh 已有其 guard；基准实证真正占 445 的是 wcifsfs。
2. **持久层（关键）**：仿照 boot.sh 的 `tc_guard` 模式，给 `/sbin/wcifsfs` 打一个 **no-op guard**：
   - **【实证】** `/sbin/wcifsfs`、`/sbin/wcifsnd`、`/sbin/ACPd` 是**同一 inode（19）的 150 个硬链接**（multi-call 二进制，按 `argv[0]` 分派）。因此**绝不能**直接覆写 `/sbin/wcifsfs`（会写穿共享 inode，把 ACPd 一起改坏）。
   - boot.sh 的 `tc_guard()` 已给出正确姿势：`ln -f /sbin/ACPd "/usr/libexec/$1"` 先保留原名调用，再把 guard 脚本写到 `/sbin/.$1.$$` 并 `mv -f` 覆盖 `/sbin/$1`——`mv` 重命名会断开硬链而不写穿共享 inode。
   - 对 wcifsfs 如法炮制：写一个"记录日志后立即 `exit 0`"的 guard 到 `/sbin/wcifsfs`。这样 ACPd 开机/地址变化时每次尝试拉起 wcifsfs 都变成 no-op，445 永久归 smbd。
   - 若 `/usr/libexec/wcifsfs` 存在也一并 guard（当前【实证】不存在，但做幂等检查）。
   - guard 位于 rootfs（重启重置），所以 hook 每次开机重建——正是我们要的"开机自动生效"。

**guard 幂等与失败隔离**：guard 写入失败（如 `/sbin` 只读）不能阻断 SMB 启动——记录告警后继续；此时 `pkill` 仍能让 smbd 占住 445，只是下次 ACPd 拉起 wcifsfs 时可能冲突（需 QA 重点验证这一分支）。

### 2.5 开机 hook 机制 —— 决策：独立 TC_SMB3 marker，挂在原生 manager 之前

**【决策】** 复用 boot.sh marker 块方案，但用**独立 marker** `# >>> TC_SMB3 BEGIN >>>` / `# <<< TC_SMB3 END <<<`，与 Web 的 `TC_WEBSHARE` marker 分开。插入位置同样在 `echo 'boot: starting native manager'` **之前**（`exec` 之后的任何代码都是死代码）。

为什么用独立 marker：Web 卸载会精确移除 `TC_WEBSHARE` 块；若 SMB3 hook 共用同一 marker，会被 Web 卸载误删。独立 marker 让两个功能互不干扰、各自可独立回滚。

hook 接口契约（工程师实现细节，伪代码）：

```sh
#!/bin/sh
# /mnt/Flash/.tc_smb3/bin/boot_hook.sh —— 由 deploy/smb3_boot_hook.sh 安装
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
set -u                       # 不用 -e：任何失败都不能拖垮 boot.sh
. "$(dirname_self)/smb3_paths.sh"  # 设备无 dirname → 用 ${0%/*} 自算目录

TEMPLATE=/mnt/Flash/.tc_smb3/etc/smb.conf.template
RENDERED=/mnt/Memory/samba4/smb.conf
STATE=/mnt/Memory/samba4/var
PIDFILE=$STATE/smbd.pid

# 0) 幂等：445 已被我们的 smbd 占用就直接返回
if smbd_owns_445 "$PIDFILE"; then exit 0; fi

# 1) 抑制 wcifsfs（失败仅告警，不 exit）
pkill_wcifsfs || warn "pkill wcifsfs failed"
install_wcifsfs_guard || warn "wcifsfs guard failed"   # mv 断硬链，幂等

# 2) 挂载 dk2/dk3（acp + 轮询，复用 mount_data_volume 逻辑）
VOL=$(mount_data_volume) || exit 1

# 3) 建 tmpfs 运行时目录
mkdir -p "$STATE" "$STATE/private" || exit 1

# 3b) 重建 smbd 编译期默认路径（物理重启实测发现；失败仅忽略）
#     /root/tc-netbsd7/var/{log,run/ncalrpc,locks,cache,lib,spool}、/root/tc-netbsd7/etc
for sm3_d in log run/ncalrpc locks cache lib spool; do
    mkdir -p "/root/tc-netbsd7/var/${sm3_d}" 2>/dev/null || true
done
mkdir -p /root/tc-netbsd7/etc 2>/dev/null || true

# 4) 渲染配置（模板 → tmpfs，注入 SHARE_PATH=$VOL/share/smb3 等）
render_smb_conf "$TEMPLATE" "$RENDERED" "$VOL" || exit 1

# 5) 启动 dk2 上的 smbd（不在 Flash、不 stage 到 tmpfs）
"$VOL/.samba4/smbd" -s "$RENDERED" -D || exit 1

# 6) 验证 445 在 10 秒内 LISTEN（port_listening 用 netstat 逐行扫，无 grep）
i=0; while [ "$i" -lt 10 ]; do
    port_listening 445 && exit 0
    i=$((i + 1)); sleep 1
done
exit 1
```

关键性质：

- **幂等**：445 已由己方 smbd 占用则直接 `exit 0`；guard 安装可重复执行（先检查 guard 内容再写）。
- **失败不影响 Samba/hook 链**：hook 自身 `set -u` 不用 `-e`；boot.sh 侧调用包在 `{ ...; } || true` 里。
- **能等 dk2**：`mount_data_volume` 最多轮询 `MOUNT_RETRIES`（默认 15）秒。
- **能抑制 wcifsfs**：`pkill` + no-op guard 双层。
- **能拉起 smbd**：从解析出的卷原地 exec。
- **能重建 smbd 编译期路径**【实证，物理重启发现】：Samba 4.25 的 smbd 内置 `/root/tc-netbsd7/var/...` 默认路径（含 `run/ncalrpc` 管道目录），而设备 `/` 每次开机从固件重置，这些目录不存在会让 smbd 报 `Failed to create pipe directory ... No such file or directory` 并退出，445 不开。基准测试当时是手工建目录才跑通，原设计漏了这一步；hook 每次开机用 `mkdir -p ... || true` 重建。失败仅忽略（smb.conf 已把 TDB/日志重定向到 tmpfs），不阻断 hook 链。

boot.sh 中插入的块（由 `install_smb3.sh` 写入，参考 Web 块的 `insert_marker_block` 逻辑）：

```sh
# >>> TC_SMB3 BEGIN >>>
# tc-webshare-smb3: persistent SMB3 share; managed block, do not edit by hand.
# Must stay BEFORE "boot: starting native manager" / the final exec.
{
if [ -x /mnt/Flash/.tc_smb3/bin/boot_hook.sh ]; then
    /mnt/Flash/.tc_smb3/bin/boot_hook.sh >/dev/null 2>&1 || true
fi
} || true
# <<< TC_SMB3 END <<<
```

> 与 manager 的相处：`tcapsulesmb.conf` 当前 `ANY_PROTOCOL=0`，原生 manager **不会**自己起 smbd（基准实证：最初 smbd 未运行、SMB 由 wcifsfs 提供）。所以 hook 在 `exec service manager` 之前起 smbd，与 manager 无冲突。工程师**不得**修改 `tcapsulesmb.conf`/`service`/`diskd` guard——那会破坏 baseline 回滚。

### 2.6 卸载 Web 与启用 SMB3 的先后 —— 决策：先卸载 Web，再部署 SMB3 hook

**【决策】顺序固定：① 卸载 Web → ② 部署 SMB3 hook。**

**硬性技术理由**（不是偏好）：`deploy/uninstall.sh` 在改 boot.sh 前后会做逐行校验——把"去掉 marker 的 boot.sh"与安装时快照 `state/boot.nonweb` 用 `text_files_equal` 比对（源码第 149–156 行），不一致就 `die`。若先插 SMB3 marker 再卸载 Web，Web 卸载生成的"非 Web 行"会**包含 SMB3 marker 行**，与旧快照不符 → 卸载失败。因此必须在插入 SMB3 marker **之前**完成 Web 卸载。

附加理由：

- Web 卸载释放约 1180 KB Flash（868 KB → 约 2 MB），写 SMB3 的模板/hook 前空间更宽裕。
- 卸载脚本停 8080、删 managed 树，与 SMB3 的 445 完全不冲突（端口、进程、文件树三分离）。
- 回滚天然分层：先卸 SMB3（还原 SMB1）不影响已卸载的 Web；反之亦然。

**顺序清单**：

1. 备份现状（`boot.sh`、`tcapsulesmb.conf`、`service` 已在 `/mnt/Memory/tc_backup/`【实证】，另建议本机留存）。
2. 执行 `deploy/uninstall.sh` → 验证 8080 关闭、TC_WEBSHARE marker = 0、139/445 仍在。
3. 执行 `deploy/install_smb3.sh` → 写 SMB3 managed 树 + 插 TC_SMB3 marker + 起 smbd。
4. 验证 445 由 smbd 持有、SMB 3.1.1 协商成功。
5. **重启设备**做持久化验收（唯一证明，见 §5）。

---

## 3. 卸载 Web 的确切步骤与数据处置

### 3.1 `deploy/uninstall.sh` 实际行为（源码级确认，第 50–220 行）

1. **Preflight**：路径守卫、恢复安装时记录的 `TC_SHARE_DIR`、解析 `SHARE_DIR`、确认 boot.sh 存在、统计 Web marker 数；managed 树与 marker 都不存在则打印 `already clean` 退出。
2. **快照**：把 boot.sh 去掉 Web marker 后的"非 Web 行"写到 RAM tmpfs scratch。
3. **停服务**：读 pidfile，用 `ps -p <pid> -o args=` 校验命令行含 `${BIN_DIR}/httpd` 才 kill，最多等 10 秒；校验不通过不杀。
4. **硬闸门**：8080 仍在监听 → `exit 1`，**不删任何文件**。
5. **改 boot.sh**：Web marker 数必须恰好为 2 → `chmod u+w`/`cp`/`chmod u-w` → 与快照逐行比对，不一致即失败。
6. **清理**：删 docroot 的 `.htpasswd` 链接与 `.tc-webshare-index.html`；**默认只删 managed 子目录**（`bin etc state cgi-bin`）；`--purge-data` 才删 `SHARE_DIR`。
7. **验证**：8080 关闭、boot.sh Web marker=0、139/445 仍监听（否则仅 warn）。

### 3.2 会删什么 / 保留什么

| 类别 | 路径 | 处理 |
| --- | --- | --- |
| 删除 | `/mnt/Flash/.tc_webshare/{bin,etc,state,cgi-bin}` | managed 树，卸载删除 |
| 删除 | boot.sh 中 `TC_WEBSHARE` marker 块（2 行 + 内容） | 逐行校验后精确移除 |
| 删除 | `<SHARE_DIR>/.htpasswd` 链接、`.tc-webshare-index.html` | 程序文件，精确删除 |
| 释放 | Flash 约 1180 KB；8080 关闭；bozohttpd（RSS 552 KB）退出 | — |
| **保留（默认）** | `<SHARE_DIR>` 下用户数据：`testfile.txt`、`testfile2.txt`、`说明书类/MikroTik-RouterOS-Guide.md`、`说明书类/securityonion-docs3.4.pdf`（15.45 MB） | **卸载默认保留** |
| 保留 | `/Volumes/dk2/ShareRoot/需要学习的视频/` 等 ~840 MB 用户目录（在 docroot 外） | 完全不触碰 |
| 保留 | `/mnt/Flash/service`、`tcapsulesmb.conf`、`.samba4/`、`/etc/cifs/`、AFP/diskd | 脚本从不读写 |
| 不清理 | `/mnt/Memory/.tc_stage/`、`.tc_webshare_scratch` | tmpfs，重启自清，无需处理 |

**【决策】用户数据处置**：用户已明确"磁盘可清 0"，但卸载脚本**默认保留** `testfile*.txt`、`说明书类/`（含 15 MB PDF）。两种做法：

- **推荐（零风险）**：保留这些数据，它们位于 `<vol>/share/web`（原 Web docroot，卸载默认保留）。SMB3 共享根现为 `<vol>/share/smb3`，与 Web docroot 分离；若希望这些文件在 SMB3 中可见，需自行复制/移动。保留数据既尊重"可清 0"（允许清）也避免误删。
- 若确需物理清空：在 SMB3 上线后从 SMB 客户端删除，或卸载时加 `--purge-data`（**注意**：该选项会删整个 `SHARE_DIR`，不可恢复）。**本设计不默认 purge**。

### 3.3 卸载后验证清单

- [ ] `netstat -an` 中 8080 不再 LISTEN；HTTP GET 127.0.0.1:8080 连接被拒
- [ ] `ps` 无 `/mnt/Flash/.tc_webshare/bin/httpd` 进程
- [ ] `boot.sh` 中 `TC_WEBSHARE` marker 计数 = 0，其余行与 `boot.nonweb` 快照一致（脚本已自校验）
- [ ] 139/445 仍 LISTEN（Web 卸载不改变 SMB 状态）
- [ ] `/mnt/Flash` 空闲约 2 MB
- [ ] `<vol>/share/web` 下 `testfile*.txt`、`说明书类/` 仍在（若选择保留）

---

## 4. 任务分解（给工程师的有序任务列表）

> 依赖顺序：T01 → T02 → T03 → {T04, T05}。所有脚本必须遵守设备命令矩阵（无 `grep`/`wc`/`head`/`dirname`/`pgrep`），首行 `PATH=/bin:/sbin:/usr/bin:/usr/sbin`，`sh -n` 通过。

### T01 — SMB3 基础设施与共享 helper（P0）

- **涉及文件**：`deploy/smb3_common.sh`（helper 库）、`deploy/smb3_paths.sh.in`（路径常量模板）、`deploy/smb.conf.template`（参数化配置模板，无口令）
- **做什么**：
  - `smb3_common.sh`：从 `deploy/common.sh` 移植 `guard_path`/`df_fs`/`mount_data_volume`/`data_volume_ready`/`port_listening`/`nonweb_file`/`text_files_equal`/`marker_count`/`insert_marker_block`/`say`/`die`/`warn`；新增 `pkill_wcifsfs`、`install_wcifsfs_guard`（**必须用 `mv` 断硬链，禁止直接覆写 `/sbin/wcifsfs`**）、`smbd_owns_445`（pidfile + `ps -p -o args=` 校验）、`render_smb_conf`（`sed` 替换占位符）。
  - `smb.conf.template`：按 §2.2 参数化，保留基准已验证参数，`max smbd processes = {{MAX_PROCS}}`，共享路径 `{{SHARE_PATH}}`。
- **验收标准**：`sh -n` 全过；样本渲染出的 smb.conf 不含 `{{` 占位符、不含任何口令字段；`install_wcifsfs_guard` 在 rehearsal（`/tmp` + `TC_ALLOW_REHEARSAL=1`）下不写穿源 inode。

### T02 — 开机 hook 与安装/卸载主脚本（P0，依赖 T01）

- **涉及文件**：`deploy/smb3_boot_hook.sh`（安装到设备 `bin/boot_hook.sh`）、`deploy/install_smb3.sh`、`deploy/uninstall_smb3.sh`
- **做什么**：
  - `sm3_boot_hook.sh`：按 §2.5 伪代码实现（幂等 → pkill+guard → mount dk2 → 渲染 config → exec smbd → 验证 445）。
  - `install_smb3.sh`：路径守卫；**前置检查 Web 已卸载**（TC_WEBSHARE marker=0，否则拒绝，理由见 §2.6）；Flash 空间闸门（≥ 可用 32 KB）；写 `/mnt/Flash/.tc_smb3/{bin,etc,state}`；安装 hook/helper/模板；用独立 `TC_SMB3` marker 在 `starting native manager` 前插块；boot.sh 非 SMB3 行逐行校验（快照到 `state/boot.nonweb`）；渲染并起 smbd；验证 445。
  - `uninstall_smb3.sh`：`pkill smbd`（校验 pidfile 归属）；移除 TC_SMB3 marker 块（计数必须=2）；逐行与快照比对；删 managed 树；删 `/sbin/wcifsfs` guard 使下次开机恢复原生（或提示 reboot）；验证 445 回到 wcifsfs、139/445 可用。
- **验收标准**：rehearsal 下 install/uninstall 反复执行，boot.sh 非 marker 行字节不变；marker 计数精确；uninstall 后无残留 `TC_SMB3` 行；所有"停进程"都有 `ps -o args=` 归属校验，绝不盲 kill。

### T03 — 文档更新（P1，依赖 T02）

- **涉及文件**：`README.md`、`CHANGELOG.md`、`docs/device-layout.md`
- **做什么**：README 增补"SMB3 为默认共享、Web 已卸载、如何回滚到原生 SMB1"章节（中英双语）；CHANGELOG 新增 v2.0.0 条目；`device-layout.md` ownership 表加入 `/mnt/Flash/.tc_smb3/` 与 `TC_SMB3` marker，明确"不动 tcapsulesmb.conf/service/diskd guard"。
- **验收标准**：文档中不再宣称"Web 是默认共享"；回滚步骤可执行且与 §5 一致；无明文口令。

### T04 — QA 验证清单与回滚脚本（P1，依赖 T02）

- **涉及文件**：`docs/smb3-qa-checklist.md`、`deploy/rollback_to_smb1.sh`、`tests/smb3_boot_hook_test.sh`
- **做什么**：把 §5 验收测试写成 checklist（含强制重启测试）；`rollback_to_smb1.sh` 串联"卸载 SMB3 → 复核 marker=0 → 提示 reboot → 验证 SMB1 恢复"；host 侧 shell 测试（用假 `/mnt` 路径 rehearsal）覆盖 hook 幂等、guard 断链、marker 计数、配置渲染。
- **验收标准**：checklist 每项有明确命令与期望值；rollback 脚本在 rehearsal 下可重复执行；单测全过。

### T05 — 真机灰度与持久化验收（P0，依赖 T02、T04）

- **涉及文件**：（不新增代码文件；产出验证记录到 `docs/` 或工单）
- **做什么**：按 §2.6 顺序在真机执行；执行**物理重启**；按 §5 全项验收；吞吐与上次基准（读 38.3 / 写 26.8 MB/s）比对。
- **验收标准**：§5 全部通过，尤其"重启后 SMB3 自动生效"与"wcifsfs 不再抢 445"两项；任一失败回到 §5.4 回滚路径。

### 4.1 任务依赖图

```mermaid
graph LR
    T01[T01 基础设施与helper] --> T02[T02 hook+安装/卸载脚本]
    T02 --> T03[T03 文档更新]
    T02 --> T04[T04 QA清单+回滚脚本]
    T02 --> T05[T05 真机灰度+重启验收]
    T04 --> T05
```

---

## 5. 验证方案（给 QA）

### 5.1 验收测试矩阵

| # | 测试项 | 方法 / 命令 | 期望 |
| --- | --- | --- | --- |
| V1 | Web 已卸载 | `netstat -an` 查 8080；HTTP GET :8080 | 无 8080 LISTEN，连接被拒 |
| V2 | Web marker 清空 | boot.sh 中 `TC_WEBSHARE` 计数 | = 0，其余行与快照一致 |
| V3 | SMB3 marker 就位 | boot.sh 中 `TC_SMB3` 计数与位置 | = 2，位于 `starting native manager` 之前，`\|\| true` 包裹 |
| V4 | 445 由 smbd 持有 | `fstat` / `netstat -an` + `ps -p <pid> -o args=` | 445 owner 是 `.samba4/smbd`，非 wcifsfs |
| V5 | SMB 3.x 协商 | Mac 端 `smbutil view //<ip>/share`、`smbutil statshares -a` | `SMB_VERSION = SMB_3.1.1`（或 3.0.x） |
| V6 | 共享可写 + 数据可见 | Mac `mount_smbfs` 后列出/读写 `<vol>/share/smb3` | 共享根可写、新建文件成功（`testfile*.txt`、`说明书类/` 位于旧 Web docroot `share/web`，如需可见须复制） |
| V7 | **重启后自动生效** | 物理断电/重启，等待 >60 s，重复 V4/V5/V6 | **无需任何手动命令**，smbd 自动起、445 归属正确、SMB3 协商成功 |
| V8 | wcifsfs 不再抢 445 | 重启后 `ps` 查 wcifsfs 与 `/sbin/wcifsfs` guard 内容 | wcifsfs 要么不存在、要么是 guard 的僵尸；445 始终 smbd |
| V9 | 吞吐基线 | Mac 端新 512 MiB 文件 `dd bs=1m` 读/写（3 次取中位，wire 包计数校验） | 读 ~38 MB/s、写 ~27 MB/s 量级（±20%） |
| V10 | Web 资源释放 | `df -k /mnt/Flash`；`ps` 查 bozohttpd | Flash 空闲约 2 MB；无 httpd 进程 |
| V11 | 回滚可执行 | 执行 `rollback_to_smb1.sh` → reboot → 验证 | TC_SMB3 marker=0、smbd 停、wcifsfs 恢复原生占 445、SMB1 共享可用 |
| V12 | 失败隔离 | 人为让 guard 写入失败（rehearsal） | hook 仍继续启动 smbd，boot.sh 原生 manager 正常起来 |

### 5.2 重启测试是强制项

> **持久化的唯一证明是物理重启。** V7/V8 不可省略、不可用"手动执行 boot_hook.sh"替代（那是 Web 项目当初的验证方式，只证明 hook 逻辑对、不证明开机自动生效）。必须重启后**不执行任何命令**就看到 SMB3 主共享在线。

### 5.3 吞吐测量注意（与基准一致）

- Mac 有 64 GB RAM 会缓存整个文件 → 每次用**全新未读文件** + 每次 umount/remount + 设备端 `netstat -i` 的 `bcmet` 行 `Opkts/Ipkts` 增量校验真实过线字节。
- 每项 3 次取中位数；写用 `conv=fsync`。
- 读 ≥80 MB/s 达标线不适用于本机（基准实测 SMB3 就是 38 MB/s，受单核 CPU 限制），判定阈值改为"与基准 ±20%"。

### 5.4 回滚路径（失败时）

1. 在设备上执行 `deploy/uninstall_smb3.sh`（或 `rollback_to_smb1.sh`）：停 smbd、移除 TC_SMB3 marker（逐行校验）、删 managed 树、移除 wcifsfs guard。
2. 重启 → rootfs 重置 + 无 hook → ACPd 原生拉起 wcifsfs/wcifsnd → 恢复原厂 SMB1 共享。
3. 若需连 Web 一起恢复：`/mnt/Memory/tc_backup/` 有原始 `boot.sh`/`service`/`tcapsulesmb.conf`/`rc.conf`（**注意该目录是 tmpfs，重启即失**，长期留存以本机 `/tmp/tc_backup` 为准）；重跑 Web `install.sh` 即可。
4. 回滚后复核：445 由 wcifsfs 持有、139/445 LISTEN、无 TC_SMB3/TC_WEBSHARE marker、Flash/数据完整。

---

## 6. 类图（模块与接口）

```mermaid
classDiagram
    class BootHook {
        -template : String
        -rendered : String
        -pidfile : String
        +idempotent_check() bool
        +suppress_wcifsfs() void
        +mount_data_volume() String
        +render_smb_conf(vol) bool
        +start_smbd(vol) bool
        +verify_445() bool
    }
    class Smb3Common {
        +mount_data_volume() String
        +data_volume_ready(vol) bool
        +port_listening(port) bool
        +pkill_wcifsfs() bool
        +install_wcifsfs_guard() bool
        +smbd_owns_445(pidfile) bool
        +render_smb_conf(tpl, out, vol) bool
        +marker_count(file) int
        +insert_marker_block(boot, block, out) void
        +nonweb_file(boot, out) void
        +text_files_equal(a, b) bool
    }
    class SmbConfTemplate {
        +SHARE_PATH : String
        +SHARE_NAME : String
        +NETBIOS_NAME : String
        +MAX_PROCS : int
        +render() String
    }
    class InstallSmb3 {
        +preflight() void
        +check_web_uninstalled() bool
        +write_managed_tree() void
        +insert_marker() void
        +verify_boot_nonweb() void
        +start_and_verify() void
    }
    class UninstallSmb3 {
        +stop_smbd() void
        +remove_marker() void
        +verify_boot_nonweb() void
        +remove_managed_tree() void
        +restore_native_smb() void
    }
    class BootSh {
        +tc_guard_diskd() void
        +tc_guard_wcifsnd() void
        +TC_SMB3_marker_block() void
        +exec_service_manager() void
    }
    class Smbd {
        -binary : "/Volumes/dkN/.samba4/smbd"
        -config : "/mnt/Memory/samba4/smb.conf"
        +daemonize() void
        +serve_445() void
    }
    BootHook --> Smb3Common : uses
    BootHook --> SmbConfTemplate : renders
    BootHook --> Smbd : starts
    InstallSmb3 --> Smb3Common : uses
    InstallSmb3 --> BootSh : inserts marker
    UninstallSmb3 --> Smb3Common : uses
    UninstallSmb3 --> BootSh : removes marker
    BootSh ..> BootHook : invokes at boot
```

---

## 7. 调用流程（时序图）

```mermaid
sequenceDiagram
    autonumber
    participant P as 开机流程
    participant B as /mnt/Flash/boot.sh
    participant H as boot_hook.sh (TC_SMB3)
    participant C as smb3_common.sh
    participant A as acp / diskd
    participant S as smbd (dk2)
    participant M as service manager

    P->>B: 执行 boot.sh (set -eu)
    B->>B: 建 RAM 目录、tc_guard(diskd/wcifsnd)
    B->>H: 调用 TC_SMB3 marker 块 (|| true)
    H->>H: idempotent_check(445)? 是→exit 0
    H->>C: pkill_wcifsfs()
    H->>C: install_wcifsfs_guard() (mv 断硬链)
    H->>C: mount_data_volume()
    C->>A: acp rpc diskd.useVolume "path:s:/Volumes/dk2"
    A-->>C: dk2 挂载完成 (轮询 df)
    C-->>H: VOL=/Volumes/dk2
    H->>C: render_smb_conf(template, tmpfs, VOL)
    H->>S: exec VOL/.samba4/smbd -s rendered -D
    S->>S: 绑定 445，写 pid/TDB 到 tmpfs
    H->>H: verify_445() (port_listening)
    H-->>B: exit 0 (或失败被 || true 吞掉)
    B->>M: exec /mnt/Flash/service manager
    Note over M: ANY_PROTOCOL=0 → 不起自己的 smbd；<br/>ACPd 拉起 wcifsfs 时命中 no-op guard，445 保持 smbd
```

---

## 8. 未明确事项与假设

1. **【推断】ACPd 通过 `/sbin/wcifsfs` 拉起文件服务**：boot.sh 注释证实 ACPd 拉起 `/sbin/wcifsnd`（UDP 发现），wcifsfs 为同族 multi-call 调用；guard `/sbin/wcifsfs` 应覆盖主路径。若真机发现 ACPd 走 `/usr/libexec/wcifsfs`，T01 需补 guard 该路径（已列入幂等检查）。
2. **【推断】`ANY_PROTOCOL=0` 时 manager 不启 smbd**：基于"最初 smbd 未运行、基准需手动起"的实证。若重启后 manager 自行起第二个 smbd 造成冲突，T05 需检查 `ps` 并在 hook 中加"若 manager 已起 smbd 则让位"分支。
3. **【假设】共享名 `share`、NetBIOS 名避开 Apple 注册**：模板参数化，QA 可按客户端习惯调整；NetBIOS 名冲突只影响发现，不影响 445 直连。
4. **【局限】本轮未做物理重启**：持久化设计基于 boot.sh marker 机制（Web 项目同款，已证实在开机执行），最终以 T05 重启测试为准。
5. **【局限】tmpfs TDB panic（并发/海量小文件）**：从 16 下调 `max smbd processes` 缓解但未根治；单用户大文件场景不受影响；QA 若复现 panic 记录为已知限制，不在本次范围。

---

## 9. 共享约定（工程师必读）

- **所有 deploy 脚本**首行 `set -eu`（安装/卸载）或 `set -u`（hook，刻意不用 `-e`）+ `PATH=/bin:/sbin:/usr/bin:/usr/sbin`。
- **进程操作前必须校验归属**：`ps -p <pid> -o args=` 含预期路径才 kill；禁止 `pkill smbd` 之外的盲杀（smbd 可按名杀，因为只有我们的实例）。
- **boot.sh 改写**：`chmod u+w` → `cp` → `chmod u-w`；marker 计数必须精确；非 marker 行与快照 `text_files_equal` 逐行比对；scratch 放 `/mnt/Memory`。
- **不碰原厂资产**：`tcapsulesmb.conf`、`/mnt/Flash/service`、`/etc/cifs/*`、`diskd`/`wcifsnd` guard 一律不改。
- **口令**：SMB 共享沿用 guest 免密；不写入任何口令；与 Web htpasswd 无关联。
- **回滚分层**：SMB3 与 Web 各有独立 marker，可各自独立卸载；顺序恒为"先 Web 后 SMB3"。
- **无明文密码**：所有脚本/文档不含任何口令内容。

---

## 附录 A：开机时序 Bug 修复（diskd 未就绪导致 dkN 挂载失败）

> 本附录针对真机改造中暴露的新问题，是对 §2.5 的修订。§2.5 的 marker 位置与 `|| true` 隔离策略**不变**，但 hook 的**触发方式**与**步骤顺序**必须改变。

### A.1 现象与根因（实证）

- Web 卸载、SMB3 安装均成功（marker=2、guard/配置正确）；**两次物理重启后 SMB3 均未自动起**：445 不开、无 smbd、配置未渲染、编译期路径未建、`/sbin/wcifsfs` 还原为原始二进制。
- 系统稳定后**手动跑 hook 成功**（445 立即开、配置正确）。
- 根因链（【实证】+【推断】）：

```
boot.sh (set -eu)
  ├─ tc_guard diskd / tc_guard wcifsnd          # 拦截 ACPd 原生 daemon
  ├─ seed_profile.sh
  ├─ TC_SMB3 marker → boot_hook.sh 【同步】      # 此刻 diskd 尚未运行
  │    └─ mount_data_volume → acp rpc diskd.useVolume → 失败
  │       └─ MOUNT_RETRIES×1s 全失败 → exit 1    # 步骤 3/3b/4/5 全未执行
  └─ echo 'boot: starting native manager'
       exec /mnt/Flash/service manager           # ★ diskd 是这里才启动的
```

- **关键事实**：`acp rpc diskd.useVolume` 依赖 diskd 的 RPC 名字，而 **diskd 由后面的 `service manager` 启动**（boot.sh 注释：manager 在 lo0 跑自己的 diskd，`tc_guard diskd` 只放行 `-i lo0`）。开机跑 hook 时 diskd 不存在，acp 调用必然失败；manager 起来后 dk2 会在数秒内自动挂上，故手动执行成功。
- `wcifsfs` guard 还原：rootfs（md0a）每次开机重置，`/sbin/wcifsfs` 恢复为与 `/sbin/ACPd` 同 inode（实证 inode 19）的原始 multi-call 二进制。原 hook 在**步骤 1（挂载之前）**装 guard，随后 manager 启动过程中会重新拉起/链接原生 daemon，把 guard 覆盖掉。

### A.2 候选方案评估

| 方案 | 结论 | 理由 |
| --- | --- | --- |
| **2：hook 内延长轮询（同步，60s）** | ❌ 拒绝 | **死锁，不是"阻塞 60s"**：hook 等在 `exec service manager` 之前，而 diskd 只能由 manager 启动；hook 不退 → manager 不启 → diskd 永不出现 → 等多久都失败。同步位置下轮询时长无意义（老代码已有 15×1s，实证无效）。 |
| **3：把 hook 挪到 `exec manager` 之后** | ❌ 拒绝 | `exec` 之后的shell代码是死代码，不会执行。改成 `service manager &` + hook + `wait` 会把原生 manager 从前台 exec 改成后台，改变 PID/信号处理语义；更严重的是**改写了非 marker 行**，会让 install/uninstall 的 `text_files_equal`（与 `boot.nonweb` 快照逐行比对）失败，回滚保证被破坏。 |
| **4：复用 Web 机制** | ⚠️ 只取"原则"不可照搬 | Web 的 `deploy/boot_hook.sh` 同样在 manager 之前同步调用 `mount_data_volume`，但它 `\|\| true` 后由 `resolve_share_dir()` **降级**到 Flash `data/` 或 tmpfs 仍能起 HTTP。SMB3 **无法降级**（10 MB smbd 在 dk2，Flash 放不下），所以必须"延后等待"而非"降级"。这也解释了为何 Web 从没在物理重启上暴露此问题。 |
| **1：后台延迟 hook（异步）** | ✅ **选定** | 见 A.3。后台 subshell 在 `exec` 后**仍然存活**（exec 只替换当前进程镜像，不杀已 fork 的子进程），因此可以在 manager 起来、dk2 挂上之后再执行真正的挂载与启动逻辑；且**不阻塞 boot**。 |

### A.3 推荐方案：后台异步 hook + 有界内部等待 + 后置 guard

核心思想：**把"等 diskd/dk2"从 boot.sh 的同步关键路径移到后台**，用 hook 内部的有界轮询吸收时序抖动；固定 `sleep N` 不作为正确性依赖。

#### A.3.1 marker 块（`install_smb3.sh` 第 151–161 行生成的块）

```sh
# >>> TC_SMB3 BEGIN >>>
# tc-webshare-smb3: persistent SMB3 share; managed block, do not edit by hand.
# Must stay BEFORE "boot: starting native manager" / the final exec.
# diskd (needed by acp diskd.useVolume) is started by the LATER
# `service manager`, so the hook MUST run in the background: a synchronous
# call here deadlocks. boot.sh runs under set -eu; whole block is || true.
{
if [ -x /mnt/Flash/.tc_smb3/bin/boot_hook.sh ]; then
    SM3_LOG=/mnt/Memory/tc_smb3_hook.log
    [ -d /mnt/Memory ] || SM3_LOG=/dev/null
    nohup /bin/sh /mnt/Flash/.tc_smb3/bin/boot_hook.sh >>"${SM3_LOG}" 2>&1 &
fi
} || true
# <<< TC_SMB3 END <<<
```

- `nohup`（设备有 `/usr/bin/nohup`【实证】）防止控制终端/HUP 影响；日志写 tmpfs `/mnt/Memory/tc_smb3_hook.log`，供 QA 取证（该目录在 marker 执行前已由 boot.sh 建好）。
- `&` 使 marker 立即返回，`exec service manager` 不被延迟；整个块仍 `|| true`，`set -eu` 不受影响。
- **关于"sleep N 几秒合适"**：不需要固定 sleep；正确性由 A.3.2 的有界轮询保证。若工程师想减少启动瞬间的 acp 噪音，可加 `sleep 2` 前缀，但它**只是优化，不是机制**。
- **关于"后台进程会不会被 exec 打断"**：不会。`exec` 用 manager 替换 boot.sh 的进程镜像，PID 不变；已 fork 的后台 subshell 是独立进程，成为 manager 的子进程继续运行，exec 不向其发信号。唯一副作用是它退出后若 manager 不 `waitpid` 会留下一个 `(sh)` 僵尸——与现存的 wcifsnd/wcifsfs 僵尸同类，无害；如 QA 介意可用 `( ( hook ) & ) &` 双 fork 交给 PID 1 回收。

#### A.3.2 hook 步骤重排（`deploy/smb3_boot_hook.sh`）

关键改动：**guard 从"步骤 1"后移到"volume ready 之后、启动 smbd 之前"**（否则会被 manager 覆盖），并给挂载加有界等待。

```sh
set -u; PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
. "${SCRIPT_DIR}/smb3_paths.sh"; . "${SCRIPT_DIR}/smb3_common.sh"
sm3_log() { printf '%s %s\n' "$(date -u '+%H:%M:%S' 2>/dev/null)" "$*"; }

# 0) 幂等：自己的 smbd 已占 445 则退出（防止 marker+手动双重启动）
if smbd_owns_445 "${PIDFILE}"; then sm3_log "already serving; exit"; exit 0; fi

# 1) 有界等待 dkN（后台执行，等待不会阻塞 boot）
#    缩短内层重试，由外层循环控制总时长（约 30×2s ≈ 60s）
MOUNT_RETRIES=1
VOL=''; i=0
while [ "${i}" -lt 30 ]; do
    if VOL=$(mount_data_volume 2>/dev/null) && [ -n "${VOL}" ]; then break; fi
    i=$((i + 1)); sleep 2
done
[ -n "${VOL}" ] || { sm3_log "FATAL: dkN not mounted after ~60s"; exit 1; }
sm3_log "volume ready: ${VOL}"

# 2) 运行时目录（保留 cd7f16d 的编译期路径重建）
mkdir -p "${RUNTIME_DIR}" "${RUNTIME_STATE}" "${RUNTIME_DIR}/private" || exit 1
for d in log run/ncalrpc locks cache lib spool; do
    mkdir -p "/root/tc-netbsd7/var/${d}" 2>/dev/null || true
done
mkdir -p /root/tc-netbsd7/etc 2>/dev/null || true

# 3) 渲染配置
render_smb_conf "${TEMPLATE}" "${RENDERED}" "${VOL}" || exit 1

# 4) ★后置抑制 wcifsfs：manager 已启动，guard 不会再被覆盖
pkill_wcifsfs || sm3_log "WARN pkill wcifsfs failed"
install_wcifsfs_guard || sm3_log "WARN guard install failed"

# 5) 启动 dk2 上的 smbd；若 wcifsfs 在竞态窗口抢了 445，重试一次
SMBD_BIN="${VOL}/.samba4/smbd"
[ -x "${SMBD_BIN}" ] || { sm3_log "FATAL smbd missing"; exit 1; }
"${SMBD_BIN}" -s "${RENDERED}" -D >/dev/null 2>&1 || {
    sm3_log "WARN smbd start failed; retry after re-killing wcifsfs"
    pkill_wcifsfs || true
    "${SMBD_BIN}" -s "${RENDERED}" -D >/dev/null 2>&1 || { sm3_log "FATAL smbd retry failed"; exit 1; }
}

# 6) 验证：必须是"自己的 smbd 持有 445"，不只是"445 在监听"
i=0
while [ "${i}" -lt 15 ]; do
    if smbd_owns_445 "${PIDFILE}"; then sm3_log "OK 445 owned by smbd"; exit 0; fi
    i=$((i + 1)); sleep 1
done
sm3_log "FATAL 445 not owned by smbd"; exit 1
```

- 步骤 6 从 `port_listening 445` 升级为 `smbd_owns_445`（已实现：pidfile + `ps -o args=` 含 smbd + 445 LISTEN）——避免"wcifsfs 占 445 却误判成功"。
- 步骤 4 后移是本次修复的第二个关键点：**guard 必须在 manager 完成原生 daemon 初始化之后安装**。
- 失败兜底：等待 60s 仍无 dk2、或 smbd 两次失败 → 写 FATAL 日志并退出；**不影响 boot.sh 与原厂 manager**，设备仍可用原生 SMB1，只是 SMB3 未起，QA 依日志定位。

### A.4 是否需要改 `install_smb3.sh`

**需要，且有两处：**

1. **生成块内容**：第 151–161 行的 `printf` 块改成 A.3.1 的后台版本（marker 起止字符串、`insert_marker_block`、marker 计数、`nonweb_file`/`text_files_equal` 逐行比对逻辑**全部不变**；块仍在 `starting native manager` 之前）。manifest（第 183–193 行）可增记 `boot_mode=async`、`sm3_log=/mnt/Memory/tc_smb3_hook.log`。
2. **已装机设备的 marker 刷新（重要）**：`install_smb3.sh` 在 `UPDATE_MODE=1` 时**跳过** marker 重写（第 169–171 行 `boot.sh untouched`），所以**单纯重跑安装不会替换旧的同步 marker**。必须二选一：
   - **推荐**：新增 `--refresh-marker` 模式——用 `nonweb_file` 取出现有非 marker 行、插入新块、逐行比对后写回（复用既有 helper，不删 managed 树、不丢数据）；QA 在真机上执行它即可完成修复。
   - 或：先 `uninstall_smb3.sh` 再 `install_smb3.sh`（干净重装），但会中断当前 SMB 共享，需维护窗口。

`uninstall_smb3.sh` 无需改动：它按 marker 区间删除，与块内容无关。

### A.5 QA 验证（重启测试仍是唯一证明）

| # | 检查 | 命令/方法（设备上） | 期望 |
| --- | --- | --- | --- |
| R1 | boot 未被阻塞 | 重启后立刻 `ps` 看 `service manager`/diskd/afpserver | 原生 manager 按时启动，与修复前一致 |
| R2 | 后台 hook 完成 | 重启后 ≤90s 读 `sed -n 1,40p /mnt/Memory/tc_smb3_hook.log` | 依次出现 `volume ready` → `OK 445 owned by smbd`；无 `FATAL` |
| R3 | 445 归属 | `netstat -an` + `ps -p <pid> -o args=`（`smbd_owns_445` 的判据） | owner 是 `.samba4/smbd`，**不是** wcifsfs |
| R4 | 配置已渲染 | `sed -n 1,8p /mnt/Memory/samba4/smb.conf` | path 指向实际挂载卷的 `/share/smb3` |
| R5 | guard 生效 | `sed -n 1,3p /sbin/wcifsfs` | 显示 `TC_SMB3 no-op guard`（若已还原为二进制但 R3 仍成立，说明 smbd 已稳占 445，记录为已知竞态、不视为失败） |
| R6 | SMB3 协商 | Mac 端 `smbutil view` / `smbutil statshares -a` | `SMB_VERSION = SMB_3.1.1` |
| R7 | Web 未复活 | `netstat -an` 查 8080 | 仍关闭 |
| R8 | 冷/热启动各一次 | 断电重启 + `reboot` 软重启各一遍 | R2–R7 均通过（覆盖 dk2 未挂载/已挂载两种初始态） |
| R9 | 幂等 | hook 跑起来后再手动执行一次 hook | 日志出现 `already serving; exit`，无第二个 smbd、445 不抖动 |
| R10 | 回滚 | `uninstall_smb3.sh` → reboot | TC_SMB3 marker=0、smbd 停、wcifsfs 原生占 445 |

- **禁止**用"手动跑 hook 成功"替代 R1–R8；手动成功正是本次要修的假象。
- 吞吐复测沿用 §5.3（新文件 + wire 计数），阈值与基准 38.3/26.8 MB/s ±20%。

### A.6 对本设计其他章节的修订点

- §0 表格"时序"一行：补充"hook **后台异步**触发，等待 diskd 启动后的 dkN 自动挂载"。
- §2.5 hook 伪代码：步骤顺序按 A.3.2 调整（挂载等待 → 目录 → 渲染 → **后置 guard** → smbd → 强校验）；marker 块按 A.3.1 改为后台化。
- §5.1 V7/V8：验收判据加入"boot 未被阻塞"与"日志无 FATAL"。
- §6 类图 / §7 时序图：hook 由 boot.sh **异步**调用，manager 与 hook 并行；时序图中 `B->>H` 改为后台分支，`H` 内先等挂载再 pkill/guard 再起 smbd。

---

## 10. SMB 具名认证改造（guest → 用户名 + 密码）

> 用户需求：把 SMB3 共享从匿名改为**用户名 + 密码**认证，且重启后依然有效；用户名/密码**参数化**，不假设具体值。**明文密码零落地**。

### 10.1 决定性证据（真机，只读探测）

| 事实 | 实证 |
| --- | --- |
| 设备无任何用户管理工具 | `smbpasswd`/`pdbedit`/`net`/`tdbdump` 全部 MISSING |
| `.samba4/` 只有 smbd 一个二进制 | 10,258,272 B，无辅助工具 |
| 当前 passdb | `/mnt/Memory/samba4/private/{passdb.tdb,secrets.tdb}`（tmpfs，重启丢失，421888/430080 B） |
| **smbd 已编译 `pdb_smbpasswd` 后端** | 二进制内 `pdb_smbpasswd.c` 引用 **102 处**；含字符串 `Unable to open smbpasswd file.`、`Cannot update entry for user %s, as they don't exist in the smbpasswd file!`、`--with-smbpasswd-file`、`/root/tc-netbsd7/private/smbpasswd` |
| smbd 也编译了 tdbsam | 字符串 `tdbsam`、`passdb.tdb`、`passdb backend` 均在 |
| 当前配置 | `security = user`、`map to guest = Bad User`、`guest ok = yes`、`force user = root` |
| 构建机可用 MD4 | `printf 'password' | iconv -t UTF-16LE | openssl dgst -provider legacy -md4` → `8846f7eaee8fb117ad06bdd830b7586c`【实证，即 NT hash】；本机 Python hashlib 无 md4（OpenSSL 4 默认禁用） |
| 设备上无 Python | python/python3 MISSING；有 `/usr/bin/openssl`（但无 legacy provider / 不能生成 NT hash——见 10.4） |

**关键推论**：**根本不需要 `smbpasswd`/`pdbedit` 二进制**。smbd 本身已静态链接 `pdb_smbpasswd` 后端，能直接读取一个**纯文本 smbpasswd 文件**完成认证。这正是"换认证后端"路径（候选 3），且是四个候选里唯一不依赖新增二进制的。

### 10.2 候选评估

| 候选 | 结论 | 理由 |
| --- | --- | --- |
| 1. 交叉编译 smbpasswd/pdbedit 静态版放 dk2 | ❌ 拒绝 | **不必要**：后端已在 smbd 内；且 Samba 4.25 的 waf 构建依赖庞大（tdb/ldb/tevent/talloc/krb5），交叉静态编译 `pdbedit` 风险高、收益为零；用户管理只需"生成一行文本 hash"，无需完整工具 |
| 2. 预生成 passdb.tdb 部署到 Flash/dk2，hook 启动时 cp 到 tmpfs | ⚠️ 次选/兜底 | tdb 是**平台无关**二进制格式（little-endian tdb + Samba SAM 记录），跨架构 x86→ARM 可行；但需用 `pdbedit` 在构建机生成、版本需与 4.25 匹配、tdb 不可手工编辑、损坏风险高。不如文本文件透明可审计报告。**不作为首选** |
| **3. `passdb backend = smbpasswd:` 指向脚本生成的文本文件** | ✅ **选定** | 后端已编译（实证 102 处引用）；文件是**纯文本** `user:uid:LM:NT:desc:home:shell`，跨架构/跨版本兼容；hash 由构建机脚本生成；明文密码不落地；无需任何设备端新增二进制 |
| 4. 复用系统用户 + PAM / `unixsam` 后端 | ❌ 拒绝 | 现代 Samba 已移除 `unixsam`；PAM 只做账号/会话校验，SMB 的 NTLM 质询响应需要 NT hash 而非系统 `crypt(3)` 口令；设备 `/etc/master.passwd` 无 NT hash，无法直接认证；且不应改原厂系统账号 |

### 10.3 选定方案架构

```
构建机（Mac，可信环境，一次性）
  用户名 + 密码(stdin，不进 argv/history)
        │  gen_smbpasswd.sh：MD4(UTF-16LE(pass)) → NT hash
        ▼
  单行文本 smbpasswd 内容（仅含 hash，无明文）
        │  scp 到 Flash managed 树（持久）0600 root:wheel
        ▼
/mnt/Flash/.tc_smb3/etc/smbpasswd      ← 持久真相源（含 hash，无明文）
        │  boot hook：cp 到 tmpfs（重启自动重建）
        ▼
/mnt/Memory/samba4/private/smbpasswd   ← smbd 运行时读取，0600
        │  smb.conf: passdb backend = smbpasswd:<tmpfs path>
        ▼
  smbd 用 NTLM 质询响应校验；guest ok = no，错误口令不再降级 guest
```

- **持久性**：hash 文件的真相源在 Flash（唯一掉电不丢的小文件系统），与配置模板同树；每次开机 hook 复制回 tmpfs private dir。`passdb.tdb`/`secrets.tdb` 仍在 tmpfs 自动重建，不影响认证（认证依据是 smbpasswd 文本文件）。
- **参数化**：用户名经脚本参数/环境变量传入；密码**只从 stdin 读取**（TTY `stty -echo` 或管道），从不进 argv/命令行历史。

### 10.4 smbpasswd 文件格式与 hash 生成（工程师实现要点）

标准 smbpasswd 单行（7 字段，冒号分隔）：
```
<username>:<uid>:<LM_hash>:<NT_hash>:<acct_desc>:<home_dir>:<shell>
```
- `uid`：用 `0`（与 `force user = root` 一致；smbd 以 root 身份执行文件 I/O）。
- `LM_hash`：填 32 个 `X`（禁用弱 LM 响应，Samba 识别此约定）。
- `NT_hash`：`MD4(UTF-16LE(password))`，32 位小写 hex。**这是唯一的秘密材料**。
- `acct_desc`：可空；`home_dir`：`/nonexistent`；`shell`：`/bin/false`（该用户不需要登录 shell）。

构建机生成命令（已实机验证）：
```sh
nt=$(printf '%s' "$TC_SMB_PASS" | iconv -t UTF-16LE | openssl dgst -provider legacy -md4 | sed 's/^.*= //')
# TC_SMB_PASS 由脚本从 stdin 读入，绝不来自 argv
printf '%s:0:XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX:%s::/nonexistent:/bin/false\n' "$TC_SMB_USER" "$nt"
```
- **校验向量**：输入 `password` 应得 `8846f7eaee8fb117ad06bdd830b7586c`（QA 用它验证生成器正确性）。
- 若构建机 `openssl` 无 legacy provider（如 Python hashlib 无 md4 的本机环境），用 `openssl dgst -provider legacy -md4`（Mac 已验证可用）；**不要**在设备上生成 hash——设备 openssl 无 legacy provider、无 Python。

### 10.5 完整操作流程（参数化，含切换/回退）

**A. 首次启用具名认证（构建机 + 设备）**
1. 构建机运行 `deploy/gen_smbpasswd.sh <username>`，脚本从 stdin 读密码（TTY 关回显），stdout 输出单行 hash 记录到临时文件（权限 0600）。
2. 把该记录文件 scp 到设备 `/mnt/Flash/.tc_smb3/etc/smbpasswd`，`chmod 0600`，`chown root:wheel`。
3. 编辑 Flash 上的认证开关文件 `/mnt/Flash/.tc_smb3/etc/auth.mode`，内容为 `smbpasswd`（表示启用具名认证）。
4. 设备端重启 smbd：先 `pkill` 己方 smbd（校验 pidfile 归属），再跑 hook；或重启设备（附录 A 后台方式）。
5. hook 检测 `auth.mode = smbpasswd` → 把 smbpasswd cp 到 tmpfs private dir（0600）→ 渲染 smb.conf 时注入 `passdb backend = smbpasswd:/mnt/Memory/samba4/private/smbpasswd`，并把 share 段 `guest ok = no`、`map to guest = Never`（或删除该行）。
6. 客户端用 `mount_smbfs -U <username> //<ip>/share` 连接，输入密码；`smbutil statshares -a` 确认 SMB 3.x。

**B. 回退到 guest（匿名）**
1. 把 `auth.mode` 改回 `guest`（或删除该文件）。
2. hook 重新渲染：`passdb backend = tdbsam`（默认空库）或不注入 passdb 行；share 段 `guest ok = yes`、`map to guest = Bad User`。
3. Flash 上的 smbpasswd 文件可保留但不再被引用（建议删除以缩小秘密面）；重启 smbd 生效。
4. 客户端无需密码即可连接。

**C. 改密码 / 换用户名**
- 重新执行 A 步骤 1–2（覆盖 smbpasswd 文件）；无需 pdbedit。旧 NTLM 会话断开重连即可。

### 10.6 需要修改的文件（具体到段落）

| 文件 | 改动 |
| --- | --- |
| `deploy/gen_smbpasswd.sh`（**新增**） | 构建机脚本：参数化用户名，stdin 读密码（TTY `stty -echo`），生成 NT hash，输出 smbpasswd 单行；含 10.4 校验向量自检；不落明文、不进仓库 |
| `deploy/smb.conf.template` | 新增 3 个占位符：`{{PASSDB_LINE}}`（全文，guest 模式为空或 `passdb backend = tdbsam`）、`{{GUEST_OK}}`（`yes`/`no`）、`{{MAP_GUEST}}`（`Bad User`/`Never`）；`[global]` 的 `security = user` 保持；share 段用 `{{GUEST_OK}}` |
| `deploy/smb3_common.sh` | `render_smb_conf()` 从替换 4 个占位符扩展到 7 个，需注入 auth 模式；新增 `smbpasswd_present()`、`install_passdb_to_tmpfs()`（cp Flash→tmpfs，`chmod 0600`，校验文件权限/属主）；新增 `read_auth_mode()`（读 Flash 上的 `auth.mode`，缺省 guest） |
| `deploy/smb3_boot_hook.sh` | 在 10.3 流程的步骤 4（渲染前）调用 `install_passdb_to_tmpfs()`；把 auth 模式传给 `render_smb_conf()`；**与附录 A 的后台化/步骤重排合并实现**（ guard 后置、有界等待、`smbd_owns_445` 强校验均保留） |
| `deploy/install_smb3.sh` | 安装时若检测到 Flash 上已有 `etc/smbpasswd` 与 `auth.mode` 则保留（幂等更新不覆盖秘密）；manifest 增记 `auth_mode=`（**不记 hash/密码**）；可选 `--auth-user`/`--auth-pass-stdin` 参数把 A 流程合并进安装（密码仍只从 stdin） |
| `deploy/uninstall_smb3.sh` | 删除 managed 树时连同 `etc/smbpasswd` 与 `auth.mode` 一并删除（已在删除边界内，确认即可，通常无需改） |
| `README.md` / `CHANGELOG.md` | 增补"具名认证"章节：如何生成/切换/回退、NT hash 原理、安全边界；CHANGELOG 记新版本 |

### 10.7 安全边界

- **明文零落地**：密码仅存在于构建机内存与 stdin；不进 argv、shell 历史、仓库、日志、manifest、报告。生成脚本用 `stty -echo` 关闭回显。
- **只存 hash**：Flash/tmpfs 上只有 NT hash（MD4 单向）；LM hash 禁用（32×X），杜绝弱 LM 破解。
- **文件权限**：`smbpasswd` 与 tmpfs 副本均 `0600 root:wheel`；private dir `0700`（现状已 0700【实证】）。hook 每次复制后强制 `chmod 0600`。
- **不诬原厂**：不改 `/etc/master.passwd`、`/etc/cifs/*`、`tcapsulesmb.conf`；SMB 用户与系统用户解耦。
- **签名/加密权衡**：`server signing = off` / `smb encrypt = off` 保持（单核 CPU，实测 38/27 MB/s）；NTLM 是质询响应，**密码不在网络上明文传输**，但无签名意味着无服务端身份认证——仅限可信 LAN。若用户要求更强安全，可评估 `server signing = mandatory`（CPU 代价，另测），本次不启用。
- **掉电恢复**：tmpfs 副本重启即失，Flash 真相源 + hook 重建保证认证持续有效；删除 Flash 上 smbpasswd 即等于禁用该用户。

### 10.8 未明确事项与兜底

1. **【推断→需真机验证】** `passdb backend = smbpasswd:` 在本 smbd 静态构建上运行时可用（二进制证据强：102 处 `pdb_smbpasswd.c` + 文件读取错误字符串），但**尚未实机挂载认证**。QA 必须先按 A 流程在真机验证 `mount_smbfs -U` 成功；若失败，回退候选 2（构建机 `pdbedit` 生成 passdb.tdb 部署到 Flash，hook cp 到 tmpfs）。
2. **【假设】** smbpasswd 文件用 `uid=0` 配合 `force user = root` 可被接受；若 smbd 拒绝 uid 0 条目，改用设备上真实存在的 uid（探测 `dscl`/`/etc/master.passwd`），但 `force user` 仍保证文件 I/O 为 root。
3. **【注意】** `map to guest = Bad User` 必须在具名模式下改掉，否则错误口令/未知用户会降级 guest 绕过认证（前提 share 仍 guest ok=no；两者都要改，双保险）。
4. **【范围】** 本报告与代码不含任何具体用户名/口令；用户名密码由用户在部署时通过参数提供。

### 10.9 QA 验收（认证部分）

| # | 用例 | 期望 |
| --- | --- | --- |
| A1 | 生成脚本输入 `password` | NT hash = `8846f7eaee8fb117ad06bdd830b7586c` |
| A2 | 明文 grep | 仓库/报告/设备文件/manifest 中无明文密码、无命令行历史残留 |
| A3 | 启用后无凭据连接 | `mount_smbfs -N //ip/share` 失败（不再匿名） |
| A4 | 正确凭据 | `mount_smbfs -U <user> //ip/share` 成功，`smbutil statshares -a` 为 SMB 3.x |
| A5 | 错误口令 | 认证失败，**不会**降级 guest 进入 |
| A6 | 重启后认证 | 物理重启（附录 A 后台 hook）后 A3/A4/A5 依旧成立 |
| A7 | 回退 guest | `auth.mode=guest` + 重启 smbd 后匿名连接恢复 |
| A8 | 权限 | `ls -l` smbpasswd 与 tmpfs 副本为 `-rw------- root wheel` |
| A9 | 回滚 | `uninstall_smb3.sh` 后 smbpasswd/auth.mode 从 Flash 消失 |

---

## 11. 恢复出厂后的重新评估（前提已变，§0–§10 大多失效）

> 用户物理恢复出厂 + 重设 IP 后，前 10 章的架构前提（TimeCapsuleSMB 已装、boot.sh marker、`/mnt/Flash/service` manager、dk2 上的 smbd）**全部不再成立**。本章是**从零重新评估**，给出诚实结论。只做分析，未改设备、未改代码。

### 11.1 新前提（真机实证，2026-11-30 19:14）

| 项 | 恢复出厂后状态 | 对旧设计的影响 |
| --- | --- | --- |
| 启动链 | `/etc/rc.local` **是指向 `/mnt/Flash/rc.local` 的符号链接**【实证：`lrwxr-xr-x ... /etc/rc.local -> /mnt/Flash/rc.local`】；`/etc/rc.d/local` 的 `local_start()` 用 `. /etc/rc.local` source 它；**当前 `/mnt/Flash/rc.local` 不存在** | §0–§10 的 "boot.sh 插 marker" 机制**完全失效**；新 hook 必须落 `/mnt/Flash/rc.local` |
| `rc.local` 时机 | `rc.d/local` 元数据 `REQUIRE: DAEMON`、`BEFORE: LOGIN`【实证】；`rc.d/acpd` 为 `REQUIRE: mountall NETWORKING`、`BEFORE: DAEMON`【实证】 | **rc.local 在 DAEMON 之后、acpd/diskd/wcifsfs 之后执行** → 附录 A 的"diskd 未就绪"死锁**在新机制下不存在**（diskd 已起） |
| TimeCapsuleSMB | `.samba4`/`/mnt/Flash/service`/`tcapsulesmb.conf` **全部不存在**；无 service manager | 需重新安装，或放弃 |
| 445 提供者 | Apple 原生 `/sbin/wcifsfs`（150 硬链 multi-call，只读），共享名 `AirPort磁盘`，需管理员密码；`wcifsnd`/`diskd`/`afpserver`/`sshd`/`mDNSResponder` 各自原生启动 | 装 SMB3 必须**再次替换原生 wcifsfs**（重复上次高风险动作） |
| Flash | 空闲 **2571 KB**（很充裕，旧设计只按 868 KB 做过约束） | 空间不再是瓶颈 |
| dk2 数据 | 完好（说明书、视频目录都在） | 恢复出厂未删数据；但仍应备份 |
| SSH | 密码可登（凭据不记入本报告）；**密钥因 authorized_keys 被清而失效**；新 host key（known_hosts 需更新） | 自动化脚本不能再依赖 `~/.ssh/tc_rsa` |
| 救命通道 | ACP 协议 5009：`set_dbug(0x3000)` + `reboot(acRB=0)` 可在 SSH 关闭时远程开 SSH；实现在 `/tmp/tcacp/` | 作为"不被锁在外面"的最终恢复手段纳入回滚预案 |
| 速度基线 | 原生 SMB 读 **17.9** / 写 **22.9** MB/s；旧 SMB3 读 38.3 / 写 26.8 MB/s | 读 +114%、写 +17%；收益主要在读 |

### 11.2 核心问题一：从零启用 SMB3 的可行路径

**结论：可行，但强烈建议"直接用上游 TimeCapsuleSMB 官方交付物"，不要再手写我们自己的 hook。**

**【外部资料实证】** 上游 `jamesyc/TimeCapsuleSMB` 仍在活跃维护，**当前 v3.8.9 / Samba 4.25.1**（上次我们装的是 v3.8.1，已旧 8 个小版本）。关键事实：

- **它的启动架构正是我们要重建的东西**：`rc.local`（Flash）后台起 `boot.sh` → 平台准备 → `exec service manager` → smbd/rsync **stage 到 RAM** 后运行 → `service discovery/telemetry`。GitHub README 明确写 "NetBSD 6 devices automatically startup on boot"（本机 NetBSD 6 / Gen5 属**主支持范围**）。
- **它有受支持的卸载与回滚**：`tcapsule uninstall`（删 payload + `/mnt/Flash` loader + `.samba4`，重启回干净态）；`tcapsule flash --restore`（从 Apple catalog 恢复原厂固件）；`tcapsule doctor`（检查 smbd/445/Bonjour/认证/共享名）。这比我们自己维护 install/uninstall 脚本可靠得多。
- **它已修掉上次很可能踩中的坑**：v3.8.6/v3.8.8/v3.8.9 连续修复"**启动挂起**（磁盘卸载、Samba 停、AirPort Utility 够不着设备，只能拔电）"——上游明确记录过这类事故；v3.8.1 没有这些修复。上次黄灯+恢复出厂**很可能就是老版本的已知启动挂起**，而非硬件损坏。
- **它原生处理本次的"用户名+密码"诉求**：README 认证模型为"任意用户名 + 设备当前密码"，开机读设备 `syPW` 在 RAM 生成密码文件（设备改密码重启后生效）。注意这与 §10 我们设计的"指定用户名 + 独立 hash"**语义不同**——必须先向用户确认：他要的是"任意用户名 + 设备密码"还是"指定用户名 + 独立密码"。若要后者，仍需 §10 的 smbpasswd 附加层（见 11.6）。
- **它有 ACP 自救同源能力**：`configure` 在 SSH 关闭时用内置 Python ACP client 开 SSH 并重启——与 lead 发现的 `/tmp/tcacp/` 同源。

三条候选路径：

| 路径 | 评价 |
| --- | --- |
| **A. 用上游官方 `tcapsule deploy`（v3.8.9）** | ✅ **推荐**。受支持、有 uninstall/doctor/flash --restore、已修启动挂起、NetBSD 6 自动开机；`configure` 能处理 SSH/ACP。代价：需 Mac/Linux + Python 3.9+/OpenSSH 8.4+；部署中有"设备可能 reset"的上游已知现象（上游声明**硬盘数据不丢，只是 Apple 配置被重置**，与本次实证一致） |
| B. 手工重建我们自己的 rc.local hook + 复用本机缓存的 smbd | ⚠️ 不推荐。本机确有缓存的 smbd 静态二进制（10,258,272 B，earmv4 静态，验证过），技术上可重放；但等于把上游已解决的所有问题（TDB stage、Bonjour、共享名、启动挂起、卸载）重新实现一遍，且 §2–§10 脚本全部要重写。**只有在上游不可用时的兜底** |
| C. 不装 SMB3，保持原生 | 见 11.4，诚实选项 |

### 11.3 核心问题二：收益是否值得（诚实判断）

**量化**：读 17.9 → 38.3 MB/s（**+114%，约 2.1×**）；写 22.9 → 26.8 MB/s（**+17%**）。

- **收益确实存在且主要在读**：大文件下载/播放将近快一倍；写提升有限（HFS+ 同步写是瓶颈，SMB3 改不了）。
- **但代价是高风险动作**：必须再次停掉/替换 Apple 原生 wcifsfs 并改动固件启动链。上次正是这类动作导致黄灯 + 恢复出厂，虽然数据保住，但用户已被吓到。
- **风险已被上游大幅降低但不为零**：v3.8.9 修了启动挂起、`doctor` 能验、`uninstall` 能退、ACP 能保证不锁死；上游也明确"deploy 期间设备可能 reset"（配置重置，数据不丢）。

**我的诚实结论**：

> **推荐做，但只用路径 A（上游 v3.8.9 官方工具），并设"两次失败即停"的闸门。** 若用户对上次事故仍有顾虑、或无法接受"部署中可能 reset"，则**明确建议不做 SMB3**，走 11.4 的纯客户端/网络侧方案。不要走路径 B（手写 hook）——那是用最高风险换最小收益。

理由：读 2× 是真实体验提升；而这次的风险与上次**不可同日而语**——上次是老版本 + 自研脚本 + 无受支持回滚 + 无 ACP 自救；这次是受支持版本 + 官方 uninstall/doctor + ACP 救命通道。风险收益比从"很差"变成"可接受"。

**决策闸门（建议写进执行计划）**：
1. 先备份 dk2 用户数据到外部（用户已允清 0，但本次"数据险些丢"应视为必须备份）。
2. 先验证 ACP 5009 通道可用（`/tmp/tcacp/` 脚本能读属性），确认"不会被锁在外面"。
3. 用 `tcapsule deploy --dry-run` 看计划再执行。
4. 首次 deploy 后 `doctor` + 物理重启验收；若出现黄灯/挂起 → `uninstall`/`flash --restore` 回原厂，**重试不超过 2 次**，第 2 次仍失败则永久放弃 SMB3。

### 11.4 核心问题四：若不做 SMB3，纯客户端/网络侧提速

不改设备固件的前提下，可做的（收益从确定到不确定排序）：

| 措施 | 做法 | 预期收益 | 风险 |
| --- | --- | --- | --- |
| **有线千兆确认** | Mac 用 Cat6 直连或同一千兆交换机；确认 `bcmeth0` 为 1000baseT full-duplex | 消除 Wi-Fi 重传/高 RTT；若当前走 Wi-Fi，收益可能很大（本机有线 107 MB/s 磁盘读上限） | 无 |
| **禁用 SMB 客户端签名/加密** | 客户端 `mount_smbfs` 不传 sign/crc；Finder 默认 | 省单核 AES/HMAC；可信内网可接受 | 中间人防护下降（仅可信 LAN） |
| **增大 rsize/wsize** | `mount_smbfs -o rsize=1048576,wsize=1048576 ...`（先 `man mount_smbfs` 确认参数名） | 减少 RPC 次数；【推断】+20–50%（受 `sbmax=262144` 限制，有线 LAN 收益有限） | 内存略增 |
| **关闭 AFP 客户端侧干扰** | macOS 27 已移除 AFP 客户端，不必再投 AFP | — | 无 |
| **热盘策略** | 传大文件前先读一个大文件触发 dk2 挂载/唤醒（ATA_IDLE=300s） | 消除冷读 3.56 MB/s 惩罚 | 无 |
| **打包小文件** | 小文件 tar 后单文件传输 | 规避 SMB 单核往返开销（基准实证逐个小文件极慢） | 无 |
| TCP 窗口调优 | `sysctl -w net.inet.tcp.sendspace/recvspace=131072`（运行态，重启丢失） | 高 RTT（Wi-Fi）改善；有线收益小 | 需设备写权限，重启失效 |

**诚实预期**：这些**不会把 17.9 MB/s 变成 38 MB/s**——那个差距来自协议栈本身（Apple 原生 SMB 方言老、单核 CPU 开销大），客户端调优只能挤 10–30%。**若用户的核心诉求就是"读快一倍"，只有 SMB3 能给；若诉求是"别再折腾"，客户端方案 + 保持原生是最稳的。**

### 11.5 核心问题三：最小侵入开机自启机制（若最终决定做，且走路径 A）

**不需要我们自己写 hook**——上游 v3.8.9 的 `deploy` 会安装它验证过的 `/mnt/Flash/rc.local`（经 `/etc/rc.local` 符号链接被 `rc.d/local` source）+ 小 `boot.sh` + `service` manager。这是"最小侵入"的现实答案：**用被维护的、可卸载的组件，而不是自研脚本**。

若因特殊原因必须自研（路径 B），设计要点（供工程师参考，非推荐实施）：

```
# /mnt/Flash/rc.local —— 由 /etc/rc.d/local 的 local_start() source；
# 注意：是 source（. /etc/rc.local），不是 exec，必须后台化且不能 exit 阻止 rc
{
if [ -x /mnt/Flash/.tc_smb3/bin/boot_hook.sh ]; then
    nohup /bin/sh /mnt/Flash/.tc_smb3/bin/boot_hook.sh \
        >>/mnt/Memory/tc_smb3_hook.log 2>&1 &
fi
} || true
```
- **时机**：rc.local 在 `DAEMON` 之后【实证 rc.d/local 元数据】，此时 `acpd`/diskd/wcifsfs 已起（acpd 是 `BEFORE: DAEMON`）→ **附录 A 的 diskd 死锁不再存在**，但 445 已被 wcifsfs 占用 → hook 仍需 `pkill wcifsfs` + 后置 guard（appendix A.3.2 的后置 guard 顺序照用）。
- **注意**：`rc.d/local` 是 `source` 而非执行，`set -e` 继承自主 rc → 必须 `|| true` 包裹、必须后台化、不要把 `exit` 写进被 source 的文件。
- **smbd 二进制**：Flash 2571 KB 放不下 10 MB smbd → 必须放 dk2 并 stage 到 `/mnt/Memory`（16 MB tmpfs，与上游同策略）。本机已缓存该静态二进制可作灾备源。

**回滚（三层，含 ACP 救命通道）**：
1. **应用层**：`tcapsule uninstall`（路径 A）或删除 `/mnt/Flash/rc.local` + managed 树 + dk2 `.samba4`（路径 B）→ reboot → 原生 wcifsfs 重新占 445。
2. **固件层**：若启动挂起/黄灯 → `tcapsule flash --restore`（从 Apple catalog 恢复原厂固件）→ 重新配 IP（本次已做过一次，流程熟）。
3. **网络层（最终救命）**：SSH 若被关 → 用 `/tmp/tcacp/` 的 ACP 脚本 `set_dbug(0x3000)` + `reboot(acRB=0)` 远程开 SSH；**执行前先在 Mac 上验证 ACP 5009 可达**。注意：这些脚本含明文凭据，**绝不提交仓库/报告**；报告中只写"凭据由用户在部署时提供"。

### 11.6 与 §10 认证设计的关系（需求冲突需 lead 澄清）

- 上游 v3.8.9 的认证模型是"**任意用户名 + 设备当前密码**"（开机读 `syPW` 生成 RAM 密码文件）。这满足"不再是匿名"，但**不满足 §10 用户诉求的"指定用户名 + 独立密码"**。
- 若用户坚持指定凭据：需在上游之上叠加 §10 方案（Flash 上放 smbpasswd hash 文件、hook 注入 `passdb backend = smbpasswd:`），但**上游 manager 自己管 smbd 启动，叠加自研 hook 会与其冲突**——更干净的做法是在上游配置里找 passdb 覆盖项（需查上游 CLI `configure` 是否支持），或直接向上游提需求。
- **请 lead 向用户确认到底要哪种认证语义**，再决定 §10 是否保留、如何与上游集成。

### 11.7 本章对前文的失效声明

- §0–§10 的 boot.sh marker、Flash 868 KB 约束、service manager、guest 配置、§10 smbpasswd 具体注入点——**在恢复出厂后的设备上均不适用**；仅在"未来重新安装 TimeCapsuleSMB 后"的部分概念（配置模板参数、NT hash 生成、QA 用例）仍可复用。
- 本章结论优先于前文：推荐路径 A（上游官方工具）、两次失败即停、ACP 自救、认证语义先澄清。

### 11.8 本章 QA 验收要点（若执行路径 A）

| # | 用例 | 期望 |
| --- | --- | --- |
| N1 | 部署前备份 dk2 数据 + 验证 ACP 5009 可达 | 两项均 OK 才可开工 |
| N2 | `tcapsule deploy --dry-run` | 计划无格式化/抹盘操作 |
| N3 | `tcapsule deploy`（v3.8.9）→ `tcapsule doctor` | smbd 运行、445 LISTEN、Bonjour `_smb._tcp` 可见、认证 SMB 列表可读 |
| N4 | 物理重启后 `doctor` + `smbutil statshares` | 自启、SMB 3.1.1、无需手动 activate |
| N5 | 大文件读/写复测（新文件 + wire 计数） | 读 ~38 / 写 ~27 MB/s 量级 |
| N6 | 认证语义 | 与用户确认的"任意用户名+设备密码"或"指定用户名"一致 |
| N7 | 回滚演练 | `tcapsule uninstall` → reboot → 原生 `AirPort磁盘` 共享恢复、数据完好 |
| N8 | 失败闸门 | 若黄灯/挂起 → uninstall/flash --restore，第 2 次失败即停止 |
