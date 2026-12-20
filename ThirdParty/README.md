# Cesium Native for visionOS

`cesium-native` is pinned as a Git submodule at upstream v0.67.0 commit
`5b6c33be40fa2e24dc4b4d85efc3a15b109c7c41`. `vcpkg` is pinned at the
manifest baseline commit `56bb2411609227288b70117ead2c47585ba07713`.

Install current CMake and Ninja, then build the physical visionOS arm64 static
libraries with:

```sh
scripts/build-cesium-visionos.sh
```

The script applies the two small patches in `patches/`, builds with the Xcode
27 `xros` SDK and installs headers and libraries under the ignored directory
`build/cesium-visionos/install`. Cesium tests, clang-tidy and documentation are
not built.
