#!/usr/bin/env bash
# =============================================================================
# FFmpeg Android 编译脚本 - FFmpeg 7.1.5 LTS
# 支持商业用途 (LGPL 合规)
# =============================================================================
# 设计原则:
#   1. 仅启用 LGPL 组件，避免 GPL 传染（如需 GPL 请显式设置 ENABLE_GPL=true）
#   2. 显式指定带 API 后缀的 clang wrapper + llvm 工具链 (NDK r19+ 推荐)
#      注意: 裸 bin/clang 没有 target triple，FFmpeg configure 自检必挂
#   3. 16KB page size 对齐 (-Wl,-z,max-page-size=16384)，满足 Android 15 / Google Play 要求
#      并校验 OpenSSL 产物是否同样对齐
#   4. 动态库 (--enable-shared --disable-static)，便于最终用户替换库文件 (LGPL 要求)
#   5. 精简组件 (--enable-small --disable-doc --disable-ffmpeg/ffplay/ffprobe)，发布版 strip
#   6. 禁用版本符号 (使用 --disable-symver)，生成无版本后缀的 .so
#   7. 支持 4 架构: arm64-v8a, armeabi-v7a, x86, x86_64
#   8. 每个架构独立 out-of-tree 构建目录，杜绝跨架构残留污染
# =============================================================================

set -euo pipefail

# 记录每个架构最终是否用上 OpenSSL、16KB 对齐情况，供最终摘要输出
declare -A SSL_STATUS=()
declare -A PAGE16_STATUS=()

# -----------------------------------------------------------------------------
# 用户可配置变量 (修改此处即可，无需改动下方逻辑)
# -----------------------------------------------------------------------------
# NDK 路径 - 必须通过环境变量 ANDROID_NDK_ROOT 指定
#   export ANDROID_NDK_ROOT=/home/louis/AndroidDev/android-ndk-r28c
# 兼容旧的 NDK_PATH 覆盖
NDK_PATH="${ANDROID_NDK_ROOT:-${NDK_PATH:-}}"

# 最低 Android API 级别 (对应 minSdkVersion)
# API 24 = Android 7.0 (Nougat)，现代应用推荐 24+
API_LEVEL="${API_LEVEL:-24}"

# FFmpeg 源码版本
FFMPEG_VERSION="7.1.5"
FFMPEG_SRC_DIR="$(pwd)/ffmpeg-${FFMPEG_VERSION}"
FFMPEG_TARBALL="ffmpeg-${FFMPEG_VERSION}.tar.xz"
FFMPEG_URL="https://ffmpeg.org/releases/${FFMPEG_TARBALL}"

# 输出目录 (每架构独立的 include/ + lib/)
OUTPUT_BASE_DIR="$(pwd)/ffmpeg-android"
# 每架构独立的 out-of-tree 构建目录，互不污染
BUILD_BASE_DIR="$(pwd)/ffmpeg-build"

# 编译线程数 (默认使用所有 CPU 核心)
JOBS="${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)}"

# 是否启用 GPL 组件 (x264, x265 等) - 商业用途请保持 false
ENABLE_GPL="${ENABLE_GPL:-false}"
# 是否启用 nonfree 组件 (fdk-aac 等) - 商业用途请保持 false
ENABLE_NONFREE="${ENABLE_NONFREE:-false}"

# OpenSSL / HTTPS 支持:
#   auto  - 检测到 ffmpeg-android/<abi>/openssl 产物时自动启用 (默认)
#   true  - 强制启用，产物缺失直接报错
#   false - 强制关闭 (https/rtmps 不可用)
# OpenSSL 3.0 是 Apache-2.0，FFmpeg 视为 LGPL 兼容，不会引入 GPL 传染
ENABLE_OPENSSL="${ENABLE_OPENSSL:-auto}"

# OpenSSL 产物根目录（留空则使用 ${OUTPUT_BASE_DIR}/<abi>/openssl）
# 例如产物放在脚本同级的 openssl-android/<abi>/{include,lib} 时：
#   OPENSSL_ROOT_DIR="$(pwd)/openssl-android" ./build-ffmpeg-android.sh
# 脚本会依次尝试 <root>/<abi>、<root>/<abi>/openssl、<root>/openssl/<abi>
OPENSSL_ROOT_DIR="${OPENSSL_ROOT_DIR:-}"

# -----------------------------------------------------------------------------
# 内部常量 (一般无需修改)
# -----------------------------------------------------------------------------
TOOLCHAIN="${NDK_PATH}/toolchains/llvm/prebuilt/linux-x86_64"

# 支持的架构配置: ARCH_CONFIG 用于 ./configure --arch
# 格式: "目录名|configure_arch|toolchain_prefix|cpu|extra_cflags"
ARCHS=(
    "arm64-v8a|aarch64|aarch64-linux-android|armv8-a|-fPIC"
    "armeabi-v7a|arm|armv7a-linux-androideabi|armv7-a|-fPIC -march=armv7-a -mfloat-abi=softfp -mfpu=neon"
    "x86|i686|i686-linux-android|i686|-fPIC -march=i686 -mtune=generic -msse2 -mfpmath=sse -m32"
    "x86_64|x86_64|x86_64-linux-android|x86-64|-fPIC -march=x86-64 -mtune=generic -msse4.2 -mpopcnt -m64"
)

# 协议列表: https/tls/rtmps 依赖 TLS，只有真正启用 OpenSSL 时才请求，
# 否则 FFmpeg configure 会打印一堆 "Disabled xxx because ..." 警告
BASE_PROTOCOLS="file,http,tcp,crypto,data,rtmp"
TLS_PROTOCOLS="https,tls,rtmps"

# 通用 configure 选项 (LGPL 合规的核心组件)
COMMON_CONFIGURE_FLAGS=(
    --target-os=android
    --enable-cross-compile
    # 关键: FFmpeg 7.x 交叉编译时 host_cc 默认取系统 gcc，不用 NDK clang。
    # 系统 gcc 太老会报 "Host compiler lacks C11 support"。
    # 显式用 NDK 自带的裸 clang(它是 host target、支持 C11)，免装系统包。
    --host-cc="${TOOLCHAIN}/bin/clang"
    # 系统没装 nasm；它只影响 x86/x86_64 的汇编优化，arm 架构走 gas 不受影响
    --disable-x86asm
    --sysroot="${TOOLCHAIN}/sysroot"
    --enable-shared
    --disable-static
    --disable-doc
    --disable-ffmpeg
    --disable-ffplay
    --disable-ffprobe
    --disable-symver
    --enable-small
    --enable-jni
    --enable-mediacodec
    --disable-vulkan
    --disable-debug
    # 发布版 strip 掉符号，减小 .so 体积（与 --enable-small 一致）
    --enable-stripping
    --enable-pic
    # 核心解码器 (LGPL 安全)
    --enable-decoder=h264,hevc,mpeg4,mjpeg,vp8,vp9,aac,mp3,opus,vorbis,flac,pcm_s16le,pcm_s24le,pcm_f32le,pcm_alaw,pcm_mulaw
    # 核心编码器 (LGPL 安全: FFmpeg 没有内建 H.264/HEVC 软编码器，需 GPL 的 libx264/x265 或硬编)
    --enable-encoder=mpeg4,mjpeg,aac,mp3,pcm_s16le,pcm_s24le,pcm_f32le,pcm_alaw,pcm_mulaw
    --enable-parser=h264,hevc,mpeg4video,mjpeg,vp8,vp9,aac,mp3,opus,flac
    # hls 用于 m3u8 + mpegts/fMP4；crypto/data 用于 AES-128 加密分片与 EXT-X-MAP
    --enable-demuxer=h264,hevc,matroska,mov,mpegts,mp3,flv,ogg,wav,mp4,hls
    --enable-muxer=mp4,mov,matroska,mpegts,mp3,flv,ogg,wav
    # 常用滤镜（eq 是 GPL，LGPL 配置下会被禁用，故不列）
    --enable-filter=scale,crop,resample,transpose,rotate,overlay,brightness,contrast,saturation,hue,colorchannelmixer,volume,aresample,format
    --enable-bsf=h264_mp4toannexb,hevc_mp4toannexb,aac_adtstoasc,mp3_header_decompress
    # --enable-protocol 在 build_arch 中按 OpenSSL 检测结果组装（见 BASE_PROTOCOLS）
    --enable-indev=lavfi
    # 网络相关 (LGPL)
    --enable-network
    # Android MediaCodec 是 decoder/encoder，不是 hwaccel；硬编硬解走下面这些组件
    --enable-decoder=h264_mediacodec,hevc_mediacodec,mpeg4_mediacodec,vp8_mediacodec,vp9_mediacodec
    --enable-encoder=h264_mediacodec,hevc_mediacodec,vp8_mediacodec,vp9_mediacodec
)

# GPL 组件 (需要 ENABLE_GPL=true 才启用)
GPL_CONFIGURE_FLAGS=(
    --enable-gpl
    --enable-version3
    --enable-libx264
    --enable-libx265
    --enable-encoder=libx264,libx265
)

# Nonfree 组件 (需要 ENABLE_NONFREE=true 且 ENABLE_GPL=true)
NONFREE_CONFIGURE_FLAGS=(
    --enable-nonfree
    --enable-libfdk-aac
    --enable-encoder=libfdk_aac
)

# -----------------------------------------------------------------------------
# 辅助函数
# -----------------------------------------------------------------------------
log_info() { echo -e "\033[1;32m[INFO]\033[0m $*"; }
log_warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
log_error() { echo -e "\033[1;31m[ERROR]\033[0m $*"; }

# 16KB page size 要求 FFmpeg 和 OpenSSL 两边都对齐；这里只做检查告警
verify_openssl_page_size() {
    local arch="$1" libdir="$2"
    local readelf="${TOOLCHAIN}/bin/llvm-readelf"
    # Google 的 16KB 要求只针对 64 位库，32 位豁免
    if [[ "${arch}" == "armeabi-v7a" || "${arch}" == "x86" ]]; then
        PAGE16_STATUS["${arch}"]="32位豁免"
        return 0
    fi
    PAGE16_STATUS["${arch}"]="未检查"
    [[ -x "${readelf}" ]] || return 0
    local lib aligns a ok bad exp
    local result="未检查"
    for lib in libssl.so libcrypto.so; do
        [[ -f "${libdir}/${lib}" ]] || continue
        # readelf -l 的 Align 是表头，实际值在每行 LOAD 的最后一列
        aligns=$("${readelf}" -lW "${libdir}/${lib}" 2>/dev/null | awk '$1 == "LOAD" {print $NF}')
        [[ -n "${aligns}" ]] || continue
        bad=0
        while read -r a; do
            [[ -z "${a}" ]] && continue
            ok=0
            case "${a}" in
                0x*)     (( a >= 0x4000 )) && ok=1 ;;           # readelf: 0x4000
                2\*\**)  exp="${a#2\*\*}"; (( exp >= 14 )) && ok=1 ;; # objdump: 2**14
                *)       (( a >= 16384 )) && ok=1 ;;             # 十进制
            esac
            (( ok )) || bad=1
        done <<<"${aligns}"
        if (( bad )); then
            result="未对齐"
            log_warn "${lib} 存在 LOAD 段对齐小于 16KB(0x4000)，Android 15 / Google Play 可能判定不合规"
        elif [[ "${result}" != "未对齐" ]]; then
            # 两个库都必须对齐；不能让后一个库的"已对齐"覆盖前一个的结论
            result="已对齐"
        fi
    done
    PAGE16_STATUS["${arch}"]="${result}"
}

check_prerequisites() {
    log_info "检查编译环境..."
    [[ -n "${NDK_PATH}" ]] || { log_error "请先 export ANDROID_NDK_ROOT=/path/to/android-ndk-r28c"; exit 1; }
    [[ -d "${NDK_PATH}" ]] || { log_error "NDK 不存在: ${NDK_PATH}"; exit 1; }
    [[ -f "${TOOLCHAIN}/bin/aarch64-linux-android${API_LEVEL}-clang" ]] || {
        log_error "找不到 aarch64 编译器，请检查 NDK_PATH 和 API_LEVEL"; exit 1; }
    command -v make >/dev/null || { log_error "未安装 make"; exit 1; }
    command -v tar >/dev/null || { log_error "未安装 tar"; exit 1; }
    # 已有源码包时不需要联网工具，别误报
    if [[ ! -f "${FFMPEG_TARBALL}" ]]; then
        command -v curl >/dev/null || command -v wget >/dev/null || { log_error "需要 curl 或 wget 下载源码"; exit 1; }
    fi
    log_info "环境检查通过: NDK=${NDK_PATH}, API=${API_LEVEL}, JOBS=${JOBS}"
}

download_ffmpeg() {
    if [[ ! -f "${FFMPEG_TARBALL}" ]]; then
        log_info "下载 FFmpeg ${FFMPEG_VERSION} 源码..."
        if command -v curl >/dev/null; then
            curl -fL --retry 3 -o "${FFMPEG_TARBALL}" "${FFMPEG_URL}"
        else
            wget --tries=3 -O "${FFMPEG_TARBALL}" "${FFMPEG_URL}"
        fi
    fi
    if [[ -d "${FFMPEG_SRC_DIR}" ]]; then
        log_info "源码目录已存在: ${FFMPEG_SRC_DIR}，跳过解压"
    else
        log_info "解压源码..."
        tar -xf "${FFMPEG_TARBALL}"
        log_info "源码准备完成: ${FFMPEG_SRC_DIR}"
    fi

    # FFmpeg 不允许源码目录里有 config.h 时进行 out-of-tree 编译。
    # 旧版本脚本是 in-tree 配置的，升级后先清理残留（无论源码是新解压还是复用）。
    if [[ -f "${FFMPEG_SRC_DIR}/config.h" ]]; then
        log_info "检测到源码目录残留 in-tree 配置，执行 make distclean..."
        ( cd "${FFMPEG_SRC_DIR}" && make distclean ) || {
            log_error "清理失败，请手动执行: cd ${FFMPEG_SRC_DIR} && make distclean"
            exit 1
        }
    fi
}

build_arch() {
    local arch_entry="$1"
    IFS='|' read -r ARCH_DIR ARCH_CONFIG TOOLCHAIN_PREFIX CPU EXTRA_CFLAGS <<<"${arch_entry}"

    log_info "==================== 编译 ${ARCH_DIR} (arch=${ARCH_CONFIG}, cpu=${CPU}) ===================="

    local ARCH_OUTPUT_DIR="${OUTPUT_BASE_DIR}/${ARCH_DIR}"
    local BUILD_DIR="${BUILD_BASE_DIR}/${ARCH_DIR}"
    mkdir -p "${ARCH_OUTPUT_DIR}"
    # out-of-tree: 每架构全新目录，避免上一个架构的 config/目标文件残留
    rm -rf "${BUILD_DIR}"
    mkdir -p "${BUILD_DIR}"
    cd "${BUILD_DIR}"

    # NDK r28 里 bin/clang 仍是裸编译器(host target)，必须用带 API 后缀的 wrapper
    local CC="${TOOLCHAIN}/bin/${TOOLCHAIN_PREFIX}${API_LEVEL}-clang"
    local CXX="${TOOLCHAIN}/bin/${TOOLCHAIN_PREFIX}${API_LEVEL}-clang++"
    [[ -x "${CC}" ]] || { log_error "编译器不存在: ${CC}"; return 1; }
    log_info "CC=${CC}"

    # ------------------------------------------------------------------
    # OpenSSL / HTTPS 检测
    # 产物路径: <root>/<abi>/{include,lib}，默认 <output>/<abi>/openssl/{include,lib}
    # ------------------------------------------------------------------
    local ssl_prefix="" ssl_libdir=""
    if [[ -n "${OPENSSL_ROOT_DIR}" ]]; then
        local candidate
        for candidate in \
            "${OPENSSL_ROOT_DIR}/${ARCH_DIR}" \
            "${OPENSSL_ROOT_DIR}/${ARCH_DIR}/openssl" \
            "${OPENSSL_ROOT_DIR}/openssl/${ARCH_DIR}"; do
            if [[ -f "${candidate}/include/openssl/ssl.h" ]]; then
                ssl_prefix="${candidate}"
                break
            fi
        done
    else
        ssl_prefix="${OUTPUT_BASE_DIR}/${ARCH_DIR}/openssl"
    fi
    [[ -n "${ssl_prefix}" ]] && ssl_libdir="${ssl_prefix}/lib"

    local extra_cflags="${EXTRA_CFLAGS}"
    local extra_ldflags="-Wl,-z,max-page-size=16384"
    local extra_libs=""
    local ssl_mode="disabled"

    if [[ "${ENABLE_OPENSSL}" != "false" ]]; then
        if [[ -n "${ssl_prefix}" && -f "${ssl_prefix}/include/openssl/ssl.h" && -d "${ssl_libdir}" ]]; then
            # OpenSSL 3 安装产物一般是 libssl.so.3 / libcrypto.so.3 + libssl.so 符号链接。
            # 如果用户只拷了带版本号的文件，这里补上 -lssl/-lcrypto 需要的链接名。
            local lib_name ver_file
            for lib_name in libssl libcrypto; do
                if [[ ! -e "${ssl_libdir}/${lib_name}.so" ]]; then
                    ver_file=$(ls "${ssl_libdir}/${lib_name}.so."* 2>/dev/null | head -n1 || true)
                    [[ -n "${ver_file}" ]] && ln -s "$(basename "${ver_file}")" "${ssl_libdir}/${lib_name}.so"
                fi
            done

            # 两个都有时 clang 默认优先选 .so，此处按同样的优先级标注
            if [[ -e "${ssl_libdir}/libssl.so" && -e "${ssl_libdir}/libcrypto.so" ]]; then
                ssl_mode="shared"
            elif [[ -e "${ssl_libdir}/libssl.a" && -e "${ssl_libdir}/libcrypto.a" ]]; then
                ssl_mode="static"
            fi
        fi

        if [[ "${ssl_mode}" == "disabled" && "${ENABLE_OPENSSL}" == "true" ]]; then
            log_error "ENABLE_OPENSSL=true 但未找到 ${ARCH_DIR} 的 OpenSSL 产物（查找位置: ${ssl_prefix:-${OPENSSL_ROOT_DIR:-${OUTPUT_BASE_DIR}/${ARCH_DIR}/openssl}}），请先编译/放置 OpenSSL"
            return 1
        fi
    fi

    if [[ "${ssl_mode}" != "disabled" ]]; then
        extra_cflags="${extra_cflags} -I${ssl_prefix}/include"
        extra_ldflags="${extra_ldflags} -L${ssl_libdir} -Wl,-rpath-link,${ssl_libdir}"
        extra_libs="-lssl -lcrypto"
        log_info "启用 OpenSSL (${ssl_mode}): ${ssl_prefix}"
        if [[ "${ssl_mode}" == "shared" ]]; then
            verify_openssl_page_size "${ARCH_DIR}" "${ssl_libdir}"
        else
            PAGE16_STATUS["${ARCH_DIR}"]="静态链接(由 FFmpeg 链接保证)"
        fi
    else
        if [[ "${ENABLE_OPENSSL}" == "false" ]]; then
            # 用户主动关闭，不需要提示"请放置产物"
            log_info "OpenSSL 已显式禁用 (ENABLE_OPENSSL=false)，https/rtmps 不可用"
        else
            # auto 模式确实没找到产物，仍提示如何启用
            log_warn "auto 模式未找到 OpenSSL 产物，https/rtmps 不可用（如需 HTTPS 请放置产物或设置 OPENSSL_ROOT_DIR）"
        fi
        PAGE16_STATUS["${ARCH_DIR}"]="未使用 OpenSSL"
    fi
    SSL_STATUS["${ARCH_DIR}"]="${ssl_mode}"

    # 只在 SSL 可用时请求 https/tls/rtmps；禁用时连请求都不发，
    # 避免 FFmpeg configure 输出 "Disabled tls_protocol because ..." 之类警告
    local protocols="${BASE_PROTOCOLS}"
    if [[ "${ssl_mode}" != "disabled" ]]; then
        protocols="${protocols},${TLS_PROTOCOLS}"
    fi

    # 组装 configure 参数
    local configure_flags=("${COMMON_CONFIGURE_FLAGS[@]}")
    configure_flags+=(
        --prefix="${ARCH_OUTPUT_DIR}"
        --arch="${ARCH_CONFIG}"
        --cpu="${CPU}"
        --cc="${CC}"
        --cxx="${CXX}"
        --ar="${TOOLCHAIN}/bin/llvm-ar"
        --nm="${TOOLCHAIN}/bin/llvm-nm"
        --strip="${TOOLCHAIN}/bin/llvm-strip"
        --enable-protocol="${protocols}"
        # 不要再 -D__ANDROID_API__：带 API 后缀的 clang wrapper 已自动定义，
        # 手动加会导致满屏 macro redefined 警告
        --extra-cflags="${extra_cflags}"
        --extra-ldflags="${extra_ldflags}"
    )
    if [[ -n "${extra_libs}" ]]; then
        configure_flags+=(--enable-openssl --extra-libs="${extra_libs}")
    fi

    # 条件启用 GPL / Nonfree
    if [[ "${ENABLE_GPL}" == "true" ]]; then
        # 用户显式开启，用 INFO 记录即可，不必用 WARN 制造紧张感
        log_info "启用 GPL 组件 (--enable-gpl, --enable-version3, --enable-libx264, --enable-libx265)"
        configure_flags+=("${GPL_CONFIGURE_FLAGS[@]}")
        if [[ "${ENABLE_NONFREE}" == "true" ]]; then
            log_info "启用 Nonfree 组件 (--enable-nonfree, --enable-libfdk-aac)"
            configure_flags+=("${NONFREE_CONFIGURE_FLAGS[@]}")
        fi
    else
        log_info "使用纯 LGPL 配置 (无 GPL/Nonfree 组件)，商业用途安全"
    fi

    # 没有 nasm 时 x86 汇编回退给 gas，产出的 .o 非 PIC，
    # 链接 .so 报 R_386_32 relocation 错误。x86/x86_64 仅供模拟器，
    # 走纯 C 即可，按架构彻底禁汇编（不影响 arm64/armv7）。
    if [[ "${ARCH_DIR}" == "x86" || "${ARCH_DIR}" == "x86_64" ]]; then
        # 脚本主动选择的兼容性方案，原因已写明，用 INFO 即可
        log_info "${ARCH_DIR} 禁用全部汇编 (--disable-asm)，规避非 PIC 链接错误"
        configure_flags+=(--disable-asm)
    fi

    log_info "执行 configure (out-of-tree: ${BUILD_DIR})..."
    "${FFMPEG_SRC_DIR}/configure" "${configure_flags[@]}"

    log_info "编译中 (make -j${JOBS})..."
    make -j"${JOBS}"
    make install

    log_info "${ARCH_DIR} 完成: ${ARCH_OUTPUT_DIR}"
}

create_summary() {
    log_info "==================== 编译摘要 ===================="
    log_info "HTTPS/OpenSSL 模式: ${ENABLE_OPENSSL} (auto 表示按架构检测 openssl 产物)"
    for arch_entry in "${ARCHS[@]}"; do
        IFS='|' read -r ARCH_DIR _ _ _ _ <<<"${arch_entry}"
        echo "架构 ${ARCH_DIR}:"
        if [[ -d "${OUTPUT_BASE_DIR}/${ARCH_DIR}/lib" ]]; then
            ls -lh "${OUTPUT_BASE_DIR}/${ARCH_DIR}/lib/"*.so 2>/dev/null | awk '{print "  " $9 " (" $5 ")"}' || true
        else
            echo "  (未找到输出)"
        fi
        case "${SSL_STATUS[${ARCH_DIR}]:-disabled}" in
            shared) echo "  结论: 已启用 OpenSSL (shared)，HTTPS 可用" ;;
            static) echo "  结论: 已启用 OpenSSL (static)，HTTPS 可用" ;;
            *)      echo "  结论: 未启用 OpenSSL，HTTPS 不可用" ;;
        esac
        echo "  16KB: FFmpeg=已设置(-z max-page-size=16384), OpenSSL=${PAGE16_STATUS[${ARCH_DIR}]:-未检查}"
    done
    echo ""
    log_info "头文件位于: ${OUTPUT_BASE_DIR}/<arch>/include/"
    log_info "库文件位于: ${OUTPUT_BASE_DIR}/<arch>/lib/"
    log_info ""
    log_info "=== 许可证与合规提示 ==="
    log_info "1. 仅编译了动态库 (.so)，允许最终用户替换库文件"
    log_info "2. 已启用 --disable-symver，生成无版本后缀的 .so，方便兼容性检查"
    if [[ "${ENABLE_GPL}" == "true" ]]; then
        log_info "3. 已启用 GPL/version3 组件 (x264/x265)，产物受 GPL 约束，商用前请核对许可"
        if [[ "${ENABLE_NONFREE}" == "true" ]]; then
            log_info "   同时启用了 nonfree 组件 (fdk-aac)，分发限制更多"
        fi
    else
        log_info "3. 未包含 GPL 组件 (x264/x265/fdk-aac)，硬编解码走 MediaCodec；如需 GPL 请设置 ENABLE_GPL=true"
    fi
    if [[ "${SSL_STATUS[*]:-}" == *shared* || "${SSL_STATUS[*]:-}" == *static* ]]; then
        log_info "4. OpenSSL 3 (Apache-2.0) 与 HLS/crypto/data 均为 LGPL 兼容"
    else
        log_info "4. 本次未启用 OpenSSL，HTTPS 相关协议不可用"
    fi
    log_info "5. 请随应用提供 FFmpeg 源码或书面获取源码的方式 (LGPL 要求)"
}

# -----------------------------------------------------------------------------
# 主流程
# -----------------------------------------------------------------------------
main() {
    # 先校验配置，避免先打印出无效值再报错
    [[ "${ENABLE_OPENSSL}" == "auto" || "${ENABLE_OPENSSL}" == "true" || "${ENABLE_OPENSSL}" == "false" ]] || {
        log_error "ENABLE_OPENSSL 只能是 auto / true / false"; exit 1; }
    local flag
    for flag in ENABLE_GPL ENABLE_NONFREE; do
        [[ "${!flag}" == "true" || "${!flag}" == "false" ]] || {
            log_error "${flag} 只能是 true / false"; exit 1; }
    done
    if [[ "${ENABLE_NONFREE}" == "true" && "${ENABLE_GPL}" != "true" ]]; then
        log_warn "ENABLE_NONFREE=true 需要同时 ENABLE_GPL=true，本次将忽略 nonfree 组件"
    fi

    log_info "================================================================="
    log_info "FFmpeg ${FFMPEG_VERSION} Android 编译开始"
    log_info "NDK: ${NDK_PATH}"
    log_info "API Level: ${API_LEVEL}"
    log_info "输出目录: ${OUTPUT_BASE_DIR}"
    log_info "构建目录: ${BUILD_BASE_DIR}"
    log_info "GPL 组件: ${ENABLE_GPL}"
    log_info "Nonfree 组件: ${ENABLE_NONFREE}"
    log_info "OpenSSL/HTTPS: ${ENABLE_OPENSSL}"
    # 显式禁用时不打印产物路径，避免误导（https/rtmps 已明确不可用）
    if [[ "${ENABLE_OPENSSL}" != "false" ]]; then
        log_info "OpenSSL 根目录: ${OPENSSL_ROOT_DIR:-${OUTPUT_BASE_DIR}/<abi>/openssl}"
    fi
    log_info "================================================================="

    check_prerequisites
    download_ffmpeg

    for arch_entry in "${ARCHS[@]}"; do
        build_arch "${arch_entry}"
    done

    create_summary

    log_info "================================================================="
    log_info "所有架构编译完成！"
    log_info "================================================================="
}

# 允许作为库被 source 调用，也可直接执行
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
