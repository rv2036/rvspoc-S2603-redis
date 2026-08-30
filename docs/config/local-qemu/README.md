# S2603 专用 QEMU 正确性容器

本目录构建独立镜像 `s2603-redis-qemu:local`，只用于 RV64 Redis 的构建、QEMU user-mode 正确性和 VLEN 兼容性检查，不复用其他项目容器，也不产出性能结论。

## 运行

```powershell
docker compose build
powershell -ExecutionPolicy Bypass -File .\scripts\run-required-checks.ps1 `
  -RunId qemu-required-<id>
./scripts/run-vfalse-matrix.sh
```

默认矩阵包含标量和 RVV VLEN 128/256/512；无 V 检查使用 `QEMU_CPU=rv64,v=false`。LZF 额外执行压缩流逐字节差分和解压回读。

## 缓存与证据

镜像只由 `Dockerfile`、QEMU 启动脚本和 smoke 脚本决定；双变体构建树复用独立缓存 `s2603-qemu-cache`。源码、构建 flags、CPU 参数和运行输出写入唯一 `results/<RUN_ID>/` 目录。源码或 flags 变化会使相应对象失效；纯脚本/文档改动不触发 Redis 重编译。

QEMU 时间、吞吐和延迟仅用于诊断，不能代替原生板或 LX5000 性能数据。
