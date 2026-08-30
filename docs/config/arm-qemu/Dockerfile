FROM ubuntu:24.04

# S2603 ARM cross-check container (x86_64 host, aarch64 target via QEMU
# user-mode). This does NOT depend on Docker Desktop binfmt emulation: the
# Redis binaries are cross-compiled with aarch64-linux-gnu-gcc and executed
# through qemu-aarch64 -L /usr/aarch64-linux-gnu.
RUN sed -i \
        -e 's|http://archive.ubuntu.com/ubuntu/|http://mirrors.tuna.tsinghua.edu.cn/ubuntu/|g' \
        -e 's|http://security.ubuntu.com/ubuntu/|http://mirrors.tuna.tsinghua.edu.cn/ubuntu/|g' \
        /etc/apt/sources.list.d/ubuntu.sources

RUN apt-get -o Acquire::Retries=5 update \
    && apt-get install -y --no-install-recommends \
        binutils-aarch64-linux-gnu \
        ca-certificates \
        file \
        gcc-aarch64-linux-gnu \
        libc6-dev-arm64-cross \
        make \
        pkg-config \
        procps \
        python3 \
        qemu-user \
        tcl \
        tclx \
    && rm -rf /var/lib/apt/lists/*

ENV QEMU_LD_PREFIX=/usr/aarch64-linux-gnu
CMD ["/bin/bash"]
