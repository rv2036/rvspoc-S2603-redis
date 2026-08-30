# S2603 验证说明

## 1. 目标与边界

本项目以 Redis 8.8.0 为基线，目标是 RV64GCV/RVV 1.0 迁移。验证分为三类：

1. 语义正确性：协议、数据结构、持久化和 Vector Sets 结果与标量实现一致。
2. 迁移覆盖：正式函数分母的 RVV 路由覆盖率达到 70% 以上。
3. 性能：在指定验证平台以同一 workload 对比标量基线，报告 GET/SET QPS 与 P99。

QEMU 只用于正确性、VLEN 兼容性和无 V 回退检查，不用于性能结论。K1 是可用的 RV64GCV 迁移参考机，不能替代 LX5000 官方评分机。

## 2. 构建矩阵

### 标量

```sh
make -C src distclean
make -C src -j"$(nproc)" redis-server redis-cli redis-benchmark \
  MALLOC=libc BUILD_TLS=no OPT=-O3 CFLAGS="-march=rv64gc -mabi=lp64d"
```

### RVV 混合构建

```sh
make -C src distclean
env S2603_RVV_OBJ_MARCH=1 make -C src -j"$(nproc)" \
  redis-server redis-cli redis-benchmark MALLOC=libc BUILD_TLS=no OPT=-O3 \
  CFLAGS="-march=rv64gc -mabi=lp64d"
```

通用对象保持 `rv64gc`；`rvv_resp.o`、`rvv_mem.o`、`bitops.o`、`lzf_c.o`、`hyperloglog.o`、`hnsw_rvv.o` 和覆盖率对象按 `rv64gcv` 规则编译。编译器必须支持 `riscv_vector.h` 和 RVV 1.0 intrinsic。

## 3. 正确性检查

### QEMU

从仓库根目录执行以下命令。包装器负责镜像、缓存和结果目录，容器内脚本
显式接收源码根目录与本轮结果目录：

```powershell
$RunId = "qemu-required-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
powershell -ExecutionPolicy Bypass -File .\docs\config\local-qemu\scripts\run-required-checks.ps1 `
  -RunId $RunId
docker compose -f .\docs\config\local-qemu\compose.yaml run --rm --no-deps -T qemu-rvv `
  /bin/sh /source/docs/config/local-qemu/scripts/run-vfalse-matrix.sh `
  /source "/results/$RunId"
```

矩阵包含 VLEN 128/256/512、标量模式和 `v=false` 回退；目标单元为 protocol、bitops、hyperloglog，另含 LZF 压缩/解压逐字节差分。所有输出需记录编译器、QEMU CPU 参数和退出码。

#### 逐项结果记录

结果表与生产代码提交 `1c5c729821b3e270f40fb74e37cf2b2ad31b93c0` 绑定；`通过 (exit=0)` 表示对应原始记录成功，任何 `未归档` 都不计入通过。

| 变体 | VLEN/CPU | protocol | bitops | hyperloglog | LZF 差分 |
|---|---|---:|---:|---:|---:|
| 标量 `rv64gc` | 128 | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |
| RVV `rv64gcv` | 128 | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |
| RVV `rv64gcv` | 256 | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |
| RVV `rv64gcv` | 512 | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |
| 回退 | `QEMU_CPU=rv64,v=false` | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |
| ARM | `aarch64` QEMU user-mode | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |

ARM QEMU runner 显式跳过 `MEMORY USAGE - STRINGS`，原因是 user-mode 分配器低于上游内存下限；其余同广度回归和无 RVV 指令检查均为 `exit=0`。该环境例外单独记录，不折算为通过。

Vector Sets 定向检查使用现有 `modules/vector-sets/tests`：`large_scale.py` 验证 Top-50 召回，`filter_int.py` 验证 FILTER/FILTER-EF，`persistence.py` 验证 DEBUG RELOAD 前后结果，`q8_similarity.py`、`q8_vectorization.py` 和 `bin_vectorization.py` 验证量化距离与边界。HNSW 候选队列容量保持 `HNSW_MAX_CANDIDATES=256`；`q8_scale` 是进程内缓存，不写入序列化布局，加载时由量化范围重建。

### ARM

从仓库根目录生成源码包，再把源码包和结果目录作为脚本参数传入 ARM
容器：

```sh
SOURCE_PACKAGE="source-s2603.tar.gz"
ARM_RUN_ID="arm-$(date +%Y%m%d-%H%M%S)"
tar --exclude=.git --exclude=results --exclude="$SOURCE_PACKAGE" \
  -czf "$SOURCE_PACKAGE" .
docker compose -f docs/config/arm-qemu/compose.yaml run --rm --no-deps -T arm-cross \
  /bin/sh /source/docs/config/arm-qemu/scripts/run-arm-cross-regression.sh \
  "/source/$SOURCE_PACKAGE" "/results/$ARM_RUN_ID"
```

检查协议、位图、字符串、过期、键空间、RDB 等同广度回归，并确认 ARM 二进制没有 RVV 指令。

### 原生 RV64

原生 runner 生成标量与 RVV 两棵树，执行 target smoke、protocol、bitops、hyperloglog 目标测试；性能轮使用同一服务器、交错顺序和相同客户端参数。任何失败都保留完整 stdout、stderr、退出码和构建日志。

标量与 RVV 的构建目录、编译 flags 和进程实例相互独立；反汇编先确认标量不含 RVV 指令，再读取 RVV 结果。超时、资源跳过、连接失败或回退到参考实现均单独记录，不计入通过数，也不从异常轮次反推性能结论。

## 4. 正式函数分母审计

分母固定来自 Redis 8.8.0 官方基线的 25 个数据库、字典、字符串、协议、持久化、BITOP、HLL 和 LZF 核心 TU，排除测试条件块。审计命令：

```sh
python docs/config/microbench/audit-s2603-function-coverage.py \
  --root . --output /tmp/s2603-function-coverage.tsv
```

当前源码审计输出：

```text
S2603_FUNCTION_DENOMINATOR=95
S2603_FUNCTION_RVV=95
S2603_FUNCTION_RATIO=100.00%
S2603_CALLSITE_DENOMINATOR=132
S2603_CALLSITE_RVV=132
S2603_CALLSITE_RATIO=100.00%
S2603_CURRENT_UNWRAPPED_MEM_CALLS=0
S2603_FUNCTION_COVERAGE_PASS=1
```

该指标表示源码已接入 RVV 路由；运行时短输入仍可按门控回退 libc，不能把静态路由率当作每次请求都执行向量指令。

## 5. K1 迁移参考结果

环境：Spacemit X60，8 核，Debian 13，glibc 2.41，GCC 14.2.0，RV64GCV，VLEN=256。命令：

```sh
redis-benchmark -n 50000 -c 50 -P 16 -t get,set --csv
```

标量/RVV 各运行 2 轮，顺序交替，以下为两轮中位数：

| 操作 | 标量 RPS | RVV RPS | RPS 变化 | 标量 P99 (ms) | RVV P99 (ms) | P99 变化 |
|---|---:|---:|---:|---:|---:|---:|
| SET | 154,188.99 | 170,656.41 | +10.68% | 7.515 | 6.079 | -19.11% |
| GET | 176,433.25 | 192,024.18 | +8.84% | 6.203 | 4.931 | -20.51% |

这是 K1 短轮迁移数据。正式 +30% QPS/P99 必须在 LX5000 验证平台以组委会 workload、标量基线和同一统计口径复测。

## 6. 性能记录格式

每一轮记录：平台型号、OS、编译器与完整 flags、CPU 核数/频率、VLEN、变体顺序、客户端数、pipeline、请求数、运行秒数、QPS、平均延迟、P50/P95/P99/最大延迟、GET miss、负载和退出码。报告使用中位数和离散度，专项算子结果与普通 GET/SET 分开列出。

## 7. 兼容性承诺

- RESP 单行字符串、错误、整数、Bulk String、数组的状态机边界保持不变。
- RVV 不可用时所有 helper 均回退到标量或 libc。
- VLEN 由运行时探测，向量循环使用 `vsetvl`。
- 不新增线程，不改变 RDB/AOF、复制协议、HNSW 图结构和模块 API 语义。
- BITOP 未对齐字级尾部使用安全 `memcpy`，显式 RVV 主循环保持开启。

## 8. 当前判定

源码路由覆盖已超过 70% 门槛，K1 目标正确性和迁移参考轮已完成。LX5000 官方 GET/SET +30% QPS/P99、正式动态覆盖和最终排名由组委会验证平台独立判定。
