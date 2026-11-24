# VFIO system CTS

The corpus workflow builds a pinned rocjitsu with VFIO enabled and runs the
real socket transport, launcher, and CLI tests. These checks require local Unix
sockets and a Linux host.

Check out `ROCm/rocm-systems` at the `SYSTEMS_REF` pinned in the
[corpus workflow](../../.github/workflows/vfio-system-cts.yml). Set `ROCJITSU`
to the absolute path to that checkout's `emulation/rocjitsu` directory. At that
revision, CMake reads `ROCJITSU_SYSTEM_CTS_DIR` and adds the `vfio_system_cts`
build target.

Set `CORPUS` to the absolute path to the `rocjitsu-test-corpus` root and
`BUILD` to a Release build directory.

```sh
cmake -S "$ROCJITSU" -B "$BUILD" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DROCJITSU_ENABLE_VFIO=ON -DROCJITSU_SYSTEM_CTS_DIR="$CORPUS/corpus/system-cts"
cmake --build "$BUILD" --target rocjitsu_bin rocjitsu_shared vfio_system_cts
ctest --test-dir "$BUILD/tests/system-cts" --no-tests=error --output-on-failure
```
