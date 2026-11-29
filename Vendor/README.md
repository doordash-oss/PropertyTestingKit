# DWARF symbolizer

SwiftPM and Xcode link `CLLVMSymbolizer.xcframework`. It contains the C wrapper in
`Sources/CLLVMSymbolizer` and the LLVM 20.1.8 code it uses. It links to the system
C++ runtime and zlib.

| Platform | Architectures |
| --- | --- |
| macOS | arm64, x86_64 |
| iOS | arm64 |
| iOS Simulator | arm64, x86_64 |

To regenerate the XCFramework, install CMake and Ninja and select Xcode with the
macOS and iOS SDKs. From the repository root, run the build script with a new
build directory.

```bash
./scripts/build-vendored-symbolizer.sh /tmp/ptk-symbolizer-build
```

The script verifies the SHA-256 of the LLVM release archive before it builds.
Copy the resulting `CLLVMSymbolizer.xcframework` into `Vendor/`, then run the
SwiftPM tests and the Xcode `PropertyTestingKit` test scheme.
