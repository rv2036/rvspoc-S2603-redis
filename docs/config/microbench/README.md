# 微基准与覆盖率审计

微基准用于选择 RVV 算子和门控，不直接代表 Redis serving QPS。每个程序都应先做标量等价检查，再记录编译器、ISA、VLEN、输入尺寸和 CPU 时间。

## 正式函数分母审计

```sh
python docs/config/microbench/audit-s2603-function-coverage.py \
  --root . --output /tmp/s2603-function-coverage.tsv
```

脚本使用 Redis 8.8.0 官方基线和固定清单，输出函数分母、RVV 接入数、`mem*` 调用点和未包装调用。当前源码结果为 95/95 函数、132/132 调用点、100.00%，未包装调用为 0。

## 原生板归因

`profile-serving.sh` 用于记录原生板 server CPU 归因。专项结果只用于决定是否保留实现；普通 GET/SET 的 QPS、P99 必须由原生板或官方验证平台的端到端 workload 给出。
