#!/usr/bin/env bash
# 构建 KikoFlu 端内 Pokka Mini 的 Android arm64-v8a JNI 库。
# 依赖：Rust（已安装 aarch64-linux-android target）与 Android NDK。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
ANDROID_NDK_ROOT="${ANDROID_NDK_ROOT:-${ANDROID_SDK_ROOT:-/home/ubuntu/android-sdk}/ndk/28.2.13676358}"
if [ ! -d "$ANDROID_NDK_ROOT" ]; then
  ANDROID_NDK_ROOT="$(ls -d "${ANDROID_SDK_ROOT:-/home/ubuntu/android-sdk}"/ndk/* | sort -V | tail -n 1)"
fi
HOST_TAG="linux-x86_64"
TOOLCHAIN="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/$HOST_TAG/bin"
LINKER="$TOOLCHAIN/aarch64-linux-android24-clang"
AR="$TOOLCHAIN/llvm-ar"
RANLIB="$TOOLCHAIN/llvm-ranlib"
TARGET="aarch64-linux-android"

export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$LINKER"
export CC_aarch64_linux_android="$LINKER"
export AR_aarch64_linux_android="$AR"
export RANLIB_aarch64_linux_android="$RANLIB"

cd "$ROOT_DIR/rust"
cargo build --release --target "$TARGET" -p pokka-jni

OUT_DIR="$ROOT_DIR/../../android/app/src/main/jniLibs/arm64-v8a"
mkdir -p "$OUT_DIR"
cp "target/$TARGET/release/libpokka_jni.so" "$OUT_DIR/libpokka_jni.so"
echo "已生成: $OUT_DIR/libpokka_jni.so"
file "$OUT_DIR/libpokka_jni.so" || true
ls -lh "$OUT_DIR/libpokka_jni.so"
