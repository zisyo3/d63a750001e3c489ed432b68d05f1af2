#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
DEPS_DIR="$ROOT/.deps/filament"
VERSION="${FILAMENT_VERSION:-1.82.0}"
TARGET="${1:-}"

usage() {
  echo "Usage: bash scripts/download-filament.sh <linux|web>" >&2
}

case "$TARGET" in
  linux|web) ;;
  *) usage; exit 2 ;;
esac

for tool in curl tar sha256sum find grep; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "Required command '$tool' was not found." >&2
    exit 1
  }
done

host_arch="$(uname -m)"
case "$host_arch" in
  x86_64|amd64)
    host_asset="filament-v${VERSION}-linux.tgz"
    host_sha="3812b82ed832a151c4011e3d18c5368e1572633a745fee1e06caea3ff08e1230"
    cache_arch="x86_64"
    ;;
  aarch64|arm64)
    host_asset="filament-v${VERSION}-arm-linux.tgz"
    host_sha="329cd4add8e5c7a1991fa1917155e7c37a996351804b6f3b8a27a9b1a192b7f7"
    cache_arch="aarch64"
    ;;
  *)
    echo "Unsupported host architecture for the official Filament Linux SDK: $host_arch" >&2
    exit 1
    ;;
esac

if [[ "$VERSION" != "1.82.0" ]]; then
  echo "No verified checksum/build manifest is defined for Filament $VERSION." >&2
  exit 1
fi

if [[ "$TARGET" == "linux" ]]; then
  INSTALL_DIR="$DEPS_DIR/v${VERSION}/linux-${cache_arch}"
else
  INSTALL_DIR="$DEPS_DIR/v${VERSION}/web-${cache_arch}"
fi

is_valid_install() {
  local root="$1"
  [[ -f "$root/.vhie-filament-version" ]] || return 1
  [[ "$(cat "$root/.vhie-filament-version")" == "$VERSION:$TARGET:$cache_arch" ]] || return 1
  [[ -f "$root/include/filament/Engine.h" ]] || return 1
  find "$root/lib" -type f -name libfilament.a -print -quit 2>/dev/null | grep -q . || return 1
  find "$root/lib" -type f -name libbackend.a -print -quit 2>/dev/null | grep -q . || return 1
  [[ -x "$root/bin/matc" ]] || return 1
  if [[ "$TARGET" == "web" ]]; then
    [[ -f "$root/web/filament.js" ]] || return 1
    [[ -f "$root/web/filament.wasm" ]] || return 1
  fi
}

if is_valid_install "$INSTALL_DIR"; then
  echo "Filament $VERSION: cache hit ($TARGET, host=$cache_arch)" >&2
  printf '%s\n' "$INSTALL_DIR"
  exit 0
fi

echo "Filament $VERSION: cache miss ($TARGET, host=$cache_arch)" >&2
mkdir -p "$DEPS_DIR"
TMP_DIR="$(mktemp -d "$DEPS_DIR/.download-${VERSION}-${TARGET}.XXXXXX")"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

fetch_host_sdk() {
  local output="$TMP_DIR/$host_asset"
  local url="https://github.com/google/filament/releases/download/v${VERSION}/${host_asset}"
  echo "Downloading official host SDK: $host_asset" >&2
  curl --fail --location --retry 3 --retry-delay 2 --output "$output" "$url"
  printf '%s  %s\n' "$host_sha" "$output" | sha256sum --check --status || {
    echo "SHA-256 verification failed for $host_asset; refusing to extract it." >&2
    exit 1
  }
  echo "Verified SHA-256: $host_asset" >&2
  local extracted="$TMP_DIR/extract-host"
  mkdir -p "$extracted"
  tar -xzf "$output" -C "$extracted"
  local header
  header="$(find "$extracted" -type f -path '*/include/filament/Engine.h' -print -quit)"
  [[ -n "$header" ]] || {
    echo "Official host SDK is missing include/filament/Engine.h." >&2
    exit 1
  }
  local root
  root="$(dirname "$(dirname "$(dirname "$header")")")"
  local matc
  matc="$(find "$root" -type f -path '*/bin/matc' -perm /111 -print -quit)"
  [[ -n "$matc" ]] || {
    echo "Official host SDK is missing executable bin/matc." >&2
    exit 1
  }
  printf '%s\n' "$matc"
}

stage="$TMP_DIR/install"
mkdir -p "$stage"

if [[ "$TARGET" == "linux" ]]; then
  host_matc="$(fetch_host_sdk)"
  host_root="$(dirname "$(dirname "$host_matc")")"
  cp -a "$host_root/." "$stage/"
else
  web_asset="filament-v${VERSION}-web.tgz"
  web_sha="2464726b62cdd5093d91e41a663ca84a24d5b218be4a13d3cee1376a25fa8aae"
  web_url="https://github.com/google/filament/releases/download/v${VERSION}/${web_asset}"
  web_archive="$TMP_DIR/$web_asset"

  echo "Downloading official prebuilt Filament WebGL runtime: $web_asset" >&2
  curl --fail --location --retry 3 --retry-delay 2 --output "$web_archive" "$web_url"
  printf '%s  %s\n' "$web_sha" "$web_archive" | sha256sum --check --status || {
    echo "SHA-256 verification failed for $web_asset; refusing to extract it." >&2
    exit 1
  }
  echo "Verified SHA-256: $web_asset" >&2

  web_extract="$TMP_DIR/extract-web"
  mkdir -p "$web_extract"
  tar -xzf "$web_archive" -C "$web_extract"
  web_runtime="$(find "$web_extract" -type f -name filament.wasm -print -quit)"
  [[ -n "$web_runtime" ]] || {
    echo "Official Filament WebGL archive does not contain filament.wasm." >&2
    exit 1
  }
  web_js="$(dirname "$web_runtime")/filament.js"
  [[ -f "$web_js" ]] || {
    echo "Official Filament WebGL archive is missing filament.js beside filament.wasm." >&2
    find "$web_extract" -maxdepth 5 -type f -print >&2 || true
    exit 1
  }
  mkdir -p "$stage/web"
  cp -a "$(dirname "$web_runtime")/." "$stage/web/"

  # The release archive is a JS/WASM runtime bundle, not a C++ SDK.
  # VHIE still builds the matching C++ headers and static libraries from source.
  for tool in git cmake ninja clang clang++ python3; do
    command -v "$tool" >/dev/null 2>&1 || {
      echo "Required Web Filament source-build tool '$tool' was not found." >&2
      exit 1
    }
  done

  # Fail before the multi-minute native build if required development headers
  # are missing from the runner.
  if ! printf '#include <GL/gl.h>\n' | clang++ -x c++ -fsyntax-only -; then
    echo "OpenGL development headers are missing; install libgl1-mesa-dev." >&2
    exit 1
  fi
  if ! printf '#include <string>\nint main() { std::string value; }\n' | clang++ -std=c++20 -stdlib=libc++ -x c++ -fsyntax-only -; then
    echo "Clang libc++ development headers are unavailable." >&2
    exit 1
  fi

  : "${EMSDK:?EMSDK must point to an activated Emscripten SDK for the Web Filament C++ SDK build}"
  [[ -f "$EMSDK/emsdk_env.sh" ]] || {
    echo "EMSDK does not contain emsdk_env.sh: $EMSDK" >&2
    exit 1
  }
  # shellcheck disable=SC1090
  source "$EMSDK/emsdk_env.sh"
  for tool in emcc em++; do
    command -v "$tool" >/dev/null 2>&1 || {
      echo "$tool is unavailable after activating EMSDK=$EMSDK." >&2
      exit 1
    }
  done

  source_dir="$TMP_DIR/filament-source"
  echo "Cloning official Filament source tag v$VERSION for Web C++ SDK build." >&2
  git clone --depth 1 --branch "v$VERSION" https://github.com/google/filament.git "$source_dir"
  # Build Filament's host tools with the runner's own glibc. The published Linux
  # SDK currently requires a newer GLIBC than ubuntu-24.04 provides.
  python3 - "$source_dir/build.sh" <<'PYPATCH'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text()
start = text.index("function build_desktop_target {")
end = text.index("function build_desktop {", start)
block = text[start:end]
needle = '            ${EGL_ON_LINUX_OPTION} \\\n            ${FGVIEWER_OPTION} \\'
replacement = '''            ${EGL_ON_LINUX_OPTION} \\
            -DFILAMENT_SUPPORTS_VULKAN=OFF \\
            -DFILAMENT_SUPPORTS_XCB=OFF \\
            -DFILAMENT_SUPPORTS_XLIB=OFF \\
            -DFILAMENT_SKIP_SDL2=ON \\
            -DFILAMENT_SKIP_SAMPLES=ON \\
            -DFILAMENT_BUILD_TESTING=OFF \\
            ${FGVIEWER_OPTION} \\'''
if block.count(needle) != 1:
    raise SystemExit("Unexpected Filament build_desktop_target CMake options; refusing unsafe patch.")
block = block.replace(needle, replacement)
text = text[:start] + block + text[end:]
path.write_text(text)
PYPATCH

  # Filament v1.82.0's vendored Basis Universal header calls std::terminate()
  # but does not include <exception>, which declares it. Fix the upstream
  # header locally and fail closed if its expected source shape changes.
  python3 - "$source_dir/third_party/basisu/transcoder/basisu_containers_impl.h" <<'PYBASIS'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text()
include = "#include <exception>"
if include not in text:
    anchor = "#include <ctype.h>"
    if text.count(anchor) != 1:
        raise SystemExit("Unexpected Basis Universal header; refusing unsafe <exception> patch.")
    text = text.replace(anchor, include + chr(10) + anchor, 1)
    path.write_text(text)
PYBASIS

  if ! (
    cd "$source_dir"
    CC=clang CXX=clang++ ./build.sh -c -i -p wasm -y none release
  ) 2>&1 | tee "$TMP_DIR/filament-wasm-build.log" >&2; then
    echo "Filament Web C++ SDK build failed. Last 200 log lines:" >&2
    tail -n 200 "$TMP_DIR/filament-wasm-build.log" >&2 || true
    exit 1
  fi



  # Filament v1.82.0's build_wasm_with_target() configures the WASM install
  # prefix but does not run the install target, even when build.sh receives
  # -i. Install only after the build has succeeded.
  if ! (
    cd "$source_dir"
    # shellcheck disable=SC1090
    source "$EMSDK/emsdk_env.sh"
    cmake --install out/cmake-wasm-release --config Release
  ) 2>&1 | tee "$TMP_DIR/filament-wasm-install.log" >&2; then
    echo "Filament Web C++ SDK install failed. Last 200 log lines:" >&2
    tail -n 200 "$TMP_DIR/filament-wasm-install.log" >&2 || true
    exit 1
  fi

  wasm_install="$source_dir/out/wasm-release/filament"
  [[ -f "$wasm_install/include/filament/Engine.h" ]] || {
    echo "Filament build.sh did not install the WASM public SDK header at $wasm_install/include/filament/Engine.h." >&2
    find "$source_dir/out" -maxdepth 5 -type f -name Engine.h -print >&2 || true
    exit 1
  }
  cp -a "$wasm_install/." "$stage/"

  find "$stage/lib" -type f -name libfilament.a -print -quit 2>/dev/null | grep -q . || {
    echo "Installed Web SDK is missing libfilament.a under $stage/lib." >&2
    exit 1
  }
  find "$stage/lib" -type f -name libbackend.a -print -quit 2>/dev/null | grep -q . || {
    echo "Installed Web SDK is missing libbackend.a under $stage/lib." >&2
    exit 1
  }

  host_matc="$(find "$source_dir/out/cmake-release" -type f -name matc -perm /111 -print -quit)"
  [[ -n "$host_matc" ]] || {
    echo "Filament source build did not produce the native matc executable." >&2
    find "$source_dir/out/cmake-release" -maxdepth 5 -type f -perm /111 -print >&2 || true
    exit 1
  }
  missing_deps="$(ldd "$host_matc" | grep 'not found' || true)"
  if [[ -n "$missing_deps" ]]; then
    echo "The generated native matc has unresolved shared-library dependencies:" >&2
    ldd "$host_matc" >&2 || true
    exit 1
  fi
  mkdir -p "$stage/bin"
  install -m 0755 "$host_matc" "$stage/bin/matc"
fi

[[ -f "$stage/include/filament/Engine.h" ]] || {
  echo "Staged Filament SDK is missing include/filament/Engine.h." >&2
  exit 1
}
find "$stage/lib" -type f -name libfilament.a -print -quit 2>/dev/null | grep -q . || {
  echo "Staged Filament SDK is missing libfilament.a." >&2
  exit 1
}
find "$stage/lib" -type f -name libbackend.a -print -quit 2>/dev/null | grep -q . || {
  echo "Staged Filament SDK is missing libbackend.a." >&2
  exit 1
}
[[ -x "$stage/bin/matc" ]] || {
  echo "Staged Filament SDK is missing executable bin/matc." >&2
  exit 1
}

if [[ "$TARGET" == "web" ]]; then
  [[ -f "$stage/web/filament.js" && -f "$stage/web/filament.wasm" ]] || {
    echo "Staged Web runtime must contain both filament.js and filament.wasm." >&2
    exit 1
  }
fi

printf '%s:%s:%s\n' "$VERSION" "$TARGET" "$cache_arch" > "$stage/.vhie-filament-version"
mkdir -p "$(dirname "$INSTALL_DIR")"
rm -rf "$INSTALL_DIR"
mv "$stage" "$INSTALL_DIR"
echo "Filament $VERSION installed and verified: $INSTALL_DIR" >&2
printf '%s\n' "$INSTALL_DIR"
