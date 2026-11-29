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

FROM nvidia/cuda:12.9.1-devel-ubuntu24.04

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

COPY lib/scripts/llama-server-entrypoint.sh /usr/local/bin/llama-server-entrypoint.sh
RUN chmod +x /usr/local/bin/llama-server-entrypoint.sh

# Mount your model store here, e.g. -v /host/models:/etc/models
VOLUME ["/etc/models"]

ENTRYPOINT ["/usr/local/bin/llama-server-entrypoint.sh"]
