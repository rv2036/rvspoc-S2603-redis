# S2603 文档索引

本目录包含 Redis 8.8.0 的 RV64GCV/RVV 1.0 迁移、验证和复现实验入口。

| 文档 | 用途 |
|---|---|
| [S2603-PR-BODY.md](./S2603-PR-BODY.md) | 可直接粘贴到 PR 的自包含说明 |
| [S2603-VALIDATION.md](./S2603-VALIDATION.md) | 构建矩阵、正确性、覆盖率和性能复现 |
| [S2603-DEVELOPMENT.md](./S2603-DEVELOPMENT.md) | 开发边界、必跑检查和证据格式 |
| [S2603-AI-DISCLOSURE.md](./S2603-AI-DISCLOSURE.md) | AI 辅助范围与作者复核说明 |
| [config/local-qemu/](./config/local-qemu/) | 独立 QEMU 正确性容器和 VLEN 矩阵 |
| [config/native-rv64/](./config/native-rv64/) | 原生 RV64 构建、测试和性能脚本 |
| [config/arm-qemu/](./config/arm-qemu/) | ARM 参照回归 |
| [config/microbench/](./config/microbench/) | 覆盖率审计与专项微基准 |

结果和临时构建目录不属于源代码提交；提交前只纳入源码、测试、配置、脚本和上述公开文档。
