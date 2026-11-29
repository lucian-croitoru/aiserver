#!/usr/bin/bash

################################################
#                                              #
#  Host tools for running llama-inference in  #
#  containers (Docker + NVIDIA GPU runtime)    #
#                                              #
################################################

# Exit immediately on error
set -Eeuo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: Run with sudo bash."
    exit 1
fi

# Any Ubuntu release is accepted; the nvidia-container-toolkit repo is
# architecture-based ($(ARCH)) and not tied to a distro version.
OS_ID="$(. /etc/os-release && echo "$ID")"
if [[ "$OS_ID" != "ubuntu" ]]; then
    echo "ERROR: Ubuntu required (found: $OS_ID)."
    exit 1
fi

if [[ "$(dpkg --print-architecture)" != "amd64" ]]; then
    echo "ERROR: amd64 required."
    exit 1
fi

# Pinned driver branch (matches the CUDA 12.9 container image).
# The NVIDIA CUDA apt repo ships unversioned nvidia driver packages
# (nvidia-persistenced, libnvidia-cfg1, ...) that track the LATEST driver
# branch, so this script installs NONE of them — the driver packages from
# the Ubuntu repos already provide everything needed.
DRIVER_BRANCH=595

export DEBIAN_FRONTEND=noninteractive

LOG_PREFIX="[setup-docker-gpu] "
echo() {
  builtin echo "$LOG_PREFIX $*"
}

echo "=== Checking NVIDIA driver ==="
if ! command -v nvidia-smi >/dev/null; then
    echo "ERROR: nvidia-smi not found. Install the driver first,"
    echo "e.g. 'apt install -y nvidia-driver-$DRIVER_BRANCH' (or run setup-aiserver.sh)."
    exit 1
fi
DRIVER_VERSION="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -n1)"
DRIVER_MAJOR="${DRIVER_VERSION%%.*}"
echo "Driver version: $DRIVER_VERSION"
if [[ "$DRIVER_MAJOR" != "$DRIVER_BRANCH" ]]; then
    echo "ERROR: driver branch $DRIVER_MAJOR found, branch $DRIVER_BRANCH required."
    echo "Install it with 'apt install -y nvidia-driver-$DRIVER_BRANCH', reboot, then re-run this script."
    exit 1
fi

echo "=== Installing Docker ==="
apt-get update
apt-get install -y \
    ca-certificates \
    curl \
    docker.io \
    docker-buildx \
    gnupg
# compose plugin is optional and not available on every release
if ! apt-get install -y docker-compose-v2; then
    echo "WARNING: docker-compose-v2 not available on this release, skipping (not required)."
fi
systemctl enable --now docker

echo "=== Adding nvidia-container-toolkit repository ==="
KEYRING="/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg"
SOURCES="/etc/apt/sources.list.d/nvidia-container-toolkit.list"
if [[ ! -f "$SOURCES" ]]; then
    curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
        | gpg --dearmor -o "$KEYRING"
    curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
        | sed "s#deb https://#deb [signed-by=$KEYRING] https://#g" \
        | tee "$SOURCES" >/dev/null
    apt-get update
fi

echo "=== Installing nvidia-container-toolkit ==="
apt-get install -y nvidia-container-toolkit

echo "=== Enabling nvidia-persistenced ==="
# The persistenced binary and unit ship with nvidia-compute-utils-$DRIVER_BRANCH
# (installed together with the driver). Never install the unversioned
# nvidia-persistenced from the NVIDIA CUDA repo: it depends on the unversioned
# libnvidia-cfg1, which tracks the LATEST driver branch and file-conflicts
# with the versioned libs of the installed driver.
if ! command -v nvidia-persistenced >/dev/null; then
    echo "ERROR: nvidia-persistenced binary not found."
    echo "Install it with 'apt install -y nvidia-compute-utils-$DRIVER_BRANCH' and re-run this script."
    exit 1
fi
systemctl enable --now nvidia-persistenced

echo "=== Configuring Docker runtime ==="
nvidia-ctk runtime configure --runtime=docker
systemctl restart docker

echo "=== Verifying ==="
docker version --format 'Docker: {{.Server.Version}}'
echo "Docker runtimes: $(docker info --format '{{.Runtimes}}')"

echo "Finished."
echo "Test GPU access with:"
echo "  docker run --rm --gpus all nvidia/cuda:12.9.1-base-ubuntu24.04 nvidia-smi"
echo "Then build and run the inference image (see Dockerfile header for examples)."
