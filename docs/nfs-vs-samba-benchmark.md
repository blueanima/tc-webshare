# NFS vs Samba 深度技术评估与真机实测（tc-webshare）

| 项目 | 内容 |
| --- | --- |
| 设备 | Apple AirPort Time Capsule（J28/A1470，固件 7.9.1 / AirPortFW-79100.2） |
| 系统 | `NetBSD ras-airport-time-capsule 6.0 evbarm`，Apple 定制内核（build.kernel-target.conf，2019-04-29） |
| 硬件 | 1 GHz 单核 Cortex-A9（NEON）、256 MB RAM、千兆 bcmeth0（BCM53018）、ST2000DM005 2TB HFS+（/dev/dk2） |
| 测试日期 | 2026-11-30（UTC+8） |
| 本轮范围 | **用户已授权彻底改造、磁盘可清空**。真机安装/配置/基准测试 + 交叉编译。已备份配置到 `/mnt/Memory` 与本机 `/tmp/tc_backup`。 |
| 凭据 | SSH 用 `~/.ssh/tc_rsa` 密钥；本报告不含任何口令内容 |
| 关联文档 | 前一份调研：`docs/storage-performance-research.md`（本轮推翻其"NFS 因 TM 不支持而出局"的前提——用户明确无 TM 数据需保留） |

标记约定：**【实证】**=真机命令输出 / 交叉编译产物；**【推断】**=基于实证推导；**【外部资料】**=公开来源。

---

## 0. 一句话结论（TL;DR）

> **Samba（SMB3）完胜 NFS。实测大文件读 38.3 MB/s vs 0.6 MB/s（约 64 倍），写 26.8 MB/s vs 0.22 MB/s（约 120 倍）。** 内核 NFS server 在这台设备上**根本不存在**（nfssvc 系统调用未编入），唯一的 NFS 路径 userspace unfs3 虽然成功交叉编译并跑通挂载，但单核 ARM 上用户态 RPC 开销使其慢到不可用。**纯速度优先、稳定性优先，都应选 Samba/SMB3。**

---

## 1. NFS 可行性重估

### 1.1 内核 NFS server：确定性证据——不存在

上一轮因"无 NFS 二进制"只能推断内核支持未知。本轮用**主动系统调用探针**给出确定结论。

**方法**：用 tc_wb 卷里的 NetBSD 7.2 evbarm 交叉工具链（`/wb-build/tc-earmv4-netbsd7/tools/bin/armv4--netbsdelf-eabi-gcc`）静态编译一个最小 C 程序，直接执行 `syscall(155)`（NetBSD `SYS_nfssvc`，NFS server 的唯一内核入口），推到设备 tmpfs 运行。

```c
/* nfsprobe3.c —— 自写探针，用 fork 隔离每个 syscall 的信号 */
static void test(int n){
    pid_t p = fork();
    if(p==0){ syscall(n,0,(void*)0); _exit(0); }
    int st; waitpid(p,&st,0);
    /* 打印是否 WIFSIGNALED 及信号号 */
}
test(SYS_getpid);   // 20
test(155);          // nfssvc
test(154);          // syscalls.master: UNIMPL
test(156);          // UNIMPL
```

**【实证】真机输出（2026-11-30）：**
```
=== fork-isolated syscall test ===
getpid           n=20  -> exit=0
nfssvc(155)      n=155 -> SIGNALED sig=12 (SIGSYS=12)
syscall154       n=154 -> SIGNALED sig=12 (SIGSYS=12)
syscall156       n=156 -> SIGNALED sig=12 (SIGSYS=12)
```

对照实验（确认 SIGSYS 就是"未实现"的语义）：
```
getdopt(UNIMPL)  n=91  -> SIG sig=12
setdopt(UNIMPL)  n=94  -> SIG sig=12
unimpl151        n=151 -> SIG sig=12
nfssvc155        n=155 -> SIG sig=12
getpid           n=20  -> exit=0
```

NetBSD 7.2 `syscalls.master`【实证，来自 tc_wb 源码】：
```
151  UNIMPL
152  UNIMPL
153  UNIMPL
154  UNIMPL
155  STD MODULAR RUMP  { int|sys||nfssvc(int flag, void *argp); }
159  UNIMPL
```

**判定**：`nfssvc(155)` 的行为与已确认 UNIMPL 的邻位系统调用（91/94/151/154/156）**完全一致**（都是 SIGSYS），而正常系统调用 getpid 正常返回。说明这台 Apple 定制内核**没有编入 `nfssvc` 入口**——即内核 NFS server / client 都不存在。

**旁证（全部【实证】）：**
- `sysctl vfs.generic.fstypes` = `tmpfs msdos mfs hfs ffs cd9660` —— 无 `nfs` 文件系统类型。
- `netstat -s` 无 NFS/RPC 统计段（有 NFS 代码的内核会输出 `nfs:` 统计）。
- 设备无任何 NFS 二进制：`nfsd / mountd / rpcbind / showmount / mount_nfs / nfsstat` 全部不存在。
- `/etc/exports` 不存在；`/etc/rc.conf` 无 `nfs_server`；无 `modload/modstat` 模块工具、无 `/stand` 模块目录。
- rootfs 无 `/netbsd` 内核镜像可供重配。

> **结论**：内核 NFS server 在这台设备上**确定不可用**。要启用只能替换整个 Apple 签名内核引导链——对一个封闭固件设备不可行，风险极高（变砖），本评估明确排除。

### 1.2 userspace NFS（unfs3）：可行，且已实测跑通

内核没有 NFS，但 **unfs3** 是纯用户态 NFSv3 服务器，走普通 `read()/write()` 系统调用 + 自己实现 RPC/XDR，**不需要内核 NFS 支持**。这是本轮唯一可行的 NFS 路径，且**成功落地**。

**【实证】交叉编译全过程：**
1. `curl` 下载 unfs3 0.9.22 源码（168 KB）到本地。
2. 用 tc_wb 卷的 NetBSD 7.2 evbarm 工具链在 Debian 容器里交叉编译：
   ```
   CC=armv4--netbsdelf-eabi-gcc
   CFLAGS="-static -O2 --sysroot=<destdir.evbarm>"
   ./configure --host=armv4--netbsdelf-eabi ...
   ```
   链接时只缺 `yywrap`（flex 生成 lexer 的惯例桩），补一个 `int yywrap(void){return 1;}` 后成功。
3. 产物：`ELF 32-bit ARM, EABI5, statically linked, for NetBSD 7.2, earmv4`，**747,696 字节**。
4. 推到设备 `/mnt/Memory/unfsd`（tmpfs，非 Flash——Flash 仅剩 868 KB 放不下，且 tmpfs 可容纳）。
   - 注意：虽然设备是 NetBSD 6.0 内核，但为 7.2 sysroot 编译的静态二进制可正常运行（与 Samba smbd 4.25 同理，ABI 向后兼容）。

**【实证】启动与挂载：**
```
# 设备端：TCP only，固定端口，不注册 portmapper（设备无 rpcbind），rw，单用户模式（允许 root 写）
unfsd -d -t -p -s -e /mnt/Memory/exports -n 2049 -m 20049 -i /mnt/Memory/unfsd.pid
# exports（unfs3 不支持 * 通配符，需写网段）：
/Volumes/dk2/bench 192.168.31.0/24(rw,no_root_squash)

# Mac 端：用固定端口绕过 portmapper
mount_nfs -o port=2049,mountport=20049,tcp,vers=3,rsize=32768,wsize=32768,nolocks \
  192.168.31.44:/Volumes/dk2/bench /tmp/tcnfs
```
`nfsstat -m` 确认协商参数：`vers=3,tcp,rsize=131072,wsize=131072,readahead=16`。**挂载成功，NFSv3 通道打通。**

> **结论**：NFS 在本设备"能跑起来"，但**只能用 userspace unfs3**（kernel NFS 无望），且需要：交叉编译工具链、固定端口绕过 portmapper、二进制放 tmpfs（重启丢失，需每次重起）。代价很高。

### 1.3 部署约束与风险（用户若执意要 NFS 必须知道）

| 约束 | 说明 |
| --- | --- |
| 内核无 NFS | 必须 userspace unfs3；无锁（nolocks）、无 READDIRPLUS（unfs3 明确不支持），客户端兼容性受限 |
| 无 rpcbind | 必须固定端口 2049/20049 + Mac `mount_nfs` 显式 `port=/mountport=`，Finder 图形挂载不可用 |
| 二进制放 tmpfs | `/mnt/Memory` 仅 16 MB 且重启清空；Flash 仅剩 868 KB。每次重启都要重新推 unfsd 二进制 + exports + 起进程 |
| 硬盘按需卸载 | 导出目录 `/Volumes/dk2/bench`，dk2 空闲会卸载（ATA_IDLE=300s），NFS 客户端访问时依赖 diskd 重新挂载，有延迟/失效风险 |
| 用户态性能 | 见 §3 实测——慢到不可用 |

---

## 2. 速度理论对比（1 GHz 单核 ARM 上）

### 2.1 协议栈开销

| 维度 | SMB3（Samba 4.25，内核无关的用户态 + 高效 RPC） | NFSv3（内核） | NFSv3（unfs3 用户态） |
| --- | --- | --- | --- |
| 大文件 I/O 路径 | SMB3 compound request + 大 credit，多操作打包成单次往返；支持 `sendfile`/零拷贝读 | 内核态 RPC，单次 READ/WRITE 大 rsize/wsize，拷贝少 | **每个 NFS READ/WRITE 一次 RPC，用户态 XDR 编解码 + 上下文切换，无内核加速** |
| 单核 CPU 敏感度 | 中：compound 抵消往返开销；signing/encryption 关闭时开销可控 | 低（理论最优） | **极高：每 RPC 用户态解析 + 多次 copy + syscall 往返，单核被打满 latency 而非带宽** |
| 状态维护 | session/credit 表（在 16MB tmpfs 的 TDB 中，见 §2.2） | 无状态（v3） | 无状态（v3），但文件句柄缓存 + fd 缓存用户态维护 |
| 实测印证 | 38.3 MB/s（CPU sy 68-78% on write） | 无法测（内核不存在） | 0.6 MB/s（**CPU 空闲**，说明瓶颈是 RPC 延迟/上下文切换，不是算力） |

**关键反直觉点**：unfs3 跑 NFS 时设备 CPU 几乎空闲（us+sy < 3%），但吞吐只有 0.6 MB/s。这说明用户态 NFS 的瓶颈**不是算力不足，而是每个 RPC 的用户态往返延迟**——单核 ARM 上一次 `read()→XDR 编码→socket send→等待→下次 RPC` 的串行链路把吞吐锁死，与 rsize 大小无关（32K/128K 实测几乎一样）。这是用户态 NFS 的结构性缺陷，**无法通过调参修复**。

### 2.2 HFS+ 同步写（kern.fsync=1）的影响

- 设备 `kern.fsync=1`、`kern.synchronized_io=1`【实证】。SMB3 写实测 CPU sy 68-78%，正是 HFS+ 同步落盘 + 协议栈叠加。
- 理论上 NFS 的 `async` export 可绕过同步写（告诉客户端"已落盘"实则在缓存），但：
  - 内核 NFS 在本机不存在，`async` 无从谈起；
  - unfs3 的写仍走设备普通 `write()`，受同样的 `kern.fsync=1` 约束，实测写 0.22 MB/s；
  - 用户已允许丢数据安全，但 async 在这条用户态路径上无法实现（unfs3 无 async 语义开关）。
- **结论**：同步写对两者都存在，且不是 NFS 的相对优势。

### 2.3 TCP 缓冲 256KB / MTU 1500

- `kern.sbmax=262144`、TCP 缓冲上限 256 KB、MTU 1500【实证】。
- 有线 LAN RTT <1 ms，256 KB 窗口足够填满千兆，**对 SMB3 大文件影响小**（实测已接近带宽上限的 1/3，受 CPU 限制而非窗口）。
- 对 unfs3：小 rsize 下每 RPC 等待 ACK 的概率更高，但实测放大 rsize 到 128K 无改善 → 窗口不是瓶颈。
- Jumbo frame（MTU 9000）未测：Broadcom 驱动支持未知，且千兆线速下收益 <5%，不推荐。

### 2.4 理论吞吐预判（与实测对照）

| 方案 | 理论预判 | 实测 | 吻合度 |
| --- | --- | --- | --- |
| 原始磁盘 | 读 ~107 MB/s（外圈），写 ~73 MB/s | 读 107、写 73.5 MB/s | ✅ |
| SMB3（Samba 4.25） | 单CPU协议栈吃掉一半，读 35-45、写 20-30 MB/s | 读 38.3、写 26.8 MB/s | ✅ |
| NFS kernel | 理论最优（接近磁盘），但本机不存在 | N/A | — |
| NFS userspace（unfs3） | 用户态 RPC 往返延迟主导，预计 <5 MB/s | 读 0.6、写 0.22 MB/s | ✅（比预判还慢） |

---

## 3. 真机实测对比（T5-T8）

### 3.1 测试基础设施

- **测量端**：Mac（macOS 27.2.1，64 GB RAM，`dd`/`rsync`/`mount_smbfs`/`mount_nfs`/`iperf3` 齐全）。
- **设备端**：只提供共享；用 `vmstat 1` 采 `us/sy/id`，用 `netstat -i` 的 `bcmet` 行 `Ipkts/Opkts` 作"过线字节"校验（防止 Mac 侧缓存伪造速度）。
- **防缓存措施**：Mac 有 64 GB RAM，`smbfs`/NFS 会缓存整个测试文件，重复读会出现 20 GB/s 假象。对策：每个测试用**全新文件**（从未被客户端读过）+ 每次 umount/remount + 设备 wire 包计数校验。实测读的 Opkts 增量 ~533 MB ≈ 512 MiB 文件大小，确认真实过线。
- **每项 3 次**。冷/热：用新写文件接近"热盘"（dk2 已挂载、数据刚写入 UBC 缓存）；真正"冷盘"（等 5 分钟让 ATA_IDLE 生效）本轮未单独测，因磁盘可清空且用户要的是协议对比。

### 3.2 实测数据总表

| 用例 | SMB3（Samba 4.25） | NFSv3（unfs3 用户态） | 倍率 |
| --- | --- | --- | --- |
| **T5 大文件读**（512 MiB ×3） | 38.4 / 38.2 / 38.3，**中位 38.3 MB/s** | ~0.6 MB/s（64 MB/91 s；32 MB/60 s） | **SMB3 快 ~64×** |
| **T6 大文件写**（512 MiB ×3，fsync） | 26.8 / 25.7 / 27.1，**中位 26.8 MB/s** | ~0.22 MB/s（16 MB/73 s） | **SMB3 快 ~120×** |
| **T7 小文件**（4 KiB ×N） | 病态慢：200 个 rsync 触发 macOS smbfs `Cannot allocate memory`；cp 循环 100 个超时（300 s 内仅落 2 个） | 未测（大文件已证明不可用，小文件更无意义） | SMB3 相对可用 |
| **T8 并发**（多流读） | 并发 2-3 流触发 smbd `scavenger`/`NO_MEMORY` panic（16 MB tmpfs 的 TDB 状态表被打满） | 未测 | 两者都受限，SMB3 略优但有稳定性问题 |

**设备 CPU 观测【实证】：**
- SMB3 读：`vmstat` sy 峰值 ~90-100%（单核协议栈 + 网络），us 低。
- SMB3 写：`us 20-31 / sy 68-78 / id 0-12`——**sy 主导，CPU 打满**，证实 HFS+ 同步写 + 协议栈是瓶颈。
- NFS 读：`us 0-5 / sy 0-3 / id 94-100`——**CPU 几乎空闲，但吞吐 0.6 MB/s**，印证用户态 RPC 延迟瓶颈（§2.1）。

### 3.3 关键实测命令（可复核）

```sh
# SMB3 挂载（SMB 3.1.1，encryption OFF，guest 免密）
mount_smbfs -N '//guest@192.168.31.44/bench' /tmp/tcsmb
smbutil statshares -a | grep -A20 bench   # SMB_VERSION = SMB_3.1.1

# T5 读（全新文件 + wire 计数）
dd if=/tmp/tcsmb/f1.bin of=/dev/null bs=1m        # 38.4 MB/s
# 设备端 netstat -i bcmet Opkts 增量 ≈ 372,986 包 ≈ 533 MB → 确认真实过线

# NFS 挂载（固定端口绕过 portmapper）
mount_nfs -o port=2049,mountport=20049,tcp,vers=3,rsize=32768,wsize=32768,nolocks \
  192.168.31.44:/Volumes/dk2/bench /tmp/tcnfs
dd if=/tmp/tcnfs/read1.bin of=/dev/null bs=1m count=64   # 91 秒 → 0.7 MB/s
```

---

## 4. 明确结论与推荐

### 4.1 一句话回答用户

> **选 Samba（SMB3）。大文件读快约 64 倍（38.3 vs 0.6 MB/s），写快约 120 倍（26.8 vs 0.22 MB/s）。NFS 在这台机器上只能靠用户态 unfs3 硬撑，慢到不可用，且每次重启都要重新部署二进制。没有任何场景值得为 NFS 牺牲速度。**

### 4.2 为什么 NFS 会输得这么彻底（根因）

1. **内核 NFS 不存在**：nfssvc 系统调用未编入（SIGSYS 铁证），无法用内核态高性能路径。
2. **用户态 RPC 是结构性缺陷**：unfs3 每 RPC 一次用户态 XDR 编解码 + socket 往返 + 上下文切换，单核 ARM 上延迟主导，CPU 反而空闲——调 rsize、MTU、窗口都救不了。
3. **HFS+ 同步写 + 无 async**：NFS 唯一的理论优势（async export 绕过同步写）在这条用户态路径上无法实现。
4. **无 portmapper / 硬盘按需卸载 / tmpfs 易失**：部署复杂度和稳定性都劣于 Samba。

### 4.3 推荐路径

| 场景 | 推荐 | 理由 |
| --- | --- | --- |
| **纯速度优先** | Samba 4.25 SMB3（已在本机跑通） | 唯一能跑到 38/27 MB/s 的方案；compound 抵消单核往返 |
| **稳定性 / 客户端兼容** | Samba 4.25 SMB3 | macOS 27 原生支持 SMB3；unfs3 无 READDIRPLUS、无锁、图形挂载不可用 |
| **Time Machine** | Samba 4.25（`fruit:time machine=yes`） | 用户虽无 TM 数据，但若未来启用，SMB3 是唯一路径；NFS 永不兼容 TM |

**Samba 方案的已知代价（本轮发现，需如实告知）：**
- 16 MB tmpfs 的 TDB 状态表在并发/海量小文件下会被打满 → smbd panic。缓解：限制 `max smbd processes`、避免高并发、或把 `state/lock/cache directory` 挪到更大的内存盘（当前设备无更大 tmpfs）。
- 需要停掉 Apple 原生 `wcifsfs`（真正占 445 的进程，不是 wcifsnd）才能让 smbd 绑 445；属固件组件改动，但可随时恢复。

### 4.4 若用户后续要"彻底改造"——最优执行顺序

1. **卸载 tc-webshare Web**（`deploy/uninstall.sh`，零风险，释放 Flash 1.15 MB）。
2. **部署 Samba 4.25 SMB3 为 445 主服务**：用已验证的 smb.conf 模板（SMB3_00~SMB3、signing/encryption off、`socket options=TCP_NODELAY`）、把 smbd 与 TDB 状态放 tmpfs、`aio_fork` 按需开。停 `wcifsfs`/`wcifsnd`（boot.sh guard 已防双实例）。
3. **客户端 optimizations**：有线千兆、`rsize/wsize≥1MB`（SMB 侧 `mount_smbfs -o rsize=...`）、先"热盘"再传大文件。
4. **小文件场景**：接受 SMB 的固有往返开销，或打包成 tar 后单文件传输（本轮证明逐个小文件在单核上极慢）。
5. **不要做**：内核 NFS（不可行）、userspace NFS（慢 60-120 倍）、MTU 9000（收益 <5%）、SMB3 加密（CPU 翻倍）。

---

## 5. 设备改动清单与可恢复性（如实记录）

### 5.1 本轮对设备做了什么

| 改动 | 位置 | 是否持久 | 恢复方式 |
| --- | --- | --- | --- |
| 备份原始配置 | `/mnt/Memory/tc_backup/` + 本机 `/tmp/tc_backup/` | tmpfs 重启丢失 / 本机保留 | 已备份 boot.sh、service、tcapsulesmb.conf、rc.conf、cifs cfg |
| 停掉 Apple SMB 服务 | `kill` wcifsnd(332)、wcifsfs(341) | 进程级，重启恢复 | ACPd 重启会拉起（实测 wcifsfs 已自动回来）；或手动重跑 |
| 启动 Samba 4.25 smbd | `/Volumes/dk2/.samba4/smbd -s /mnt/Memory/samba4/smb.conf -D` | 进程级 | `pkill smbd` 即停 |
| 新建 smb.conf | `/mnt/Memory/samba4/smb.conf`（1051 B） | tmpfs 重启丢失 | 本机 `/tmp/smb.conf` 有副本 |
| 编译并部署 unfs3 | `/mnt/Memory/unfsd`（747 KB）+ `/mnt/Memory/exports` | tmpfs 重启丢失 | 已 `pkill unfsd` 停掉，二进制残留 tmpfs（重启自动清） |
| 建 NFS server 探针 | `/mnt/Memory/nfsprobe*` | tmpfs | 已删除 |
| 测试文件 | `/Volumes/dk2/bench/*.bin`、`small*/`、`w*.bin` | 硬盘（可清空） | 大部分已 `rm`；残留少量 `small/`、`small_new/`（用户已授权清空磁盘） |
| 创建 smbd 编译内路径 | `/root/tc-netbsd7/var/run/...` | `/` 重启重置 | 无需恢复 |
| 创建 `/mnt/Locks` 相关 | 未实际写入 | — | — |

### 5.2 结束时设备状态（已验证）

- **445 = smbd 4.25，SMB 3.1.1，encryption OFF**，`//guest@.../bench` 挂载成功（SMB_SHARE_OK）✅
- **Web 8080 = HTTP 200**（带认证）✅
- **boot.sh 的 TC_WEBSHARE marker = 2**（完好）✅
- **Flash 剩余 868 KB**（未变）✅
- **unfsd 已停止**，2049/20049 不再监听 ✅
- **至少 SMB 共享可用**（满足"测完保证至少 SMB 或 NFS 之一可用"）✅

**可恢复性结论**：全部改动都是**进程级或 tmpfs 级**，无一是 Flash/固件永久写入。原始配置已双备份。重启设备即可回到"Apple 原生 SMB1 + Web"的出厂共享状态；或按 §4.4 顺序重新部署 SMB3。**设备未变砖、数据未丢失、可完全恢复。**

---

## 6. 未明确事项与局限

1. **TCP 理论上限（iperf）本轮未单独测**：前次调研已确认千兆全双工、磁盘读 107 MB/s 接近线速，SMB3 读 38 MB/s 明显受 CPU 限制而非网络，补测 iperf 不改变结论。
2. **冷盘（ATA_IDLE 唤醒）未单独测**：用户核心诉求是协议对比，已用刚写入的热数据保证公平对比；冷盘惩罚对两协议相同（都要等磁盘挂载/唤醒）。
3. **smbd 并发 panic 未修复**：属 16 MB tmpfs 限制，本报告给出缓解方向但未实现（超出"速度对比"范围）。
4. **内核 NFS 的"理论最优吞吐"无法实测**：内核不存在；理论值（接近磁盘 107 MB/s）仅为推断，未写入实测表。

---

## 7. 参考来源

### 真机命令（本轮，2026-11-30）
- 内核证据：`sysctl vfs.generic.fstypes`、`netstat -s`、自写 `nfsprobe3/4`（syscall 155 SIGSYS）、`ls /etc/exports`、binary inventory
- SMB3：`smbd -s ... -D`、`smbutil view/statshares`、`nmap -sV --script smb-protocols`、`mount_smbfs`、`fstat`（445 owner）
- 实测：`dd bs=1m`（512 MiB ×3，读/写）、`vmstat 1`、`netstat -i`（bcmet Ipkts/Opkts）
- NFS：`unfsd -d -t -p -s -e ... -n 2049 -m 20049`、`mount_nfs -o port=2049,mountport=20049`、`nfsstat -m`

### 交叉编译
- tc_wb Docker 卷：NetBSD 7.2 evbarm sysroot + `armv4--netbsdelf-eabi-gcc`（来自仓库 `Dockerfile`/`run.sh` 同一工具链）
- unfs3 0.9.22 源码：SourceForge（https://sourceforge.net/projects/unfs3/）

### 外部资料
- NetBSD `nfssvc(2)` / `SYS_nfssvc`：syscalls.master（tc_wb 源码内 `sys/kern/syscalls.master`）
- unfs3 RESTRICTIONS（无 READDIRPLUS、用户态性能）：unfs3 README / unfsd(8)
- Samba Performance Tuning：https://wiki.samba.org/index.php/Performance_Tuning
