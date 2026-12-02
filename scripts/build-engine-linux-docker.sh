#!/bin/bash
# libtranscribe.so for Linux x86-64 with ggml and its backend modules beside it (GGML_BACKEND_DL, a ggml-cpu per
# instruction level), built in an Ubuntu 22.04 container (glibc 2.35: runs there and on anything newer) from the
# committed HEAD. ggml itself is libtranscribe-ggml.so.0 and libtranscribe-ggml-base.so.0: a host that also loads another
# ggml-based engine gets each engine its own ggml, whichever of them loads first.
#   cuda (default): CUDA 13.3, machine code for every listed architecture and no PTX; its RUNPATH looks beside it and in
#                   ../higgs-engine, where the CUDA runtime and cuBLAS are kept by the host application.
#   cuda12:         CUDA 12.9, sm 52/60/61/70/75/80/86/89/90/120a and no PTX, for the cards and drivers CUDA 13 does not
#                   run; its RUNPATH looks beside it and in ../cuda12-runtime, where the host keeps cudart and cuBLAS 12.
#   vulkan:         Vulkan and the CPU, for AMD and Intel cards; built against the LunarG Vulkan SDK (Ubuntu 22.04 has no
#                   glslc), the Vulkan loader of the system's drivers at run time.
#   cpu:            the CPU alone.
#   scripts/build-engine-linux-docker.sh <output folder> [cache folder] [cuda|cuda12|vulkan|cpu]
# BUILD_JOBS: parallel compile jobs (default four fifths of the processors); BUILD_MEMORY: the container's memory
# limit (docker --memory, e.g. 24g), so the build cannot take the machine it runs on.
set -euo pipefail

ARCHS="75-real;80-real;86-real;89-real;90-real;100-real;120-real"
VULKAN_SDK_VERSION="1.4.357.0"

if [ "${1:-}" = "--inside" ]; then
  backend="$2"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q >/dev/null
  apt-get install -y -q --no-install-recommends git ninja-build python3-pip ca-certificates build-essential curl xz-utils patchelf ccache >/dev/null
  pip3 install -q "cmake>=3.28" >/dev/null
  flags=()
  case "$backend" in
    cuda) flags=(-DTRANSCRIBE_CUDA=ON -DGGML_CUDA_NCCL=OFF -DCMAKE_CUDA_ARCHITECTURES="$ARCHS" '-DCMAKE_BUILD_RPATH=$ORIGIN;$ORIGIN/../higgs-engine') ;;
    cuda12) flags=(-DTRANSCRIBE_CUDA=ON -DGGML_CUDA_NCCL=OFF -DCMAKE_CUDA_FLAGS=-Wno-deprecated-gpu-targets
                   "-DCMAKE_CUDA_ARCHITECTURES=52-real;60-real;61-real;70-real;75-real;80-real;86-real;89-real;90-real;120a-real"
                   '-DCMAKE_BUILD_RPATH=$ORIGIN;$ORIGIN/../cuda12-runtime') ;;
    vulkan)
      sdk=/cache/vulkansdk-$VULKAN_SDK_VERSION
      if [ ! -x "$sdk/x86_64/bin/glslc" ]; then
        echo "[..] Vulkan SDK $VULKAN_SDK_VERSION"
        mkdir -p "$sdk"
        curl -fsSL "https://sdk.lunarg.com/sdk/download/$VULKAN_SDK_VERSION/linux/vulkansdk-linux-x86_64-$VULKAN_SDK_VERSION.tar.xz" | tar -xJ -C "$sdk" --strip-components=1
      fi
      export VULKAN_SDK="$sdk/x86_64" PATH="$sdk/x86_64/bin:$PATH"
      # the SDK keeps its loader apart since 1.4.3xx: linked from the system folder it adds nothing to RUNPATH, and at
      # run time libvulkan.so.1 is the loader of the machine's drivers
      cp -P "$sdk"/x86_64/lib/VulkanLoader/lib/libvulkan.so* /usr/lib/x86_64-linux-gnu/
      flags=(-DTRANSCRIBE_VULKAN=ON -DVulkan_LIBRARY=/usr/lib/x86_64-linux-gnu/libvulkan.so '-DCMAKE_BUILD_RPATH=$ORIGIN') ;;
    cpu) flags=('-DCMAKE_BUILD_RPATH=$ORIGIN') ;;
    *) echo "[ERROR] backend $backend: cuda, cuda12, vulkan or cpu"; exit 1 ;;
  esac
  if command -v ccache >/dev/null 2>&1; then
    export CCACHE_DIR=/cache/ccache CCACHE_MAXSIZE=20G
    export CMAKE_C_COMPILER_LAUNCHER="${CMAKE_C_COMPILER_LAUNCHER-ccache}"
    export CMAKE_CXX_COMPILER_LAUNCHER="${CMAKE_CXX_COMPILER_LAUNCHER-ccache}"
    export CMAKE_CUDA_COMPILER_LAUNCHER="${CMAKE_CUDA_COMPILER_LAUNCHER-ccache}"
    flags+=(-DGGML_CCACHE=OFF)
  fi
  echo "[..] source $(git -c safe.directory=/src -C /src rev-parse --short HEAD), $backend"
  rm -rf /cache/src && mkdir -p /cache/src
  git -c safe.directory=/src -C /src archive HEAD | tar -x -C /cache/src
  cd /cache/src
  # settings come from this script alone, not from a cache an earlier run left
  rm -rf "/cache/build-$backend/CMakeCache.txt"
  cmake -B "/cache/build-$backend" -G Ninja -DCMAKE_BUILD_TYPE=Release -DTRANSCRIBE_BUILD_SHARED=ON -DTRANSCRIBE_GGML_BACKEND_DL=ON -DTRANSCRIBE_GGML_LIB_PREFIX=transcribe- -DGGML_CPU_ALL_VARIANTS=ON -DGGML_NATIVE=OFF \
    -DTRANSCRIBE_BUILD_TESTS=OFF -DTRANSCRIBE_BUILD_EXAMPLES=OFF -DTRANSCRIBE_USE_SYSTEM_BLAS=OFF "${flags[@]}" >/dev/null
  echo "[..] build"
  cmake --build "/cache/build-$backend" -j "${BUILD_JOBS:-$(( $(nproc) * 4 / 5 ))}" 2>&1 | tail -3
  # module model (GGML_BACKEND_DL + all CPU variants): the engine library, ggml core, and the loadable backend modules
  # (ggml-cpu-<variant>, ggml-cuda — no version suffix) all go beside each other; the engine loads the best CPU variant
  # for this processor by cpuid, and a processor without AVX2 runs on the baseline module
  rm -f /out/*.so /out/*.so.*
  find "/cache/build-$backend" \( -name 'libtranscribe.so' -o -name 'libtranscribe-ggml.so.0' -o -name 'libtranscribe-ggml-base.so.0' -o -name 'libggml-cpu-*.so' -o -name 'libggml-cuda.so' -o -name 'libggml-vulkan.so' \) -exec cp -L -t /out/ {} +
  case "$backend" in
    cuda) rp='$ORIGIN:$ORIGIN/../higgs-engine' ;;
    cuda12) rp='$ORIGIN:$ORIGIN/../cuda12-runtime' ;;
    *) rp='$ORIGIN' ;;
  esac
  for f in /out/libtranscribe*.so* /out/libggml*.so*; do [ -f "$f" ] && patchelf --set-rpath "$rp" "$f"; done
  [ -f /out/libtranscribe-ggml.so.0 ] && [ -f /out/libtranscribe-ggml-base.so.0 ] || { echo "[ERROR] the build gave no libtranscribe-ggml.so.0 / libtranscribe-ggml-base.so.0"; exit 1; }
  if readelf -d /out/libtranscribe.so /out/libggml-*.so | grep -E 'NEEDED.*\[libggml(-base)?\.so'; then echo "[ERROR] a library still asks for ggml by its common name"; exit 1; fi
  echo "cpu variants: $(ls /out/libggml-cpu-*.so 2>/dev/null | wc -l)"
  ls -1 /out
  sha256sum /out/*.so* 2>/dev/null
  echo "[OK] transcribe module set ($backend)"
  exit 0
fi

out="${1:?output folder}"
cache="${2:-$HOME/transcribe-linux2204-cache}"
backend="${3:-cuda}"
repo="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$out" "$cache"
cp "$repo/scripts/build-engine-linux-docker.sh" "$out/.build-engine-linux-docker.sh"
image=ubuntu:22.04
[ "$backend" = "cuda" ] && image=nvidia/cuda:13.3.1-devel-ubuntu22.04
[ "$backend" = "cuda12" ] && image=nvidia/cuda:12.9.1-devel-ubuntu22.04
docker run --rm -e BUILD_JOBS ${BUILD_MEMORY:+--memory "$BUILD_MEMORY"} \
  -e CMAKE_C_COMPILER_LAUNCHER -e CMAKE_CXX_COMPILER_LAUNCHER -e CMAKE_CUDA_COMPILER_LAUNCHER \
  -v "$repo:/src:ro" -v "$(cd "$out" && pwd):/out" -v "$cache:/cache" "$image" bash /out/.build-engine-linux-docker.sh --inside "$backend"
