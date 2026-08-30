# 原生 RV64 验证入口

本目录提供标量/RVV 构建、目标测试、`redis-benchmark` 迁移参考和证据采集脚本。K1 等原生板用于迁移验证，LX5000 官方平台负责最终评分。

## 固定构建布局

- 远端只复用 `/home/user/riscv-experiments/s2603-active`。
- `r-s/` 为标量树，`r-v/` 为 RVV 树；工具、日志、运行时配置都在该目录内。
- 不安装系统包、不写全局目录、不创建版本副本；每次运行的证据下载到本地 `results/<RUN_ID>/`。

## 构建与运行

Windows 控制平面先生成源码包，再部署到目标机：

```powershell
powershell -ExecutionPolicy Bypass -File .\prepare-native-case.ps1 `
  -RunId <local-run-id> -RepositoryRoot <repo> -ResultsRoot <results> `
  -TclSource <toolchains>\tcl-8.6.16\tcl-core8.6.16-src.tar.gz

powershell -ExecutionPolicy Bypass -File .\deploy-native-case.ps1 `
  -RunId s2603-active -SourcePackage <results>\<local-run-id>\source.tar.gz `
  -Manifest <results>\<local-run-id>\manifest.env> `
  -TclSource <toolchains>\tcl-8.6.16\tcl-core8.6.16-src.tar.gz `
  -ResultDir <results>\<local-run-id> -BenchmarkProfile basic `
  -RemoteDriver <path-to-remote-driver>
```

目标机运行器使用 `rv64gc` 构建通用对象，使用 `rv64gcv` 构建显式 RVV helper，并执行 target smoke、protocol、bitops、hyperloglog。性能轮记录 GET/SET QPS、P99、顺序和平台信息。

## 增量构建

使用 `-ReuseCase -ReuseBuilds` 时，运行器比较源码清单、依赖文件和 Make 设置，仅重建失效对象；未变化时记录 `S2603_BUILD_SCOPE=none`。Makefile、编译 flags、依赖图或 coverage 模式改变时自动升级为完整双变体构建。文档、脚本和结果变化不触发 Redis 编译。

`-BenchmarkRounds 0` 只执行正确性 smoke，不运行性能基准；目标测试可用 `-UnitTests protocol`、`bitops` 或 `hyperloglog` 缩小范围。提交前使用默认目标集。

## 证据

每轮输出 `manifest.env`、源码和工具 SHA256、`logs/*.out`、`logs/*.err`、`logs/*.exit`、构建范围和最终 `summary.md`。失败证据先下载再恢复同一 active 目录，成功轮不覆盖失败轮。K1 数据只作为迁移参考，不替代 LX5000 的官方 +30% QPS/P99 判定。
