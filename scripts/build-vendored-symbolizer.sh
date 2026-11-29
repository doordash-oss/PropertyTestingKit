#!/bin/bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
    printf 'Run %s <build-directory>\n' "$0" >&2
    exit 2
fi

repo_root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$1"
work_dir=$(cd "$1" && pwd)
output="$work_dir/CLLVMSymbolizer.xcframework"
if [[ -e "$output" ]]; then
    printf 'The output already exists at %s\n' "$output" >&2
    exit 2
fi

llvm_version=20.1.8
llvm_sha256=6898f963c8e938981e6c4a302e83ec5beb4630147c7311183cf61069af16333d
archive_name="llvm-project-${llvm_version}.src.tar.xz"
archive="$work_dir/$archive_name"
source_dir="$work_dir/llvm-source"
jobs=${SYMBOLIZER_BUILD_JOBS:-$(sysctl -n hw.logicalcpu)}

if [[ ! -f "$archive" ]]; then
    curl --fail --location --retry 2 \
        --output "$archive.download" \
        "https://github.com/llvm/llvm-project/releases/download/llvmorg-$llvm_version/$archive_name"
    mv "$archive.download" "$archive"
fi
printf '%s  %s\n' "$llvm_sha256" "$archive" | shasum -a 256 --check

if [[ ! -f "$source_dir/llvm/CMakeLists.txt" ]]; then
    mkdir -p "$source_dir"
    archive_root="llvm-project-${llvm_version}.src"
    tar -xf "$archive" -C "$source_dir" --strip-components 1 \
        "$archive_root/llvm" "$archive_root/cmake" "$archive_root/third-party"
fi

clang=$(xcrun --find clang)
clangxx=$(xcrun --find clang++)
llvm_flags=(
    -DCMAKE_BUILD_TYPE=MinSizeRel
    -DCMAKE_MACOSX_BUNDLE=OFF
    -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0
    "-DCMAKE_C_COMPILER=$clang"
    "-DCMAKE_CXX_COMPILER=$clangxx"
    -DLLVM_TARGETS_TO_BUILD=
    -DLLVM_INCLUDE_TESTS=OFF
    -DLLVM_INCLUDE_EXAMPLES=OFF
    -DLLVM_INCLUDE_BENCHMARKS=OFF
    -DLLVM_INCLUDE_DOCS=OFF
    -DLLVM_INCLUDE_TOOLS=OFF
    -DLLVM_ENABLE_ZSTD=OFF
    -DLLVM_ENABLE_LIBXML2=OFF
    -DLLVM_ENABLE_LIBEDIT=OFF
    -DLLVM_ENABLE_Z3_SOLVER=OFF
    -DLLVM_ENABLE_CURL=OFF
    -DLLVM_ENABLE_HTTPLIB=OFF
    -DLLVM_ENABLE_BINDINGS=OFF
    -DLLVM_ENABLE_ASSERTIONS=OFF
    -DLLVM_ENABLE_RTTI=OFF
    -DLLVM_ENABLE_EH=OFF
    -DLLVM_ENABLE_PIC=ON
)

native_build="$work_dir/tablegen"
cmake -S "$source_dir/llvm" -B "$native_build" -G Ninja "${llvm_flags[@]}" \
    "-DCMAKE_OSX_SYSROOT=$(xcrun --sdk macosx --show-sdk-path)" \
    -DLLVM_ENABLE_ZLIB=OFF
cmake --build "$native_build" --parallel "$jobs" --target llvm-tblgen llvm-min-tblgen

wrapper="$repo_root/Sources/CLLVMSymbolizer"
xcframework_args=()

build_slice() {
    local name=$1 sdk=$2 system=$3 architectures=$4 deployment_flag=$5
    local sdk_path build_dir slice_dir architecture
    local wrapper_object exports merged_object thin_library
    local -a archive_files arch_list thin_libraries
    sdk_path=$(xcrun --sdk "$sdk" --show-sdk-path)
    build_dir="$work_dir/build-$name"
    slice_dir="$work_dir/slice-$sdk"
    mkdir -p "$slice_dir"

    cmake -S "$source_dir/llvm" -B "$build_dir" -G Ninja "${llvm_flags[@]}" \
        "-DCMAKE_SYSTEM_NAME=$system" \
        "-DCMAKE_OSX_SYSROOT=$sdk_path" \
        "-DCMAKE_OSX_ARCHITECTURES=$architectures" \
        "-DLLVM_NATIVE_TOOL_DIR=$native_build/bin" \
        "-DLLVM_TABLEGEN=$native_build/bin/llvm-tblgen" \
        -DLLVM_ENABLE_ZLIB=FORCE_ON \
        "-DZLIB_INCLUDE_DIR=$sdk_path/usr/include" \
        "-DZLIB_LIBRARY=$sdk_path/usr/lib/libz.tbd"
    cmake --build "$build_dir" --parallel "$jobs" --target LLVMSymbolize

    archive_files=("$build_dir"/lib/libLLVM*.a)
    thin_libraries=()
    IFS=';' read -r -a arch_list <<< "$architectures"
    for architecture in "${arch_list[@]}"; do
        wrapper_object="$slice_dir/wrapper-$architecture.o"
        exports="$slice_dir/exports-$architecture.txt"
        merged_object="$slice_dir/symbolizer-$architecture.o"
        thin_library="$slice_dir/libCLLVMSymbolizer-$architecture.a"
        xcrun --sdk "$sdk" clang++ -isysroot "$sdk_path" -arch "$architecture" \
            "$deployment_flag" -std=c++17 -Os -DNDEBUG -fno-exceptions -fno-rtti \
            -I"$wrapper/include" -I"$source_dir/llvm/include" -I"$build_dir/include" \
            -c "$wrapper/CLLVMSymbolizer.cpp" -o "$wrapper_object"

        # Link only the archive members in use and export only the wrapper API.
        xcrun nm -gU "$wrapper_object" | awk '$NF ~ /^_llvm_symbolizer_/ { print $NF }' > "$exports"
        test -s "$exports"
        xcrun --sdk "$sdk" clang++ -isysroot "$sdk_path" -arch "$architecture" \
            "$deployment_flag" -r -nostdlib -Xlinker -exported_symbols_list -Xlinker "$exports" \
            "$wrapper_object" "${archive_files[@]}" -o "$merged_object"
        xcrun strip -S -x "$merged_object"
        xcrun libtool -static -o "$thin_library" "$merged_object"
        thin_libraries+=("$thin_library")
    done
    xcrun lipo -create "${thin_libraries[@]}" -output "$slice_dir/libCLLVMSymbolizer.a"
    xcframework_args+=(-library "$slice_dir/libCLLVMSymbolizer.a" -headers "$wrapper/include")
}

build_slice macos macosx Darwin 'arm64;x86_64' -mmacosx-version-min=26.0
build_slice ios iphoneos iOS arm64 -miphoneos-version-min=26.0
build_slice ios-sim iphonesimulator iOS 'arm64;x86_64' -mios-simulator-version-min=26.0

xcodebuild -create-xcframework "${xcframework_args[@]}" -output "$output"
cp "$source_dir/llvm/LICENSE.TXT" "$output/LLVM-LICENSE.txt"
