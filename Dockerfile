# llama.cpp CUDA inference server image.
#
# Build (defaults to latest stable release, CUDA architectures 75;86):
#   docker build -t aiserver/llama-inference .
#
# Build with a pinned release and custom CUDA architectures:
#   docker build -t aiserver/llama-inference \
#     --build-arg LLAMA_CPP_VERSION=v1.1.0 \
#     --build-arg CMAKE_CUDA_ARCHITECTURES="75;86;89" .
#
# Run (one container per instance .env, same format as examples/):
#   docker run -d --name llama-gemma \
#     --gpus all \
#     --shm-size=8g \
#     --read-only --tmpfs /tmp \
#     --cap-drop=ALL --security-opt=no-new-privileges \
#     -v /host/models:/etc/models \
#     -v /path/to/gemma4-12b.env:/config/llama.env \
#     -p 8113:8113 \
#     aiserver/llama-inference
#
# --shm-size is required for multi-GPU tensor split (-sm tensor): without
# direct P2P, NCCL uses its shared-memory transport, and Docker's 64 MB
# /dev/shm default is far too small for it.
#
# CUDA 12.9 is pinned in the base image.
# The nvidia-underclock service is intentionally NOT part of this image;
# it stays a host-level systemd unit.
# The server runs as the unprivileged 'llama' user; the host's /etc/models
# mount must be readable by it (e.g. world-readable, mode 755).

# ---------------------------------------------------------------------------
# Stage 1: build llama.cpp from source
# ---------------------------------------------------------------------------
FROM nvidia/cuda:12.9.1-devel-ubuntu24.04 AS builder

# llama.cpp release tag; "latest" resolves to the newest stable release at build time
ARG LLAMA_CPP_VERSION=latest
# CUDA architectures to compile for (Turing=75, Ampere=86)
ARG CMAKE_CUDA_ARCHITECTURES=75;86

ENV DEBIAN_FRONTEND=noninteractive

# NCCL (libnccl2 / libnccl-dev) is preinstalled and apt-held by the CUDA
# devel base image — use it as-is, do not upgrade the held packages.
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential \
        ca-certificates \
        cmake \
        curl \
        git \
        ninja-build \
    && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    if [ "$LLAMA_CPP_VERSION" = "latest" ]; then \
        LLAMA_CPP_VERSION="$(curl -fsSL https://api.github.com/repos/ggml-org/llama.cpp/releases/latest | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p')"; \
        echo "Resolved latest stable llama.cpp release: $LLAMA_CPP_VERSION"; \
    fi; \
    git clone --depth 1 --branch "$LLAMA_CPP_VERSION" https://github.com/ggml-org/llama.cpp.git /usr/local/llama.cpp; \
    rm -rf /usr/local/llama.cpp/.git

# No GPU driver exists in the image; the CUDA stubs dir satisfies
# libcuda.so.1 at link time (the real driver comes from the host at runtime).
# The stubs ship as libcuda.so, but the linker needs the driver SONAME
# libcuda.so.1 — add the missing symlink so -Wl,-rpath-link can resolve it.
# Note: the container image uses the flat lib64 layout (no targets/... dir).
RUN set -eux; \
    test -f /usr/local/cuda/lib64/stubs/libcuda.so; \
    ln -s /usr/local/cuda/lib64/stubs/libcuda.so /usr/local/cuda/lib64/stubs/libcuda.so.1

RUN set -eux; \
    cmake -G Ninja -S /usr/local/llama.cpp -B /usr/local/llama.cpp/build \
        -DCMAKE_CUDA_COMPILER=/usr/local/cuda/bin/nvcc \
        -DGGML_CUDA=ON \
        -DGGML_NCCL=ON \
        -DGGML_CUDA_FA=ON \
        -DGGML_CUDA_P2P=ON \
        -DCMAKE_BUILD_TYPE=Release \
        -DGGML_CUDA_FORCE_MMQ=OFF \
        -DGGML_CUDA_FORCE_CUBLAS=OFF \
        -DCMAKE_CUDA_ARCHITECTURES="${CMAKE_CUDA_ARCHITECTURES}" \
        -DCMAKE_EXE_LINKER_FLAGS="-Wl,-rpath-link,/usr/local/cuda/lib64/stubs"; \
    cmake --build /usr/local/llama.cpp/build -j"$(nproc)"

# ---------------------------------------------------------------------------
# Stage 2: runtime (no toolchain, no source, unprivileged user)
# ---------------------------------------------------------------------------
FROM nvidia/cuda:12.9.1-runtime-ubuntu24.04

ENV DEBIAN_FRONTEND=noninteractive

# curl is used by the HEALTHCHECK; libgomp1 is the GCC OpenMP runtime the
# llama.cpp binaries link against (absent from the runtime base image).
# libnccl2 (a runtime dependency of libggml-cuda, built with GGML_NCCL=ON)
# is preinstalled and apt-held by the CUDA runtime base image — use it as-is.
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        libgomp1 \
    && rm -rf /var/lib/apt/lists/*

# Compiled server and shared libraries. The build's embedded rpath does not
# survive the move, so the libs are registered via the ldconfig cache.
COPY --from=builder /usr/local/llama.cpp/build/bin/ /tmp/llama-bin/
RUN set -eux; \
    install -D -m 0755 /tmp/llama-bin/llama-server /usr/local/bin/llama-server; \
    install -D -m 0644 /tmp/llama-bin/*.so* /usr/local/lib/; \
    ldconfig; \
    rm -rf /tmp/llama-bin

COPY lib/scripts/llama-server-entrypoint.sh /usr/local/bin/llama-server-entrypoint.sh
RUN chmod +x /usr/local/bin/llama-server-entrypoint.sh

# Unprivileged runtime user.
RUN useradd --system --no-create-home --shell /usr/sbin/nologin llama

# Mount your model store here, e.g. -v /host/models:/etc/models
RUN mkdir -p /etc/models && chown -R llama:llama /etc/models
VOLUME ["/etc/models"]

USER llama

# The port is discovered from the mounted instance .env (fallback 8111).
HEALTHCHECK --interval=30s --timeout=10s --start-period=300s --retries=3 \
    CMD port=$(sed -n 's/.*--port \([0-9][0-9]*\).*/\1/p' /config/llama.env 2>/dev/null | head -n1); [ -n "$port" ] || port=8111; curl -fsS "http://127.0.0.1:${port}/health" >/dev/null

ENTRYPOINT ["/usr/local/bin/llama-server-entrypoint.sh"]
