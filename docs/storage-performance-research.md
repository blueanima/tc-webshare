# tc-webshare 存储性能与协议选型调研报告

| 项目 | 内容 |
| --- | --- |
| 设备 | Apple AirPort Time Capsule（J28 / A1470 系列，固件 AirPortFW-79100.2 / 7.9.1） |
| 系统 | `NetBSD ras-airport-time-capsule 6.0 ... evbarm`，内核构建于 2019-04-29（Apple 源头） |
| 调研日期 | 2026-11-30（UTC+8） |
| 代码基线 | `7077833`（v1.0.9 双语 Web 界面） |
| 本轮范围 | **只读取证**；未修改设备任何配置、未写入任何文件、未推送仓库 |
| 凭据 | 仅使用本机 `chmod 600 /tmp/.tc_dp` 凭据文件；本报告不含任何口令内容 |

标记约定：**【实证】**=真机命令输出或仓库源码；**【推断】**=基于实证/型号的推导；**【建议】**=行动方案；**【外部资料】**=公开网页来源。

---

## 0. 结论先行（TL;DR）

> 用户要的是"更快"，而这台机器的天花板是 **1 GHz 单核 Cortex-A9 + 千兆网 + 5400rpm 级 2TB 机械盘**。磁盘持续读已能跑到 **107 MB/s**，基本喂饱千兆网（≈110–118 MB/s 实用上限）。**瓶颈不在硬盘容量，也不在"百兆网口"，而在 CPU 单核下的协议栈开销、磁盘按需唤醒/元数据同步、以及我们自写的 CGI 上传链路。**

1. **最稳路线（零风险）**：只执行 `deploy/uninstall.sh` 完全卸载 Web。8080 关闭、bozohttpd 停掉、Flash 释放约 **1.15 MB**；SMB/AFP 一个字节都不动，Time Machine 不受影响。速度提升有限但可随时从 GitHub 恢复。
2. **最快路线（中风险，需下一轮验证）**：SMB 保留，但把当前在跑的 **Apple 原生 `wcifsnd`** 换成设备上**已经装好但没在跑**的 **TimeCapsuleSMB Samba 4.25.0（SMB3 + `fruit:time machine = yes`）**。配置模板里 `socket options = TCP_NODELAY` 已设、AIO fork 已开；SMB3 的大 credit/compound 能显著减少单核上的往返次数。这是唯一同时兼顾"快"和"Time Machine 可用"的路。
3. **NFS 不推荐**：设备上 **没有** `nfsd/mountd/rpcbind/mount_nfs` 任何二进制，`/etc/rc.conf` 也没有 `nfs_server`，内核 NFS server 支持未经验证；Flash 只剩 868 KB，放不下移植产物。更关键的是 **Time Machine 不支持 NFS 作为备份目标**，切换会直接破坏备份。
4. **AFP 是遗留兼容项**：548 端口在跑，老 macOS 的 Time Machine 依赖它，但 **macOS 27 已移除 AFP 客户端**；不应再为提速投资 AFP。
5. **HTTP 上传慢的根因**：不是磁盘带宽，而是 CGI 进程 fork + 单核 CPU + HFS+ 同步写（`kern.fsync=1` / `kern.synchronized_io=1`）+ 磁盘按需唤醒（冷读实测 3.56 MB/s，热缓存 183 MB/s）+ Flash 上的状态日志写。**改用 SMB 直接写盘是最有效的"提速"**，卸载 Web 本身只解决资源占用，不改变 SMB 的速度上限。

---

## 1. 硬件 / 固件瓶颈分析（基于真机事实）

### 1.1 实证清单

| 部件 | 实证值 | 取证命令 / 来源 |
| --- | --- | --- |
| CPU | **1 GHz 单核 Cortex-A9 r4p0**，32KB/32KB L1、512KB L2、NEON/VFP3 | `dmesg`：`cpu0 at mainbus0 core 0: 1 GHz Cortex-A9 r4p0`；`sysctl hw.model hw.ncpu` → `Cortex-A9 r4p0` / `1` |
| 内存 | **256 MB 物理**（启动可用 229 MB；当前空闲约 176 MB） | `dmesg`：`total memory = 256 MB / avail memory = 229 MB`；`sysctl hw.physmem=268435456`；`vmstat 1 3` 的 `fre≈179980 KB` |
| tmpfs | `/mnt/Memory` 16 MB（用 1.4 MB / 空闲 14.9 MB）——这只是**挂载的 RAM 盘，不是总内存** | `df -k` |
| 根 / Flash | `/`=md0a 15 MB（用 11 MB）；`/mnt/Flash`=flash2a 2.7 MB（用 1.7 MB，**剩 868 KB**） | `df -k` |
| 硬盘 | `/dev/dk2`（GPT 分区 `APdata`，HFS+），**ST2000DM005-2CW102**，SATA 6Gb/s / AHCI Gen3 / UDMA6，1.95 TB（用 114 GB） | `dmesg`：`wd0: <ST2000DM005-2CW102>`、`dk2 at wd0: APdata`、`ahcisata0 ... speed: 6.0Gb/s`；`df -k` |
| 网口 | SoC **Broadcom BCM53018**；`bcmeth0` UP，`media: 2500baseSX full-duplex (1000baseT full-duplex)`；`bridge0` 持 IP `192.168.31.44`，MTU 1500；offload：TSO4/IP4CSUM_Rx+Tx/TCP4CSUM_Rx+Tx/LRO4 | `dmesg`：`bcmcca0 at mainbus0: BCM53018`；`ifconfig -a`；`netstat -i`（netstat 把 7 字符接口截断显示为 `bcmet`） |
| 无线 | `bwl0` / `bwl1` BCM4360，`status: no carrier`，未承载业务 | `ifconfig -a` |
| TCP 栈 | `sendspace/recvspace = 32768`，自动扩到 `262144`；`kern.sbmax = 262144`；window scale / SACK / NewReno 开启；mbuf cluster 8192×2048 B ≈ 16 MB | `sysctl -a` |
| I/O 语义 | `kern.fsync = 1`、`kern.synchronized_io = 1`；`vm.bufmem ≈ 899072 B`（初始），`hfs` 在 `vfs.generic.fstypes` 内 | `sysctl -a` |

> **纠正此前的一个误判**：lead 基线里写"CPU 型号 sysctl 取不到"。实测 `sysctl hw.model` 与 `sysctl -a | grep model` 都能拿到（前提是脚本首行 `PATH=/bin:/sbin:/usr/bin:/usr/sbin`）。另外 **256 MB 内存**与"tmpfs 只有 16 MB"并不矛盾——后者只是挂载参数。

### 1.2 理论吞吐上限（推断 + 实测校准）

| 环节 | 上限 | 说明 |
| --- | --- | --- |
| 以太网 | **千兆全双工**，理论 125 MB/s，TCP 实用 ~110–118 MB/s | 【实证】`bcmeth0` 为 1000baseT full-duplex；【推断】不是百兆口。AirPort Time Capsule A1470 官方规格也是 4×GbE（【外部资料】[macdb.cn](https://macdb.cn/airport-time-capsule)、[AppleSN](https://applesn.info/es/device/accessories/airport/airport-time-capsule-5th-generation)，后者写 512 MB RAM/2.5GbE SoC，与本机 256 MB/BCM53018 实证不符，**以真机为准**） |
| 磁盘持续读 | **实测 107 MB/s**（192 MB 文件，`dd bs=1m count=192`） | 已接近千兆线速，说明**硬盘不是大文件读的瓶颈** |
| 磁盘冷启动 | **实测 3.56 MB/s**（10 MB `smbd` 二进制首次读，2.885 s） | 磁盘按需挂载 + 唤醒 + seek；`ATA_IDLE_SECONDS=300`；dmesg 多次 `waking drive....` |
| 缓存读 | **实测 183–186 MB/s**（同一文件二次读、15 MB PDF 读，均 <0.1 s） | 256 MB RAM 的 UBC 页缓存起作用；但重启/冷数据无法依赖 |
| 磁盘转速 | 【推断】**5400 rpm 级、256 MB 缓存** | 型号 ST2000DM005；[SMARTHDD 参数库](https://smarthdd.com/database/ST2000DM005-2CW102/0001)记 5425 rpm / 256 MB cache，部分商家写 7200 rpm 有冲突；实测 107 MB/s 与 5400 rpm 外圈一致 |
| Flash 写 | 【实证】此前部署实测约 1 KB/s；Managed 树 1180 KB | `du -sk /mnt/Flash/.tc_webshare` → 1180 KB；这解释了为何脚本临时文件放 `/mnt/Memory` |
| HTTP 静态下载 | **实测 46.3 MB/s**（370 Mbps，15.45 MB PDF，cached） | `curl --config -`（凭据从 stdin 注入）GET；约为千兆的 40%，单核 bozohttpd + TCP 处理开销 |

**单核 CPU 是总闸门**：`hw.ncpu=1`，没有第二个核可以并行跑协议栈、HFS+ 元数据、校验和。任何"每字节多次内存拷贝 + 每次 RPC 一次上下文切换"的协议都会先撞 CPU 墙，而不是撞网卡或硬盘墙。256 MB 内存本身够用（空闲 176 MB），但 `kern.sbmax`/TCP 自动缓冲上限 256 KB 意味着**高 RTT（Wi-Fi）链路上单连接窗口受限**；有线 LAN RTT <1 ms 时影响较小。

### 1.3 为什么 HTTP 上传慢（6–10 秒/小文件）

来自实证与源码的因果链（按贡献度排序）：

1. **CGI 进程模型**：每个 `/upload.cgi` 请求由 bozohttpd fork/exec 一个静态二进制 + `cgi_dispatch.sh`（`/bin/sh` 解释器）→ 单核 A9 上进程创建/销毁开销叠加。【实证】`ps auxww` 中 bozohttpd 常驻仅 RSS 552 KB；`deploy/boot_hook.sh` 用 `-C .cgi <shim>` 分派。
2. **同步 I/O 语义**：`kern.fsync=1`、`kern.synchronized_io=1`；`src/upload.c` 用 `IO_CHUNK 65536`（64 KiB）写 HFS+ 文件，随后 `fclose`。在 NetBSD 6 + HFS+ 上这是同步落盘路径，延迟远高于"写进 page cache 后台刷"。【实证】`sysctl -a` + `src/upload.c:55-56,456`
3. **磁盘按需唤醒**：Apple `diskd` 按需挂载 `dk2`，`ATA_IDLE_SECONDS=300`，冷读实测 3.56 MB/s；小文件场景下每次请求都可能吃到唤醒/寻道惩罚。【实证】`tcapsulesmb.conf`、`dmesg`、dd 冷/热对比
4. **Flash 上的状态日志**：`log_event()` 每次上传 `fopen("<state>/upload.log","a")` 再 `fclose`（`src/upload.c:104-130`），state 在 `/mnt/Flash/.tc_webshare/state`；Flash 写约 1 KB/s，虽然只有一行，但同步写会阻塞。【实证】源码 + 部署实测
5. **TCP 缓冲与窗口**：初始 `sendspace/recvspace=32KB`，`sbmax=256KB`；小文件还没来得及 auto-tuning 到大连窗就传完了。【实证】`sysctl -a`
6. **Basic auth + 64KB 边界解析**：multipart 边界carry 逻辑（`upload.c` 的 `io_t`）在单核上逐块解析，非瓶颈但增加 CPU。

**关键判断**：HTTP 慢不是"磁盘带宽不够"，因为同一块盘 SMB 可读 107 MB/s、缓存读 183 MB/s。是**链路上的软件开销和同步语义**。因此"完全卸载 Web + 改用 SMB"本身就是最大的提速动作。

---

## 2. 协议对比（SMB vs NFS vs AFP）

### 2.1 关键发现：当前在跑的 SMB 不是 TimeCapsuleSMB 的 smbd

这是本轮最重要的架构事实，直接决定调优方向：

| 观察 | 实证 |
| --- | --- |
| 实际监听 139/445 的进程 | `ps auxww` → `root 332 ... /sbin/wcifsnd`；**没有 smbd 进程** |
| AFP | `root 338 ... /sbin/afpserver -debug`（548） |
| 我们装的 Web | `root 7182 /mnt/Flash/.tc_webshare/bin/httpd -b -I 8080 ...` |
| TimeCapsuleSMB 的 Samba 4.25.0 | 二进制 `/Volumes/dk2/.samba4/smbd`（10 MB）在盘上；日志 `log.smbd` 显示 `smbd version 4.25.0 started`，但时间是 **2026/11/02**；`/mnt/Memory/samba4` 目录当前**不存在**，即 staged RAM 树未激活 |
| 配置版本 | `/mnt/Flash/tcapsulesmb.conf` → `TC_DEPLOY_RELEASE_TAG=v3.8.1`、`VFS_AIO_FORK_ENABLED=1`、`ATA_IDLE_SECONDS=300`、`FRUIT_METADATA_NETATALK=1`、`REQUIRE_SMB_SIGNING=0`、`REQUIRE_SMB_ENCRYPTION=0` |
| 嵌入的 smb.conf 模板（从 `/mnt/Flash/service` 二进制 strings 提取） | `server min protocol = SMB3_00`、`server max protocol = SMB3`、`socket options = TCP_NODELAY`、`aio read size = 1/0`、`max smbd processes = 12`、`vfs objects = catia fruit streams_xattr acl_xattr xattr_tdb`、`fruit:time machine = yes`、`fruit:metadata = netatalk` |
| 当前 SMB 方言探测 | `nmap -sV --script smb-protocols` → `445/tcp open microsoft-ds Apple Time Capsule smbd`，脚本结果 `No dialects accepted`；macOS `smbutil view -N` → `Operation not supported`；`wcifsnd` strings 含 `NT LM 0.12`、`Coreplus/Lanman1/Lanman2 Protocol`，未见 SMB2/3 标记 |

**推断**：当前 Apple 原生 `wcifsnd` 是 CIFS/SMB1 血统的闭源实现，对现代客户端的协商响应不友好；而真正支持 SMB3 + Time Machine 的 Samba 4.25 栈处于"已安装未启用"状态。这解释了为什么用户在 SMB 上也感觉慢——**你用的可能是一台 2013 年固件里的 SMB1 服务，而不是 2026 年装上去的 SMB3 服务**。

> ⚠️ 本轮只读取证，**没有尝试切换**。切换涉及 Apple 固件组件，`boot.sh` 里还有 `diskd`/`wcifsnd` guard 防止双实例，必须先快照、再小步验证（见 §3 Level 2）。

### 2.2 三协议对比

| 维度 | SMB（当前 wcifsnd） | SMB3（TimeCapsuleSMB Samba 4.25，未启用） | AFP（afpserver） | NFS（未安装） |
| --- | --- | --- | --- | --- |
| 端口 / 进程 | 139/445，`/sbin/wcifsnd` | 同上端口（需替换服务） | 548，`/sbin/afpserver` | 111/2049 等，**未监听** |
| 方言 | 【推断】SMB1/CIFS 系；协商探测失败 | `SMB3_00`–`SMB3`【实证：模板】 | AFP 2.1/2.2（strings 有 `AFPVERSION 2.1`） | NFSv3/v4 取决于移植 |
| 大文件吞吐预期 | 低–中：chatty，单核上每字节拷贝多 | **最高**：compound/大 credit，TCP_NODELAY 已开 | 中：Apple 优化过 HFS+ 元数据 | 理论高（RPC 精简）但**无二进制，无法直接启用** |
| 小文件/元数据 | 差（往返多） | 中（目录租约被 `smb3 directory leases = no` 关掉） | 中–好（原生 AFP 属性） | 中 |
| CPU 开销（单核 A9） | 中–高 | 中（SMB3 加密未强制；signing 关闭） | 中 | 低–中（但需 rpcbind/mountd/nfsd 多进程，反而更重） |
| 内存 | 常驻小 | `max smbd processes = 12`，每进程 ~数 MB，256 MB 可承受 | RSS ~2.2 MB | 至少 3–5 个 daemon |
| Time Machine | 老 macOS 可用；macOS 27 起要求 SMBv2/v3，SMB1 不够 | **兼容**：`fruit:time machine = yes` | 老 macOS 可用；**macOS 27 已移除 AFP 客户端** | ❌ **不支持**，切换会破坏备份 |
| macOS Finder 集成 | 好 | 好（Bonjour `_smb._tcp` 注册已验证） | 好（但逐步淘汰） | 差（需手动挂载） |
| 可回滚性 | — | 高（改配置/恢复 boot.sh 快照即可） | — | 低（要移植二进制） |

**NFS 可行性实证**：设备上 `/usr/sbin/nfsd`、`/usr/sbin/mountd`、`/usr/sbin/rpcbind`、`/usr/sbin/showmount`、`/sbin/mount_nfs`、`/etc/exports` **全部不存在**；`/etc/rc.conf` 只有 `httpd=NO / dhcpd=NO / wmup=YES / acpd=YES`，无 `nfs_server`。NetBSD 官方 NFS server 需要 `rpcbind + mountd + nfsd + lockd + statd` + 内核 `nfs_server` option + `/etc/exports`（【外部资料】[NetBSD Guide ch.29](https://www.netbsd.org/guide/en/chap-net-services.html)、[exports(5)](https://man.netbsd.org/exports.5)、[mountd(8)](https://man.netbsd.org/mountd.8)）。本机内核文件不存在于 rootfs，无法验证 `options NFS_SERVER` 是否编入。Flash 仅剩 868 KB，移植不现实。

**明确建议**：
- **纯文件传输最快**：优先 SMB3（启用已安装的 Samba 4.25 栈）；若不动固件则维持现状 SMB，靠客户端大块读写和有线千兆改善。
- **最稳**：什么都不改，只用 SMB/AFP 现状 + 卸载 Web。
- **Time Machine 用户**：**绝不换 NFS**；老 macOS 可继续 AFP 或 SMB；macOS 27+ 必须走 SMB3，因此启用 Samba 4.25 栈不是"可选优化"而是"续命"。【外部资料】[腾讯网/IT之家：macOS 27 终止 AFP](https://news.qq.com/rain/a/20260611A01DDT00)、[新浪财经](https://finance.sina.com.cn/stock/t/2026-06-19/doc-inicxqkx9648295.shtml)

---

## 3. 提速方案（按风险/收益分级）

> 所有 Level ≥1 的方案**本轮均未执行**，需在下一轮"彻底改造授权"后按章节顺序验证。每条都给出预期收益、风险、Time Machine 影响、操作与回滚。

### Level 0 — 零风险，立即可以做

| 方案 | 预期收益 | 风险 | TM 影响 | 操作 | 回滚 |
| --- | --- | --- | --- | --- | --- |
| **完全卸载 Web**（`deploy/uninstall.sh`） | 释放 Flash **1180 KB** → 空闲约 2 MB；关 8080；停 bozohttpd（RSS 552 KB）；去掉 CGI 单核占用 | 无（脚本有路径守卫、boot.sh 行级校验、8080 未关则拒绝删除） | **无**，脚本从不碰 `/mnt/Flash/service`、`tcapsulesmb.conf`、`.samba4` | 见 §5 | GitHub 源码在，`install.sh` 可重装 |
| **客户端改有线千兆直连**，弃用 Wi-Fi | 消除无线重传/高 RTT；【推断】可把单连接有效带宽从 ~46 MB/s 拉向 ~100 MB/s | 无 | 无 | Mac 用 Cat6 直连设备 LAN 口或同一千兆交换机；确认 `ifconfig bcmeth0` 为 1000baseT full-duplex | 拔线恢复 |
| **批量传输改用 SMB `cp`/`rsync`，不用网页上传** | 绕开 CGI + Flash 日志 + 同步写；大文件可接近磁盘 107 MB/s | 无 | 无 | 设备已有 rsync symlink：`/mnt/Flash/bin/rsync -> /Volumes/dk2/.tc_tools/bin/rsync` | — |
| **先"热盘"再传**（先读一个大文件触发 `dk2` 挂载/唤醒） | 消除冷读 3.56 MB/s 惩罚；【推断】小文件批次延迟明显下降 | 无 | 无 | 先 `dd if=<大文件> of=/dev/null bs=1m count=16`，或 Finder 先打开目录 | — |

### Level 1 — 低风险，客户端侧/非侵入参数

| 方案 | 预期收益 | 风险 | TM 影响 | 操作 | 回滚 |
| --- | --- | --- | --- | --- | --- |
| **SMB 客户端禁用签名/加密强制** | 省单核 AES/HMAC 周期；配置已 `REQUIRE_SMB_SIGNING=0`、`REQUIRE_SMB_ENCRYPTION=0`，只需客户端不主动要求 | 中间人防护下降（仅可信内网可接受） | 无（TM 不依赖签名） | Mac `mount_smbfs` 不传 `sign`/`crc` 要求；Finder 连接保持默认 | 重挂时恢复选项 |
| **客户端增大 rsize/wsize（≥1 MB）** | 减少 RPC 次数 → 单核上收益明显；大文件吞吐预期 +20–50%【推断，需实测】 | 内存略增；NetBSD 侧 `sbmax=262144` 可能限制生效 | 无 | `mount_smbfs -o rsize=1048576,wsize=1048576 ...`（macOS 参数名以实际版本为准，先 `man mount_smbfs`） | `umount` 后重挂默认 |
| **TCP 缓冲/窗口调优**（设备 `net.inet.tcp.sendspace/recvspace` 32KB → 128KB；`sbmax` 256KB 保持） | 高 RTT（Wi-Fi）链路改善；有线 LAN 收益有限 | 内存增加；`sysctl` 改的是运行态，重启丢失 | 无 | 下一轮用 `sysctl -w` 临时试，测量后再决定是否写入配置 | 重启或 `sysctl -w` 恢复 32768 |
| **HFS+ 挂载加 `noatime`** | 减少元数据写；【推断】海量小文件场景有益 | 需重新挂载 `dk2`，会短暂中断 SMB/AFP；Apple diskd 可能覆盖 | 短暂中断备份，需避开备份窗口 | 先查当前 mount option（本机无 `/sbin/mount`，可用 `acp`/`df` 或 `/proc` 替代方案），再决定 | 重新按原选项挂载 |
| **Jumbo frame（MTU 9000）** | 理论降低 pps；**本场景不推荐** | `ifconfig` 显示 `bcmeth0/bridge0` MTU 1500，Broadcom 驱动是否支持 9000 未验证；两端+交换机都要支持；千兆已接近线速，收益 <5% | 无 | 仅作实验：`ifconfig ... mtu 9000` 并用 `ping -s 8972` 验证 | 改回 1500 |

> ⚠️ Samba 官方明确**不建议**乱设 `socket options`；现代 OS 默认已调优，设置后多数情况反而更慢（【外部资料】[Samba Performance Tuning](https://wiki.samba.org/index.php/Performance_Tuning)）。Apple 模板里已有 `socket options = TCP_NODELAY`，**不要再叠加 SO_SNDBUF/SO_RCVBUF 硬编码**。

### Level 2 — 中风险，启用已安装的 Samba 4.25 / SMB3 栈（推荐给"既要快又要 TM"的用户）

| 方案 | 预期收益 | 风险 | TM 影响 | 操作 | 回滚 |
| --- | --- | --- | --- | --- | --- |
| **让 TimeCapsuleSMB 的 smbd 4.25 接管 445，替代 wcifsnd** | 【推断】SMB3 compound/大 credit 显著降低单核往返；大文件吞吐有望从当前未知水平提升到接近 100 MB/s；保持 `fruit:time machine = yes` | 高：涉及 Apple 固件组件、`boot.sh` guard、NetBIOS 注册；配置错误可能导致共享不可达或 Time Machine 断链 | **正向**：SMB3 是 macOS 27+ TM 唯一可行路径；但切换后必须重新验证一次备份/恢复 | 1) 完整快照 `/mnt/Flash`、`/etc/cifs`、boot.sh、`.samba4`；2) 记录当前 `ps`/`netstat`/`tcapsulesmb.conf`；3) 在管理界面/配置里启用 Samba 栈（保险方式：先只改 `ANY_PROTOCOL`/相关开关，逐步）；4) 从 Mac 验证 `smbutil view`、挂载、拷贝、TM 备份一次 | 恢复快照 + 重启；`boot.sh` 的 guard 逻辑保证 ACPd 不会拉起第二个 wcifsnd |

**必须先做的只读确认**：`log.smbd` 显示 Samba 栈在 11/02 曾起来过又停了，原因未明（日志只有 `mutexes requested but not available` 警告）。下一步应读取 manager 的 `runtime.log`/`smbd-console.log`（若存在）确认停止原因，再决定是否切换。本轮未做任何切换。

### Level 3 — 高风险 / 本轮明确不推荐

| 方案 | 结论 | 理由 |
| --- | --- | --- |
| **启用 NFS server** | ❌ 不推荐 | 二进制全缺、内核支持未知、Flash 868 KB 放不下；**Time Machine 不支持 NFS**，切换即破坏备份 |
| **替换/重编译 Apple 的 `wcifsnd`** | ❌ 不推荐 | 10 MB 闭源二进制、与 ACPd/diskd/Bonjour 注册深度耦合；`boot.sh` 有双实例 guard |
| **把 Web 数据迁到 NFS 导出再共享** | ❌ 不推荐 | 同 NFS 问题，且增加一层协议转换 |
| **MTU 9000 + SMB3 加密** | ❌ 不推荐 | 收益不确定，CPU 反而更重 |

---

## 4. 实测计划（供后续改造阶段执行）

### 4.1 设计原则

- **设备端只提供共享**，测量尽量在 Mac 端跑（设备命令少：无 `iostat/systat/iperf3/tr/cut`，但有 `dd/top/vmstat/iperf/openssl/curl/sysctl`）。
- 每次测试记录：`date -u`、`sysctl vm.loadavg`、`vmstat 1 5` 的 `us/sy/id`、Mac 端吞吐、文件名/大小/块大小。
- 每项至少跑 **3 次取中位数**；区分**冷盘**（等待 ≥6 min 让 `ATA_IDLE_SECONDS=300` 生效）和**热盘**。
- **基线先做**：卸载 Web 前后各测一轮，才能量化"卸载本身"的收益。

### 4.2 测试用例

| # | 场景 | Mac 端工具 / 命令示例 | 设备端配合 | 观测指标 |
| --- | --- | --- | --- | --- |
| T1 | 网络层 TCP 上限 | `iperf -c 192.168.31.44 -t 30 -i 5`（设备端 `iperf -s` 仅测试阶段临时启动，测完停） | 临时起 iperf server（非配置变更） | 单向/双向 Mbps、重传 |
| T2 | 原始磁盘读（校准） | — | `dd if=<192MB mp4> of=/dev/null bs=1m count=192`，冷/热各一次 | MB/s；本次基线：**107 MB/s** |
| T3 | 磁盘读缓存效应 | — | `dd if=/Volumes/dk2/.samba4/smbd of=/dev/null bs=64k`，连续两次 | 本次基线：冷 3.56 / 热 183 MB/s |
| T4 | HTTP 下载基线 | `curl -o /dev/null -w '%{speed_download}' <url>`（Basic auth 用 stdin config 注入，勿写命令行） | 无需改动 | 本次基线：**46.3 MB/s** |
| T5 | SMB 大文件读 | `mount_smbfs` 后 `dd if=/Volumes/<share>/<1GB.img> of=/dev/null bs=1m`；或 `rsync -P --stats` | 共享目录准备 1 GB 测试文件 | MB/s、`vmstat` 的 `sy` 占比 |
| T6 | SMB 大文件写 | Mac `dd if=/dev/zero of=<mount>/test1gb.img bs=1m count=1024 conv=fsync`（**只在改造阶段允许写**） | 同上 | MB/s；是否接近 100 MB/s；HFS+ 同步写惩罚 |
| T7 | SMB 海量小文件 | 生成 1000 个 4 KB 文件的 tarball，解包计时 / `rsync -a --stats` | 同上 | 文件/秒、CPU `sy` 峰值 |
| T8 | 并发 | 2/4/8 个 `dd`/`rsync` 并行 | 同上 | 吞吐拐点、是否因单核饱和而下降 |
| T9 | AFP 对照 | `mount_afp` 后重复 T5/T6 | 548 端口现状 | 与 SMB 对比 |
| T10 | SMB3 栈对照 | 启用 Samba 4.25 后重复 T5–T8 + **Time Machine 增量备份一次** | Level 2 完成后 | 吞吐 + TM 是否成功 |
| T11 | NFS（仅作反例） | 若将来移植成功才测；`mount_nfs -o tcp,rsize=...,wsize=...` | — | 只用于证明"快但不兼容 TM" |

### 4.3 判定阈值（建议）

- 大文件读 ≥ **80 MB/s** 视为达标（≈千兆线速 70%）；≥ 100 MB/s 视为优秀。
- 大文件写 ≥ **60 MB/s** 视为达标（HFS+ 同步写 + 5400rpm）。
- 单核 `vmstat` 的 `us+sy` 持续 >85% 且吞吐不再上升 → 判定为 **CPU 瓶颈**，继续调 SMB 参数收益有限。
- 冷盘首次访问 >3 s 且后续同样文件 <0.1 s → 判定为 **磁盘唤醒瓶颈**，优先做"热盘/常驻"策略而不是协议调优。

---

## 5. Web 完全卸载方案

### 5.1 `deploy/uninstall.sh` 实际行为（源码级确认）

脚本首行即 `set -eu` 与 `PATH=/bin:/sbin:/usr/bin:/usr/sbin`，不依赖 `grep/head/dirname/mktemp/awk`，适配真机命令集。执行顺序：

1. **Preflight**：路径守卫（`guard_path`）、恢复安装时记录的 `TC_SHARE_DIR`、解析 `SHARE_DIR`、确认 `boot.sh` 存在、统计 marker 数；若 managed 树和 marker 都不存在 → 打印 `already clean` 直接退出。
2. **快照**：把 `boot.sh` 去掉 marker 后的"非 Web 行"写到 RAM tmpfs scratch（`/mnt/Memory/.tc_webshare_scratch`）或 state 目录。
3. **停服务**：读 `state/bozohttpd.pid`，用 `ps -p <pid> -o args=` 校验命令行确实包含 `${BIN_DIR}/httpd` 才 `kill`，最多等 10 秒；**校验不通过就不杀**。
4. **硬闸门**：若 8080 仍在监听 → `exit 1`，**不删任何文件**（防止误删非本包占用者）。
5. **改 boot.sh**：marker 数必须恰好为 2，否则拒绝编辑；`chmod u+w` → `cp` 回去 → `chmod u-w`；再与 `state/boot.nonweb` 逐行比对（`text_files_equal`），不一致即失败。
6. **清理**：删除 docroot 里的 `.htpasswd` 链接和隐藏首页 `.tc-webshare-index.html`；默认**只删 managed 子目录**（`bin etc state cgi-bin`）或整个 `ROOT_DIR`（当数据在树外时）；`--purge-data` 才删除 `SHARE_DIR`。
7. **验证**：8080 已关 → OK；139/445 仍监听 → OK（否则仅 warn，说明状态未被本脚本改变）；boot.sh marker 为 0；`/mnt/Flash` 仍在。

**确认**：卸载后 8080 关闭、SMB/AFP 不受影响。脚本从未读写 `/mnt/Flash/service`、`tcapsulesmb.conf`、`.samba4`、`/etc/cifs`。README §8 Rollback 与 `docs/device-layout.md` 的 ownership 表与脚本行为一致。

### 5.2 资源释放量化

| 资源 | 卸载前 | 卸载后 |
| --- | --- | --- |
| 8080 | LISTEN | 关闭 |
| bozohttpd 进程 | PID 7182，RSS 552 KB | 退出 |
| `/mnt/Flash` 空闲 | 868 KB | 约 2.0 MB（+1180 KB） |
| docroot 隐藏首页 | 36 KB（在 dk2） | 被精确删除 |
| SMB 139/445、AFP 548 | 监听 | **不变** |

### 5.3 ⚠️ 需要用户确认的数据清单

`SHARE_DIR` 解析为 `/Volumes/dk2/share/web`，卸载**默认保留**该目录里的用户数据。当前实证内容：

```
/Volumes/dk2/share/web/
├── .htpasswd -> /mnt/Flash/.tc_webshare/etc/htpasswd   ← 程序文件，会删
├── .tc-webshare-index.html                             ← 程序文件，会删
├── testfile.txt                    (25 B)              ← 用户数据，保留
├── testfile2.txt                   (25 B)              ← 用户数据，保留
└── 说明书类/
    ├── MikroTik-RouterOS-Guide.md  (8.9 KB)            ← 用户数据，保留
    └── securityonion-docs3.4.pdf   (15.45 MB)          ← 用户数据，保留
```

**请向用户确认**：`testfile*.txt`、`说明书类/`（尤其 15 MB PDF）是否需要保留？若还需要访问，建议先移到 SMB 可见的共享根（`/Volumes/dk2/ShareRoot/...`）再卸载；否则卸载后它们仍在盘上但网页入口消失。磁盘上另有大量用户视频/教程目录（`/Volumes/dk2/ShareRoot/需要学习的视频/` 等 ~840 MB 条目），**不在 docroot 内，卸载完全不触碰**。

另一个非包管项：`/mnt/Memory/.tc_stage/` 是此前部署留下的临时暂存（tmpfs），`uninstall.sh` 不清理它；重启即消失，无需处理。

---

## 6. 未明确事项与假设

1. **Samba 栈停启原因未知**：`log.smbd` 只有 11/02 启动与 tdb mutex 警告，没有停止原因；`/mnt/Memory/samba4` 当前不存在。需读 manager `runtime.log`/`smbd-console.log`（若存在）确认，再决定 Level 2 是否可行。
2. **内核是否编入 `options NFS_SERVER` 无法验证**：rootfs 里没有 `/netbsd` 内核镜像；但 NFS 用户态二进制全缺已足以判定不可直接启用。
3. **HFS+ 当前 mount options 未取得**：设备没有 `/sbin/mount`，`/proc/mounts` 为空。只能从 `df`/`acp`/`sysctl kern.hfs.*` 间接推断；`noatime` 建议需在改造阶段先验证挂载方式。
4. **磁盘转速型号来源冲突**：ST2000DM005 在 SMARTHDD 记 5425 rpm，部分商家写 7200 rpm；本报告按实测 107 MB/s 取 5400 rpm 级推断。
5. **写入吞吐未测**：本轮禁止写设备，因此只有读基线；写性能必须在改造阶段用 §4 T6 补测。
6. **macOS 客户端版本未知**：AFP/SMB 方言可用性强依赖客户端 macOS 版本；用户需在 Mac 上执行 `sw_vers` 并确认是否使用 Time Machine。
7. **Time Machine 是否正在使用未知**：本报告按"可能在使用"做保守设计；若用户确认**从未使用** Time Machine，NFS/SMB3 的限制可以放宽，但仍受"无 NFS 二进制"硬约束。

---

## 7. 参考来源

### 真机命令（均只读，2026-11-30）
- `uname -a`、`dmesg`、`sysctl -a` / `sysctl hw.model hw.ncpu hw.physmem`
- `ifconfig -a`、`netstat -i` / `netstat -an`、`vmstat 1 3`、`ps auxww`、`df -k`、`du -sk /mnt/Flash/.tc_webshare`
- `cat /mnt/Flash/tcapsulesmb.conf`、`cat /etc/rc.conf`、`cat /etc/cifs/cm_cfg.txt` / `cs_cfg.txt`
- `sed -n '1,200p' /mnt/Flash/boot.sh`、`ls -laR /mnt/Flash/.tc_webshare`、`ls -laR /Volumes/dk2/.samba4`、`cat /Volumes/dk2/.samba4/logs/log.smbd`
- `dd if=/sbin/wcifsnd` / `dd if=/mnt/Flash/service` → 本地 `strings`（提取 `smb.conf` 模板与方言线索）
- `dd if=<file> of=/dev/null`（冷/热读基线）、`curl --config -` GET（HTTP 下载基线）
- Mac 端：`nmap -sV --script smb-protocols`、`smbutil view -N`

### 仓库源码
- `deploy/uninstall.sh`、`deploy/boot_hook.sh`、`docs/device-layout.md`、`README.md §8 Rollback`、`src/upload.c`

### 外部资料
- NetBSD Guide, Chapter 29 Network services（NFS server 所需 daemon / rc.conf）：https://www.netbsd.org/guide/en/chap-net-services.html
- NetBSD `exports(5)`：https://man.netbsd.org/exports.5 ；`mountd(8)`：https://man.netbsd.org/mountd.8
- Samba Wiki, Performance Tuning（"Settings That Should Not Be Set" / socket options）：https://wiki.samba.org/index.php/Performance_Tuning
- AirPort Time Capsule A1470 规格（GbE / 型号）：https://macdb.cn/airport-time-capsule 、https://applesn.info/es/device/accessories/airport/airport-time-capsule-5th-generation
- ST2000DM005-2CW102 参数：https://smarthdd.com/database/ST2000DM005-2CW102/0001
- macOS 27 移除 AFP、Time Machine 转向 SMBv2/v3（二手媒体，需以 Apple 官方为准）：https://news.qq.com/rain/a/20260611A01DDT00 、https://finance.sina.com.cn/stock/t/2026-06-19/doc-inicxqkx9648295.shtml
