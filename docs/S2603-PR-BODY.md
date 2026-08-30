# RVV 1.0 迁移与数据面优化（S2603）

## 摘要

本提交以 Redis 8.8.0 为基线，针对 RV64GCV/RVV 1.0 对协议扫描、通用内存操作、位图、LZF、HyperLogLog 和 Vector Sets HNSW 进行可回退的 RVV 优化，并保留无 V 硬件上的标量路径。实现使用 RVV 1.0 intrinsic，VLEN 由运行时探测，所有向量循环使用 `vsetvl` 分块。

## 实现范围

| 区域 | 实现 | 语义与回退 |
|---|---|---|
| RESP | 独立 `rvv_resp.c` 字节扫描 helper，由网络层按硬件能力分派 | 单行、错误、整数、Bulk String、数组的解析边界不变；遇 NUL 的行为与原实现一致 |
| 内存原语 | `rvv_mem.c/.h` 提供 memcpy、memset、memmove、memcmp、memchr 的 RVV 分块实现 | 小输入、无 V 硬件和非 RISC-V 直接使用 libc |
| BITCOUNT/BITPOS/BITOP | RVV popcount、位定位、8 种 BITOP；按 VLEN 选择 LMUL | 未对齐尾部使用安全 `memcpy` 字级读写，避免编译器生成未对齐访问；范围和 bit 顺序不变 |
| LZF | 匹配长度 RVV helper，复制路径使用统一内存分派 | 压缩字节流、边界检查和解压格式不变 |
| HyperLogLog | dense decode、merge、compress 的 RVV 路径 | 6-bit packed register 格式、PFCOUNT/PFMERGE 结果不变 |
| Vector Sets HNSW | FP32、Q8、BIN 距离与归一化 helper；HNSW 层保留原控制流 | 距离公式、量化字节、图结构、过滤和线程模型不变 |
| 数据面热路径 | 字典/数据库/SDS/RDB/AOF 中的内存调用接入统一分派，并收窄常见单机分支 | 集群、过期、复制、模块和持久化状态机保持原语义 |
| 构建 | 普通对象保持 `rv64gc`，RVV helper 单独以 `rv64gcv` 编译 | 通过 HWCAP/VLEN gate 调用 helper；无 V 构建不生成向量指令 |

未改变 RESP 状态机业务边界、线程模型或 RDB/AOF 数据格式；没有新增线程。

## 提交内容

- Redis 生产源码和 Vector Sets 适配代码；
- 标量/RVV 构建配置、运行时检测、目标测试和复现脚本；
- protocol、BITOP、HyperLogLog、LZF 和 HNSW 的定向测试；
- 覆盖率审计脚本、固定分母清单和本 PR 所需的公开说明。

构建产物按上面的命令从同一源码生成并校验；不把平台相关的临时 ELF、缓存或运行目录当作源码交付物，也不引入新的运行时依赖。

## 构建

```sh
# 标量变体
make -C src distclean
make -C src -j"$(nproc)" redis-server redis-cli redis-benchmark \
  MALLOC=libc BUILD_TLS=no OPT=-O3 CFLAGS="-march=rv64gc -mabi=lp64d"

# 混合 RVV 变体：通用对象 rv64gc，列出的 helper 对象 rv64gcv
make -C src distclean
env S2603_RVV_OBJ_MARCH=1 make -C src -j"$(nproc)" \
  redis-server redis-cli redis-benchmark MALLOC=libc BUILD_TLS=no OPT=-O3 \
  CFLAGS="-march=rv64gc -mabi=lp64d"
```

RVV helper 的编译能力由 `riscv_vector.h` 和目标编译选项检查；运行时没有 V 扩展时自动走标量回退。

## 正确性与覆盖

- K1（Spacemit X60，8 核，Debian 13，GCC 14.2.0，RV64GCV，VLEN=256）当前源树：标量/RVV 均完成构建、target smoke、`unit/protocol`、`unit/bitops`、`unit/hyperloglog`；本轮记录的 34 个检查退出码全部为 0。
- K1 的标量与 RVV 使用独立构建目录；反汇编检查显示标量二进制不含 RVV 指令，RVV 二进制包含 `vsetvli`/RVV 指令。两种变体的测试和性能轮均使用同一源码、参数和请求集。
- 静态正式函数口径：基于 Redis 8.8.0 官方基线的 25 个核心 TU，95/95 个函数接入 RVV 路由（100.00%）；132/132 个 `mem*` 调用点接入统一分派（100.00%），当前范围未包装调用为 0。复算命令：

```sh
python docs/config/microbench/audit-s2603-function-coverage.py \
  --root . --output /tmp/s2603-function-coverage.tsv
```

静态路由率与运行时覆盖是两个指标：`INFO s2603` 提供 helper 计数，短输入或不满足门控时仍可合法回退到 libc/标量；运行时覆盖只按实际 workload 报告，不由静态百分比推算。

### 可复核矩阵与退出码

QEMU 只用于构建、语义和 VLEN 兼容性验证，不用于性能结论。下表按已归档原始结果填写，结果绑定生产代码提交 `1c5c729821b3e270f40fb74e37cf2b2ad31b93c0`；随后提交只调整 ARM runner 的环境例外，不改变 Redis 二进制输入。

| 变体 | VLEN/CPU | protocol | bitops | hyperloglog | LZF 差分 |
|---|---|---:|---:|---:|---:|
| 标量 `rv64gc` | QEMU VLEN=128 | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |
| RVV `rv64gcv` | QEMU VLEN=128 | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |
| RVV `rv64gcv` | QEMU VLEN=256 | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |
| RVV `rv64gcv` | QEMU VLEN=512 | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |
| 标量/RVV 回退 | `QEMU_CPU=rv64,v=false` | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |
| ARM `aarch64` | QEMU user-mode | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) | 通过 (exit=0) |

ARM 记录显式跳过 `MEMORY USAGE - STRINGS`（QEMU user-mode 分配器下游值低于上游测试的内存下限），其余字符串、过期、键空间、RDB、无 RVV 指令检查均为 `exit=0`；该跳过项不计入通过数。原始失败输出与退出码单独保留。

Vector Sets 行为检查沿用仓库现有测试：`large_scale.py`（Top-50 召回）、`filter_int.py`（FILTER/FILTER-EF）、`persistence.py`（DEBUG RELOAD 前后结果）、`q8_similarity.py`/`q8_vectorization.py`/`bin_vectorization.py`（量化距离与边界）。HNSW 候选队列仍固定为 `HNSW_MAX_CANDIDATES=256`；新增的 Q8 缩放值只在节点内缓存，序列化格式仍只保存原有 L2/量化范围，加载时重建缓存。

## 题目要求对照

| 要求 | 本提交的直接证据 | 状态 |
|---|---|---|
| RESP 五类解析兼容 | 网络层只替换局部扫描/拷贝，`unit/protocol` 通过 | 已覆盖 |
| RVV 1.0 与 VLEN 自适应 | RVV intrinsic、运行时 `vlenb`、`vsetvl` 分块；QEMU 入口含 128/256/512 | 已实现 |
| 正式函数分母 RVV 覆盖率 ≥70% | 固定 95 个函数，95/95 接入 RVV 路由（100.00%）；运行时计数另行报告 | 静态门槛已达到 |
| 无 V 回退与标量兼容 | `rv64gc` 标量构建、HWCAP gate、`v=false` 入口 | 已实现 |
| 不改状态机、线程和数据格式 | RESP 状态机、RDB/AOF、复制协议、HNSW 图和线程模型未改 | 已保持 |
| GET/SET QPS 与 P99 | K1 结果已给出；LX5000 官方 workload 仍需按组委会口径复测 | 不以 K1 宣称 +30% |

## K1 基本性能（迁移参考）

参数：`redis-benchmark -n 50000 -c 50 -P 16 -t get,set --csv`，标量/RVV 各 2 轮，顺序交替；表中为每个变体两轮中位数。

| 操作 | 标量 RPS | RVV RPS | RPS 变化 | 标量 P99 (ms) | RVV P99 (ms) | P99 变化 |
|---|---:|---:|---:|---:|---:|---:|
| SET | 154,188.99 | 170,656.41 | +10.68% | 7.515 | 6.079 | -19.11% |
| GET | 176,433.25 | 192,024.18 | +8.84% | 6.203 | 4.931 | -20.51% |

这是 K1 上的短轮迁移参考数据，不能替代题面要求的 LX5000 官方 GET/SET QPS 与 P99 验收，也没有据此宣称 +30%。计算密集的 HLL、BITOP、LZF、RDB/AOF 和 HNSW 专项应按各自 workload 单独比较，不能拼接成 serving QPS。

## 复现入口

```powershell
# 以下命令从仓库根目录执行；包装器会构建/复用独立镜像并归档结果
$RunId = "qemu-required-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
powershell -ExecutionPolicy Bypass -File .\docs\config\local-qemu\scripts\run-required-checks.ps1 `
  -RunId $RunId
docker compose -f .\docs\config\local-qemu\compose.yaml run --rm --no-deps -T qemu-rvv `
  /bin/sh /source/docs/config/local-qemu/scripts/run-vfalse-matrix.sh `
  /source "/results/$RunId"
```

```sh
# ARM：源码包和结果目录都显式传入容器脚本
SourcePackage="source-s2603.tar.gz"
ArmRunId="arm-$(date +%Y%m%d-%H%M%S)"
tar --exclude=.git --exclude=results --exclude="$SourcePackage" \
  -czf "$SourcePackage" .
docker compose -f docs/config/arm-qemu/compose.yaml run --rm --no-deps -T arm-cross \
  /bin/sh /source/docs/config/arm-qemu/scripts/run-arm-cross-regression.sh \
  "/source/$SourcePackage" "/results/$ArmRunId"

# 原生 RV64：准备源码包并在目标机运行标量/RVV 对照
# prepare-native-case.ps1 生成 source.tar.gz 和 manifest.env；
# deploy-native-case.ps1 复用同一工作目录并保存构建、测试和反汇编输出。
```

性能实验记录 workload、客户端数、pipeline、轮次、QPS、P99、变体顺序和编译器信息；失败输出与成功输出分别保存。

## 兼容性边界

- RVV 路径由 `AT_HWCAP`/`vlenb` gate 保护，支持 VLEN 128/256/512；短输入保留 libc/标量路径。
- `networking.c` 与 HNSW 控制层保持普通目标编译，向量 intrinsic 集中在 helper translation unit。
- BITOP 的安全字级尾部使用 `memcpy`，显式 RVV 主循环仍保留；不会以关闭 RVV 构建来规避未对齐问题。
- 不修改 RESP 状态机、复制协议、RDB/AOF 编码、HNSW 图结构和并发模型。

## 官方验收状态

静态函数路由覆盖已超过 70% 门槛，K1 目标测试和短轮性能数据已形成。LX5000 官方验证平台的 GET/SET +30% QPS/P99、正式动态覆盖率和最终评分仍由组委会平台独立判定；本提交不把 K1 或 QEMU 数据写成官方成绩。

## AI 使用说明

AI 用于代码检索、候选实现草拟、测试脚本和文档整理；最终算法取舍、生产代码审阅、构建配置、硬件实验、结果复核和提交内容由作者完成。进入本提交的生产改动均经过源码审阅和构建；有目标测试的路径按对应测试记录，未执行的官方项保持单列。AI 参与占比为 **90%**，按本项目实际总工作工时估算，不以代码行数或提交次数推算。
