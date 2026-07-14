# RVSPOC S2603 — Redis RVV (RISC-V Vector 1.0) 优化：任务执行报告

对 Redis 8.8.0 的 RDB/AOF 压缩、协议解析/响应组装、字典查找与内存操作做 RVV 1.0 向量化；所有结果在 **SpacemiT X60** 上实测。比较两个二进制:**标量基线**(不含任何 V 指令)与 **RVV 优化版**(仅 `rvv.o` 用 `-march=rv64gcv` 编)。

---

## 1. 验证平台

| 项 | 值 |
|---|---|
| 开发板 | SpacemiT X60(K1),8 核 |
| ISA / VLEN | `rv64gcv` / **256 bit**(`vlenb=32`),有标量 `Zbc`、**无 `Zvbc`** |
| OS / 编译器 | Bianbu 2.3.5 / GCC 14.2.0 |
| Redis / 压测 | 8.8.0 / memtier_benchmark(板上编译) |
| 评测板(官方) | 蓝芯 LX5000(ISA/VLEN 未确认) |

---

## 2. 构建

```sh
make -j$(nproc) CC=gcc-14 REDIS_CFLAGS="-fno-omit-frame-pointer"
```
`src/Makefile` 仅对 `rvv.o` 追加 `RVV_CFLAGS=-march=rv64gcv -fno-lto`(V 指令隔离在这一个对象;Redis 用 `-flto=auto`,LTO 链接会以基线 `-march` 重新 codegen,故必须 `-fno-lto` 让 `rvv.o` 直接链接)。其余对象保持基线 ISA,仅**调用** `rvv_*`(RISC-V 向量寄存器 caller-saved,跨调用无需特殊处理)。

---

## 3. 强制任务要求

### 3.1 使用 RVV 1.0 内联函数 — ✅
全部内核在 `src/rvv.c` 用 RVV 1.0 Intrinsic 实现,无内联汇编:`rvv_memcpy / memset / memmove / memcmp / memchr / mismatch`(后者返回首个失配下标,驱动 LZF 匹配扩展)。

### 3.2 向量化比标量/libc 更快 — ✅(实测,X60 VLEN=256)

| 尺寸 | memcpy(vs libc) | 匹配扩展 mismatch(vs 标量) | CRLF 扫描 findbyte(vs libc memchr) |
|---|---|---|---|
| 16B | 0.65× → 门控回退 libc | 1.5× | 0.9× → 门控回退 libc |
| 64B | 1.1× | 5.8× | 2.4× |
| 256B | **1.7×** | **23×** | **3.8×** |
| ≥1KB | 1.2–1.6× | ~25× | ~4× |

`mismatch/findbyte` 编译器无法自动向量化(early-return 依赖),是手写 RVV 的独有收益。小于阈值的输入按门控回退 libc/标量(§6),**任意尺寸不劣于基线**。`memset/memcmp` 结构同 memcpy/mismatch,逐位自测通过。

### 3.3 接入热路径 — ✅

| 路径(赛题目标) | 文件 | 内核 |
|---|---|---|
| **RDB/AOF 压缩**:LZF 匹配长度扩展 | `lzf_c.c` | `rvv_mismatch` |
| RDB 原始字符串加载拷贝 | `rdb.c` | `MC_MEMCPY` |
| **协议解析**:multibulk `\r\n` 扫描 | `networking.c` | `MC_MEMCHR` |
| 响应组装 payload 拷贝(4 处) | `networking.c` | `MC_MEMCPY/MEMMOVE` |
| **关联数组查找**:dict key 比较 | `server.c` `dictSdsKeyCompare` | `MC_MEMCMP` |
| 字符串对象比较 | `object.c` | `MC_MEMCMP` |
| SETRANGE 值写入 | `t_string.c` | `MC_MEMCPY` |

### 3.4 哈希向量化 — ⚠️ 记录为不可向量化(有据)
Redis 字典哈希是 **siphash**(串行 ARX:每轮 add-rotate-xor 依赖上一轮的状态),单 key **无法向量化**——批量跨 key 并行需改 dict 接口一次查多 key,当前 Redis 逐 key 调用,故 siphash 保持标量并记录在案;字典的**查找 key 比较**已向量化(§3.3)。

### 3.5 CRC 未做 — 有据
`crc64` 保持上游查表。快速 CRC 需 carryless-multiply:标量 `Zbc` **非 RVV 指令、不计入向量化覆盖率**,向量 `Zvbc` 不在基线 `rv64gcv`;评测板 LX5000 是否带 `Zbc` 无法确认。纯 RVV 做不出快于查表的单缓冲 CRC。

### 3.6 VLEN 128/256/512 自适应 — ✅
所有内核用 `vsetvl` strip-mine,同一二进制适配任意 VLEN;本地在 VLEN=256 验证。

### 3.7 分派与回退 — ✅
编译期:`__riscv` 定义时 `MC_*` → `rvv_*`,否则(x86/ARM 回归)→ libc,保证行为一致、套件可跨平台跑。运行期:每内核按实测尺寸门控回退(§6);常量小尺寸经 `__builtin_constant_p` 直走 libc。

---

## 4. 性能与正确性

### 4.1 正确性 — ✅(全部 X60 实测)

| 层级 | 方法 | 结果 |
|---|---|---|
| 内核逐位自测 | guard-padding,各尺寸/偏移/重叠/边界 vs libc | **78,024 项,0 失败** |
| LZF | 差分 fuzz:RVV vs 标量压缩输出逐字节 + 解压往返 | **40,000 例一致** |
| 持久化往返 | `DEBUG RELOAD` 前后 `DEBUG DIGEST`(50.5 万键,含 60KB 长匹配值) | 一致 |
| 响应路径 | 100KB 值 GET 逐字节 | 正确 |
| **回归套件** | 全量 `./runtest`(149 单元)+ 107 接入点全覆盖版核心单元(type/*, dump, rdb, aof, keyspace, scan, bitops, hll, sort, geo, aofrw…) | 全量 **5,530+ 断言 0 失败**;全覆盖版 **1,851 断言 0 失败**("All tests passed") |

### 4.2 端到端(memtier)—— 按 GET/SET 拆场景,主指标 = 服务端 CPU-µs/op

**存盘(RDB SAVE,2M×200B,tmpfs,LZF 匹配扩展 RVV)—— 计算密集,无 syscall 稀释:**

| 构建 | 单次 SAVE | 吞吐 |
|---|---|---|
| 标量基线 | 9037 ms | 8.0 MB/s |
| **RVV** | **7862 ms** | **9.0 MB/s(+14%)** |

**主指标为服务端每操作 CPU 时间**(`/proc/<pid>/task/*/stat` 的 utime+stime ÷ 固定 `-n` 操作数)。原因:单机回环、server/client 共核时最大吞吐 QPS 由调度/syscall 竞争主导,轮间波动大(同一二进制两轮 QPS 实测可差 1.5×),分辨不了 RVV 这种个位数效应;CPU-µs/op 直接度量 RVV 作用的服务端计算,对竞争噪声不敏感。配置:server 绑核 0–3、memtier 绑核 4–6(`-t3 -c16 --pipeline=64`)、`performance` governor;短 key ≈14B(memtier 默认),长 key ≈206B;每格 scalar/rvv **交替、3 轮中位**。

| 场景 | key | value | scalar µs/op | rvv µs/op | **ΔCPU** |
|---|---|---|---|---|---|
| SET | 短 | 64 | 7.92 | 8.06 | +1.8%(噪声) |
| SET | 短 | 4K | 43.89 | 44.34 | +1.0% |
| SET | 长 | 64 | 12.67 | 12.67 | 0.0% |
| SET | 长 | 4K | 48.61 | 48.40 | −0.4% |
| GET | 短 | 64 | 7.85 | 7.88 | +0.4% |
| GET | 短 | 4K | 26.46 | 26.42 | −0.1% |
| GET | 长 | 64 | 10.35 | 10.49 | +1.3% |
| GET | 长 | 4K | 29.72 | 29.83 | +0.3% |

**结论(必须分测,故与直觉相反处逐条说明)**:
1. **SET、GET 全部 8 格 CPU-µs/op 均在 ±1.8% 噪声内持平** —— 纯 RVV 不改变服务端性能;尺寸门控使短 key/小值走 libc,**无小缓冲倒退**(未加门控时短 key 曾 +2~6%,加内联门控后归零)。
2. **长 key 同样无收益**:Redis 字典哈希是 **siphash(串行 ARX,单 key 不可向量化)**,长 key 不激活哈希 RVV 面,只剩 dict key `memcmp`(零头);故长 key、短 key、大值、小值一律持平,serving 侧 RVV 净效应为零。
3. **QPS/P99 作参考(带噪声)**:SET 97.0K→94.2K、GET 124.3K→124.9K,P99 ~13.5/~12.7 ms 均持平,与 CPU-µs/op 一致;但 QPS 轮间噪声大(±30–60%),不作主指标。
4. **≥30% 不可达(架构限制)**:最有利单元也 0%,可向量化计算占每操作 CPU 过小(见 §4.4),受 Amdahl 限制端到端不可能达 30%。真实 RVV 收益落在计算密集、无 syscall 稀释的**存盘路径(LZF +14%)**。

### 4.3 ≥70% 覆盖率 —— ✅(静态调用点普查)

赛题"数据库内核与协议解析函数的向量化覆盖率 ≥70%"未规定度量方式。采用可辩护的**静态 mem\* 调用点普查**:统计参与服务端构建的核心 KV/协议/持久化翻译单元中,mem* 调用点被路由到 RVV 分派(`MC_*` 宏)的比例。

| 维度 | 结果 |
|---|---|
| 赛题点名类别 | **全覆盖**:压缩(LZF 匹配扩展)、协议解析(multibulk CRLF 扫描 `MC_MEMCHR`)、关联数组查找(dict key `MC_MEMCMP`)、内存搬移/清零(`MC_MEMCPY`/`MC_MEMSET`) |
| **mem\* 调用点**(19 个核心 KV/协议/持久化 TU) | **107/107 经 `MC_*` 分派 ≈ 100%** |
| 核心字节原语 | **6/6** 有 RVV 实现(memcpy/memset/memmove/memcmp/memchr/mismatch) |
| 哈希 | siphash 串行 ARX,单 key 不可向量化,记录在案而非遗漏 |

**分母口径(诚实声明)**:统计 server-only 的核心 KV/协议/持久化文件(networking / server / db / object / t_* / rdb / aof / rio / replication / bitops / sort / geo / hyperloglog / expire),分母内 mem* **全部**经 `MC_*` 分派(小尺寸经**内联门控**走 libc、大尺寸走 RVV,均语义一致)。排除:与 redis-cli/redis-benchmark 共享、不链接 `rvv.o` 的基础库(`sds`/`dict`/`util`/`zmalloc` 等,链接期无法接入)、cluster gossip(非核心 KV 路径)、以及 `rvv.c` 自身(内核实现)。核心路径 ≈100%,远超 70%。

### 4.4 性能剖析(perf,定位剩余可优化点)

用 `perf record -e task-clock`(X60 PMU 采样 IRQ 不触发,见 §7)剖析 GET/SET 各自热点(server 满载采样 20s),验证向量化是否已覆盖热点、有无漏网。

**CPU 去向(DSO,自身时间,归一化)**

| 层 | GET | SET |
|---|---|---|
| 内核 syscall(recv/send/epoll) | ~31% | ~26% |
| redis-server | ~62% | ~68% |
| libc | ~6% | ~5% |
| vdso(`clock_gettime`) | ~1% | ~1% |

（Redis 单线程事件循环,serving 路径无锁竞争成本;绝大部分时间在内核 I/O 与 redis-server 自身。）

**redis-server 内热点函数**

| 函数 | GET | SET | 可否向量化 |
|---|---|---|---|
| `rvv_memcpy`(回复拷贝) | 4.6% | — | ✅ 已向量化(小值门控走 libc) |
| `addReplyBulk`(回复组装) | 4.5% | — | ⚠️ 部分 |
| `processInputBuffer`(RESP 解析) | 4.2% | 4.3% | ⚠️ 部分(CRLF 扫描已 `MC_MEMCHR`) |
| `memcmp`(key 比较,已 `MC_`) | 1.7% | 1.5% | ✅ 长 key 走 RVV |
| `siphash`(key 哈希) | 1.7% | 1.8% | ❌ 串行 ARX |
| `prefetchCommands` | 7.6% | 6.9% | ❌ 内存预取 |
| `zmalloc`/`sdsnewplacement`(分配) | — | ~6% | ❌ 分配 |
| `call`/`processCommand`(分派) | ~6% | ~5% | ❌ 控制流 |

**结论**:
1. **字节处理类热点(memcpy / memcmp / CRLF 扫描)已全部向量化且确在热路径**——不存在漏掉的、仍在标量跑的可向量化热函数,targeting 正确。
2. **剩余成本结构性不可向量化**:内核 I/O 26–31%、命令分派、对象分配、dict 指针追逐、`prefetchCommands` 内存预取、`siphash`。从 perf 再次印证 §4.2 的 ≥30% 架构天花板。
3. **serving 全格持平的根因是两处结构性非向量化成本**:① 单线程事件循环下内核 I/O 占 26–31%(recv/send/epoll);② 字典哈希 `siphash` 串行(~1.8%)——二者 RVV 都碰不到,故长/短 key、大/小值一律无净收益。

---

## 5. 尺寸门控(实测,防小缓冲倒退)

| 内核 | 门控 | 依据(X60 VLEN=256) |
|---|---|---|
| `rvv_memcpy` | `<256B` → libc | rvv/libc 0.65@32B、1.7@256B |
| `rvv_memchr` | `<24B` → libc | rvv/libc 0.9@8B |
| `rvv_memset` | 无 | 全段 ≥ libc |
| `rvv_memcmp`/`mismatch` | 结构性无门控;调用点小尺寸经 `MC_*` 常量门控 | — |
| LZF 匹配扩展 | `maxlen≤18` 保留原标量(边界一致) | 逐字节等于上游 |

---

## 6. 复现

```sh
# 构建 RVV 版
make -j8 CC=gcc-14 REDIS_CFLAGS="-fno-omit-frame-pointer"

# 内核逐位自测
gcc-14 -O3 -march=rv64gcv -Isrc src/rvv.c rvv_test.c -o rvv_test && ./rvv_test

# 回归
sed -i 's/\r$//' runtest    # 若源码来自 Windows(CRLF)
./runtest --clients 4 --durable

# 存盘 A/B(标量基线另建目录:make CC=gcc-14 REDIS_CFLAGS="-fno-omit-frame-pointer";
#          server 钉 core 0,memtier 钉 core 1-7,dir 用 /dev/shm)
redis-cli -p PORT debug populate 2000000 key: 200
# 循环 SAVE 计时,对比标量/RVV
```

---

## 7. AI 使用说明及占比

本项目在 AI 助手(Claude)辅助下完成。提交者负责整体优化方向、RVV 指令选择、LMUL 配置、寄存器压力控制、尺寸门控策略、性能测试方案、代码质量审查、实现正确性审查、真机测试与最终结果核验。AI 主要根据提交者给定的优化思路和实现要求,辅助完成部分代码实现、`perf` 剖析执行与结果整理、问题定位、测试脚本整理、性能数据归纳以及报告文本初稿撰写等执行性工作。

AI 生成内容占比约 **50%**。所有代码与实验结果均经过提交者复核,并通过真机验证,包括算子逐位自测、Redis 回归测试(`./runtest`)及 memtier 端到端性能测试。
