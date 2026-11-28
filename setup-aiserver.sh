#!/usr/bin/bash

################################################
#                                              #
#   Installation script for llama.cpp server   #
#                                              #
################################################

# Exit immediately on error
set -Eeuo pipefail

# Run with bash
if [[ $EUID -ne 0 ]]; then
    echo "ERROR: Run with sudo bash."
    exit 1
fi

if [[ "$(. /etc/os-release && echo "$VERSION_ID")" != "24.04" ]]; then
    echo "ERROR: Ubuntu 24.04 required."
    exit 1
fi

if [[ "$(dpkg --print-architecture)" != "amd64" ]]; then
    echo "ERROR: amd64 required."
    exit 1
fi


# Directory of this repo (captured before we cd elsewhere)
REPO_DIR="$PWD"

# CUDA runtime tools
NVIDIA_DRIVER="nvidia-driver-595"
NCCL_VERSION="2.32.6-1+cuda12.9"
CUDA_ROOT="/usr/local/cuda-12.9"

CUDA_PACKAGES=(
    cuda-toolkit-12-9
    cuda-command-line-tools-12-9
    cuda-libraries-12-9
    cuda-libraries-dev-12-9
    cuda-nvcc-12-9
    cuda-nvrtc-12-9
    cuda-nvrtc-dev-12-9
    cuda-cudart-12-9
    cuda-cudart-dev-12-9
)
echo "============================================"
echo " Installing system packages..."
echo "============================================"

# Install system packages
apt-get update && apt-get install y \
  build-essential \
  ca-certificates \
  cmake \
  cifs-utils \
  curl \
  dkms \
  gnupg \
  linux-headers-generic \
  libssl-dev \
  pkg-config \
  software-properties-common \
  ninja-build \
  $NVIDIA_DRIVER \
  nvtop \
  wget \
  python3-pip \
  python3-dev \
  python3-venv


echo "============================================"
echo " Enabling restricted repository..."
echo "============================================"
add-apt-repository -y restricted
apt-get update

echo "============================================"
echo " Adding NVIDIA CUDA repository..."
echo "============================================"
cd /tmp
wget -q \
    https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb \
    -O cuda-keyring.deb
dpkg -i cuda-keyring.deb
apt-get update

echo "============================================"
echo " Installing CUDA Toolkit 12.9 ONLY..."
echo "============================================"
apt-get install -y "${CUDA_PACKAGES[@]}"

echo "============================================"
echo " Installing NCCL for CUDA 12.9..."
echo "============================================"
apt-get install -y \
    "libnccl2=${NCCL_VERSION}" \
    "libnccl-dev=${NCCL_VERSION}"

echo "============================================"
echo " Configuring CUDA 12.9 environment"
echo "============================================"

# Make /usr/local/cuda point explicitly to CUDA 12.9.
ln -sfn "${CUDA_ROOT}" /usr/local/cuda

cat > /etc/profile.d/cuda-12-9.sh <<'EOF'
export CUDA_HOME=/usr/local/cuda-12.9
export PATH=/usr/local/cuda-12.9/bin:$PATH
EOF

chmod 644 /etc/profile.d/cuda-12-9.sh

# Register CUDA runtime libraries, never the stubs directory.
cat > /etc/ld.so.conf.d/cuda-12-9.conf <<'EOF'
/usr/local/cuda-12.9/targets/x86_64-linux/lib
EOF

ldconfig

echo "============================================"
echo " Verifying installation"
echo "============================================"

source /etc/profile.d/cuda-12-9.sh
echo
echo "NVIDIA driver:"
nvidia-smi || true
echo
echo "CUDA compiler:"
"${CUDA_ROOT}/bin/nvcc" --version
echo
echo "CUDA symlink:"
readlink -f /usr/local/cuda
echo
echo "NCCL packages:"
dpkg-query -W -f='${Package} ${Version}\n' \
    libnccl2 libnccl-dev
echo
echo "CUDA runtime libraries:"
ldconfig -p | grep -E 'libcudart.so|libnccl.so'



RESET_NVIDIA_UNDERCLOCK_CONFIG=0
# Default to reset (fresh install uses repo defaults and does not auto-start)
RESET_LLAMA_INFERENCE_CONFIG=1
INSTALL_DIR="/usr/local"
NVIDIA_UNDERCLOCK_SERVICE="nvidia-underclock"
LLAMA_INFERENCE_SERVICE="llama-inference"
LLAMA_INFERENCE_CONFIG_DIR="/etc/llama-inference"
LLAMA_SERVER_SCRIPT="llama-server"


# Set a log prefix for every internal `echo` command
LOG_PREFIX="[setup-aiserver] "
echo() {
  builtin echo "$LOG_PREFIX $*"
}

echo "Starting..."
echo "Checking for old installations..."

# Check for existing nvidia-underclock config
if test -f "/etc/$NVIDIA_UNDERCLOCK_SERVICE.env"; then
  echo "WARNING: existing configuration found for [$NVIDIA_UNDERCLOCK_SERVICE.service]"
  while true; do
    read -p "$LOG_PREFIX Do you want to 'keep' or 'reset'?: " response
    case $response in
      [Kk][Ee][Ee][Pp])
        # Do nothing
        break
        ;;
      [Rr][Ee][Ss][Ee][Tt])
        # Flag reset settings
        RESET_NVIDIA_UNDERCLOCK_CONFIG=1
        break
        ;;
      *)
        echo "Please answer with 'keep' or 'reset'."
        ;;
    esac
  done
else
  RESET_NVIDIA_UNDERCLOCK_CONFIG=1
fi

### Install llama.cpp

# Cleanup folders
echo "Installing $LLAMA_INFERENCE_SERVICE..."
rm -rf $INSTALL_DIR/llama.cpp
cd $INSTALL_DIR

# Download release
echo "Downloading latest release..."
git clone https://github.com/ggml-org/llama.cpp.git
cd $INSTALL_DIR/llama.cpp

echo "Compiling..."
cmake -B build \
  -DGGML_CUDA=ON \
  -DGGML_NCCL=ON \
  -DGGML_CUDA_FA=ON \
  -DGGML_CUDA_P2P=ON \
  -DCMAKE_BUILD_TYPE=Release \
  -DGGML_CUDA_FORCE_MMQ=OFF \
  -DGGML_CUDA_FORCE_CUBLAS=OFF \
  -DCMAKE_CUDA_ARCHITECTURES="75;86"

# 75 = Turing, 86 = Ampere
echo "Done."

echo "Building..."
cmake --build build -j
echo "Done."


# Setup services
echo "Setting up services..."
if [ $RESET_NVIDIA_UNDERCLOCK_CONFIG -gt 0 ]; then
  cp -f $REPO_DIR/lib/configs/$NVIDIA_UNDERCLOCK_SERVICE.env /etc/$NVIDIA_UNDERCLOCK_SERVICE.env
fi

mkdir -p $LLAMA_INFERENCE_CONFIG_DIR
if [ $RESET_LLAMA_INFERENCE_CONFIG -gt 0 ]; then
  cp -f $REPO_DIR/lib/configs/llama-inference/*.env* $LLAMA_INFERENCE_CONFIG_DIR/
else
  # Install repo defaults for instances that have no config yet
  for env_file in $REPO_DIR/lib/configs/llama-inference/*.env*; do
      name=$(basename "$env_file")
      [ -f "$LLAMA_INFERENCE_CONFIG_DIR/$name" ] || cp -f "$env_file" "$LLAMA_INFERENCE_CONFIG_DIR/$name"
  done
fi

cp $REPO_DIR/lib/scripts/*.sh $INSTALL_DIR/bin
cp $REPO_DIR/lib/systemd/nvidia-underclock.service /etc/systemd/system
cp $REPO_DIR/lib/systemd/llama-inference@.service /etc/systemd/system
chmod +x $INSTALL_DIR/bin/$NVIDIA_UNDERCLOCK_SERVICE.sh
chmod +x $INSTALL_DIR/bin/$LLAMA_SERVER_SCRIPT.sh

systemctl daemon-reload
systemctl enable $NVIDIA_UNDERCLOCK_SERVICE.service
# llama-inference instances are NOT auto-enabled; enable each one explicitly


# Restart services
echo "Restarting $NVIDIA_UNDERCLOCK_SERVICE.service..."
systemctl restart $NVIDIA_UNDERCLOCK_SERVICE.service
echo "[INFO]: Edit /etc/$NVIDIA_UNDERCLOCK_SERVICE.env to tweak NVIDIA GPU settings."
echo "[INFO]: Run 'sudo systemctl restart $NVIDIA_UNDERCLOCK_SERVICE.service' for the settings to take effect."

echo "[INFO]: $LLAMA_INFERENCE_SERVICE instances were not enabled or started."
echo "[INFO]: To start an instance at boot:  sudo systemctl enable llama-inference@<name>.service"
echo "[INFO]: To start an instance now:      sudo systemctl start  llama-inference@<name>.service"
echo "[INFO]: Edit $LLAMA_INFERENCE_CONFIG_DIR/<name>.env to tweak a specific llama server instance."
echo "[INFO]: Add $LLAMA_INFERENCE_CONFIG_DIR/<name>.env (see default.env.example) to add an instance."
echo "[INFO]: Run 'sudo systemctl restart llama-inference@<name>.service' to restart a single instance."
echo "[INFO]: Run 'sudo systemctl restart llama-inference@*.service' to restart all enabled instances."


# Finish
echo "Finished."
