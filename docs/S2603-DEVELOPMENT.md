# S2603 开发规范

本规范适用于 Redis 8.8.0 的 RV64GCV/RVV 1.0 迁移。它固定代码边界、检查项目和证据格式，不固定分支命名或提交边界。

## 1. 代码边界

- 只修改能直接改善 S2603 目标路径或使其可验证的代码；禁止无关重构、格式化全仓库和顺手升级依赖。
- RESP 解析必须保持原有状态机业务边界、错误处理和五类 RESP 类型语义；向量化只替换扫描/拷贝等局部算子。
- RVV 代码使用 RVV 1.0 intrinsic，按运行时 VLEN 通过 `vsetvl` 分块；无 V 硬件、短输入和不满足门控时走标量或 libc。
- 不新增线程，不改变 RDB/AOF、复制协议、HNSW 图结构或模块 API 数据格式。
- 显式 RVV 主循环与标量尾部同时保留；编译器自动向量化限制只作用于已定位的标量 fallback，不能用关闭 RVV 构建代替修复。

## 2. 必跑检查

每个准备进入 PR 的源码状态至少保留以下三项原始输出：

1. **标量构建**：使用记录的 `rv64gc` 配置构建 `redis-server`、`redis-cli`、`redis-benchmark`。仅源文件增量变更时允许复用未失效对象；flags、Makefile、依赖或构建图变化时执行干净构建。
2. **目标测试**：运行受影响的 protocol、bitops、hyperloglog、LZF 或 Vector Sets 目标测试；LZF 必须做压缩字节流差分和解压验证。共享基础设施或提交前冻结时再扩大到 full regression。
3. **QEMU VLEN 矩阵**：在独立镜像 `s2603-redis-qemu:local` 中，对 RVV VLEN 128、256、512 运行相同正确性测试，并补 `v=false` 无 V 回退和反汇编审计。QEMU 只用于正确性与兼容性，不得用其吞吐或延迟替代真机数据。

最终冻结包另执行 ARM 同广度回归、正式函数分母审计和目标平台性能复测。

## 3. 智能构建规则

- 默认入口：`docs/config/local-qemu/scripts/run-smart-checks.ps1`。
- 先比较源码、头文件、Makefile、依赖和编译 flags，命中缓存时只重建失效对象；未变化时记录 `S2603_BUILD_SCOPE=none`。
- `networking/server/protocol` 改动走 protocol 定向检查；bitops、HLL、LZF、HNSW 改动走对应目标检查；构建图、运行时头文件或共享测试基础设施改动回到默认矩阵。
- 仅脚本或 Markdown 改动执行语法检查，不触发 Redis 全量编译；文档、结果和缓存不参与源码缓存键。
- 失败证据先归档再修复，成功轮不得覆盖失败轮；任何结果必须绑定源码树哈希。

## 4. 结果归档格式

每次运行使用唯一的本地 `results/<RUN_ID>/` 目录，至少包含：

```text
manifest.env                 # 源码树、工具、平台、参数和哈希
source.tar.gz.sha256         # 传输包哈希
logs/*.out                   # 标准输出
logs/*.err                   # 标准错误
logs/*.exit                  # 单项退出码（0 表示通过）
summary.md                   # 结果表、失败原因和结论
```

性能结果还需记录平台型号、OS、编译器/flags、CPU/频率、VLEN、变体顺序、客户端数、pipeline、请求数、运行时间、QPS、P50/P95/P99、GET miss、负载和离散度。专项算子数字与普通 GET/SET 分开统计。

## 5. 原生 RV64 规则

- 远端只复用 `/home/user/riscv-experiments/s2603-active`；不得创建版本副本、安装系统包或写全局目录。
- 上传前固定源码包，运行后先下载 `remote-evidence.tgz` 和校验值，再清理/恢复 active 目录；网络中断、退出码非零和编译失败都保留在本地。
- K1/共享板结果标记为迁移参考或探索性结果。正式 GET/SET +30% QPS/P99 和动态 coverage 只能由组委会验证平台判定。

## 6. PR 必填证据

PR 正文必须自包含，直接写出：

- 修改范围、RVV helper 和无 V 回退方式；
- 标量/RVV 构建命令、编译器、ISA/VLEN；
- protocol/bitops/HLL/LZF/Vector Sets 目标测试结果和退出码；
- 标量与 RVV 独立构建目录、反汇编门禁，以及超时/资源跳过的单独计数；
- QEMU VLEN 128/256/512、`v=false` 和 ARM 回归结果；
- 正式函数分母的计算口径、分子/分母和复算命令；
- 真机 workload、轮次、QPS、P99、GET miss 和统计方法；
- 未达到的门槛、平台差异和 AI 使用范围；
- 兼容性声明：RESP 状态机、线程模型、RDB/AOF 和复制协议未改变。

逐项结果采用固定写法：每个 `protocol/bitops/hyperloglog/LZF` 与每个 QEMU VLEN（128/256/512）、`v=false`、ARM 变体都列出 `通过 (exit=0)`、`失败 (exit=N)` 或 `未归档`，并给出源码提交、编译器、ISA/VLEN 和测试参数。`未归档` 不能计入通过数，也不能用“入口覆盖”“全部通过”等概括语句代替。静态函数路由率必须同时写出固定分母、分子和复算命令；动态 coverage、真机 QPS/P99 和组委会阈值分别报告，缺少原始记录时标为待测。

PR 正文不引用本地盘符、远端工作目录、运行编号、内部计划或临时失败目录；验证者应仅凭正文和提交内容复现。

## 7. Git 工作区

提交前运行 `git diff --check`、`git status --short` 和暂存区统计；选择性暂存纳入清单，确认不含 `results/`、缓存、生成物、二进制和凭据。提交前由作者决定分支名称和提交边界，本规范不预设二者。
