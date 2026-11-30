# LG_FFmpeg_Android

Android 平台 FFmpeg 动态库编译脚本。

## 编译产物

| 架构 | 目录 | 内容 |
|------|------|------|
| arm64-v8a | `ffmpeg-android/arm64-v8a/` | `include/` + `lib/*.so` |
| armeabi-v7a | `ffmpeg-android/armeabi-v7a/` | `include/` + `lib/*.so` |
| x86 | `ffmpeg-android/x86/` | `include/` + `lib/*.so` |
| x86_64 | `ffmpeg-android/x86_64/` | `include/` + `lib/*.so` |

编译中间产物（out-of-tree）在 `ffmpeg-build/<abi>/`，每架构独立，重新编译时会清空。

## 编译环境

```
Ubuntu 24.04.2
NDK: android-ndk-r28c (28.2.13676358)
FFmpeg: 7.1.5 LTS
Android API: 24 (Android 7.0 Nougat)
```

### NDK 下载

较新版本：https://developer.android.google.cn/ndk/downloads

较旧版本：https://github.com/android/ndk/wiki/Unsupported-Downloads

r28c 版本 ndkVersion `"28.2.13676358"`

```bash
mkdir AndroidDev
cd AndroidDev
wget https://dl.google.com/android/repository/android-ndk-r28c-linux.zip
unzip android-ndk-r28c-linux.zip
```

### FFmpeg 下载

https://ffmpeg.org/download.html

官网 Download 页面选 Download Source Code，或下方 More releases 里选 `ffmpeg-7.1.5`。

```bash
wget https://ffmpeg.org/releases/ffmpeg-7.1.5.tar.xz
tar -xf ffmpeg-7.1.5.tar.xz
```

## 编译

官方编译说明：https://trac.ffmpeg.org/wiki/CompilationGuide/Android

先指定 NDK 路径（并确认已装好 `make` 等工具），然后执行：

```shell
export ANDROID_NDK_ROOT=/home/louis/AndroidDev/android-ndk-r28c
chmod +x build-ffmpeg-android.sh
./build-ffmpeg-android.sh
```

默认编译后在 `ffmpeg-android/` 目录下生成不同平台的 `.so` 和 `include` 等文件。

脚本采用主流做法：每架构独立的 **out-of-tree** 构建目录（`ffmpeg-build/<abi>/`）、发布版 strip 符号、HTTPS 走 OpenSSL；默认不引入 GPL 组件。

## 配置说明

`build-ffmpeg-android.sh` 支持以下环境变量，可在运行脚本时覆盖默认值：

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `ANDROID_NDK_ROOT` | 必填 | NDK 安装路径，如 `/home/louis/AndroidDev/android-ndk-r28c` |
| `API_LEVEL` | `24` | 最小 Android API 级别 |
| `JOBS` | `$(nproc)` | 编译并行线程数 |
| `BUILD_BASE_DIR` | `$(pwd)/ffmpeg-build` | 每架构独立的 out-of-tree 构建目录 |
| `ENABLE_GPL` | `false` | 是否启用 GPL 组件（x264/x265） |
| `ENABLE_NONFREE` | `false` | 是否启用 nonfree 组件（fdk-aac） |
| `ENABLE_OPENSSL` | `auto` | HTTPS/TLS 支持：`auto` 检测到 OpenSSL 产物就启用，`true` 强制启用（缺失则报错），`false` 关闭 |
| `OPENSSL_ROOT_DIR` | 空 | OpenSSL 产物根目录；留空用 `ffmpeg-android/<abi>/openssl`。自定义时脚本会依次尝试 `<root>/<abi>`、`<root>/<abi>/openssl`、`<root>/openssl/<abi>` |

## 启用 HTTPS

光 `--enable-protocol=https,tls` 还不够，还需要 `--enable-openssl`，以及 OpenSSL 的 `-I<include>`、`-L<lib>` 和 `-lssl -lcrypto`。脚本检测到 OpenSSL 产物后会自动加上这些参数；OpenSSL 3 是 Apache-2.0，与 LGPL 兼容。

产物按架构放在 `openssl-android/<abi>/{include,lib}`（每架构需有 `include/openssl/ssl.h` 和 `lib/libssl.*`、`lib/libcrypto.*`），然后：

```shell
export OPENSSL_ROOT_DIR="$(pwd)/openssl-android"
export ANDROID_NDK_ROOT=/home/louis/AndroidDev/android-ndk-r28c
chmod +x build-ffmpeg-android.sh
./build-ffmpeg-android.sh
```

```shell
# 禁用 HTTPS
export ENABLE_OPENSSL=false
# 可选，但建议一并清掉，避免误以为还在用：
unset OPENSSL_ROOT_DIR
export ANDROID_NDK_ROOT=/home/louis/AndroidDev/android-ndk-r28c
chmod +x build-ffmpeg-android.sh
./build-ffmpeg-android.sh
```

> **打包**：动态链接 OpenSSL 时，`libssl.so`、`libcrypto.so` 必须和 FFmpeg 的 `libav*.so` 一起放进 `app/src/main/jniLibs/<abi>/`（即 APK 的 `lib/<abi>/`），否则运行时报 `dlopen failed: library "libssl.so" not found`。若 `lib/` 里只放 `.a` 走静态链接，则不需要额外放 OpenSSL 的 .so。

## 商业用途建议

- 保持 `ENABLE_GPL=false`，仅使用纯 **LGPL** 组件，避免 GPL 传染。
- 编译产物为动态库（`--enable-shared --disable-static`），符合 LGPL 要求，允许最终用户替换库文件。
- 禁用版本符号（使用 `--disable-symver`），生成无版本后缀的 `.so`，方便兼容性检查。

## 版本历史

- **7.1.5 LTS** — 当前版本，长期支持分支
- **6.1.4** — 旧版本，归档在 `archive/ffmpeg-6.1.4/`

## 许可证

FFmpeg 使用 LGPL 2.1+ 许可证。编译脚本和文档使用 MIT 许可证。

如需 GPL 组件（x264/x265/fdk-aac），请设置 `ENABLE_GPL=true`，并确保你的应用遵守 GPL 许可证要求。