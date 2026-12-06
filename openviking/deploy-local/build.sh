#!/usr/bin/env bash
# Rebuild OpenViking's native artifacts and install the Python package in-place.
# This is only needed after a source update or on a fresh checkout; the wheel-free
# toolchain lives in deploy-local/tools (GNU make, ld/ranlib shims, OpenSSL headers).
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

export PATH="$TOOLS/bin:$OV_REPO/.venv/bin:$HOME/.local/bin:$PATH"

echo "== 1/5 Rust RAGFS binding (crates/ragfs-python) =="
OPENSSL_NO_VENDOR=1 OPENSSL_DIR="$TOOLS/openssl" \
  cargo build --release --offline \
  --manifest-path "$OV_REPO/crates/ragfs-python/Cargo.toml"
mkdir -p "$OV_REPO/openviking/lib"
cp "$OV_REPO/target/release/libragfs_python.so" \
   "$OV_REPO/openviking/lib/ragfs_python.abi3.so"
chmod 755 "$OV_REPO/openviking/lib/ragfs_python.abi3.so"

echo "== 2/5 C++ vector engine (src/ via CMake) =="
# -mpopcnt keeps clang happy about croaring's popcnt intrinsics; the repo's
# SSE3/AVX2 variants otherwise fail to compile with this toolchain.
cd "$OV_REPO"
CFLAGS="-mpopcnt" CXXFLAGS="-mpopcnt" \
OV_SKIP_OV_BUILD=1 OV_SKIP_RAGFS_BUILD=1 OV_SKIP_STUDIO_BUILD=1 \
  "$PYTHON" setup.py build_ext --inplace

echo "== 3/5 editable Python install (openviking-server entry point) =="
OV_SKIP_CPP_BUILD=1 OV_SKIP_RAGFS_BUILD=1 OV_SKIP_OV_BUILD=1 OV_SKIP_STUDIO_BUILD=1 \
  uv pip install -e . --no-deps --no-build-isolation --python "$PYTHON" \
  -i https://pypi.tuna.tsinghua.edu.cn/simple

echo "== 4/5 llama-cpp-python (local CPU embeddings) =="
if ! "$PYTHON" -c "import llama_cpp" >/dev/null 2>&1; then
  CMAKE_ARGS="-DGGML_NATIVE=OFF -DGGML_OPENMP=OFF" CMAKE_GENERATOR=Ninja \
    uv pip install --python "$PYTHON" "llama-cpp-python>=0.3.0" \
    -i https://pypi.tuna.tsinghua.edu.cn/simple
fi

echo "== 5/5 local embedding GGUF model =="
ensure_gguf_model

echo "[build] done. Start with: $DEPLOY_DIR/start.sh"
