FROM ubuntu:24.04

# Ubuntu 24.04 的 GCC 13 提供 RVV 1.0 Intrinsics 所需的 riscv_vector.h。
# 使用独立镜像 s2603-redis-qemu:local，不复用其他项目容器。
RUN sed -i \
        -e 's|http://archive.ubuntu.com/ubuntu/|http://mirrors.aliyun.com/ubuntu/|g' \
        -e 's|http://security.ubuntu.com/ubuntu/|http://mirrors.aliyun.com/ubuntu/|g' \
        /etc/apt/sources.list.d/ubuntu.sources

RUN apt-get -o Acquire::Retries=5 update
RUN apt-get install -y --no-install-recommends \
        binutils-riscv64-linux-gnu \
        gcc-riscv64-linux-gnu \
        libc6-dev-riscv64-cross \
    && rm -rf /var/lib/apt/lists/*
RUN apt-get -o Acquire::Retries=5 update \
    && apt-get install -y --no-install-recommends \
        file \
        make \
        pkg-config \
        procps \
        python3 \
        qemu-user \
        tcl \
        tclx \
    && rm -rf /var/lib/apt/lists/*

COPY scripts/qemu-rvv.sh /usr/local/bin/qemu-rvv
COPY scripts/redis-smoke.sh /usr/local/bin/redis-smoke
COPY scripts/run-rvv-unit-test.sh /usr/local/bin/run-rvv-unit-test
RUN sed -i 's/\r$//' /usr/local/bin/qemu-rvv /usr/local/bin/redis-smoke /usr/local/bin/run-rvv-unit-test \
    && chmod +x /usr/local/bin/qemu-rvv /usr/local/bin/redis-smoke /usr/local/bin/run-rvv-unit-test

ENV QEMU_LD_PREFIX=/usr/riscv64-linux-gnu
CMD ["/bin/bash"]
