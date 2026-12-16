#!/usr/bin/env bash
# =============================================================================
# FFmpeg Android 播放器专用编译脚本 - FFmpeg 7.1.6
# =============================================================================
# 设计原则:
#   1. 纯 LGPL 构建 (无 GPL / nonfree), 并在 configure 后自动校验。
#      FFmpeg 官方视 OpenSSL 与 LGPL 兼容: 纯 LGPL 构建启用 OpenSSL 3 不需要
#      --enable-version3, 产物保持 LGPLv2.1+ (configure 仅在启用 GPL 时才强制)。
#   2. PROFILE=safe (默认): 软解只保留免版税/专利已过期的格式,
#      H.264/HEVC/AAC/AC3/DTS 等交给系统 MediaCodec 或上层处理。
#      PROFILE=full: 完整软解清单, 专利风险自行评估。
#   3. 带 API 后缀的 clang wrapper + llvm 工具链 (NDK r23+)。
#   4. 16KB page size 对齐。Android 15 (API 35) 起支持 16KB 设备; Google Play
#      自 2027-02-01 起, target API 35+ 的 64 位应用更新必须支持 16KB。
#   5. 动态库, 文件名与 SONAME 均为 libavcodec.so (不带版本号)。
#      FFmpeg 的 android target 默认即如此 (SLIB_INSTALL_NAME=$(SLIBNAME),
#      SLIB_INSTALL_LINKS 为空, soname=$(SLIBNAME)); 不要改写 config.mak 的
#      SLIB* 变量, 否则会产生带数字的 .so + 软链, Android 打包只需单个 .so。
#   6. --disable-everything + 白名单; 白名单名字在 configure 前对照
#      ./configure --list-xxx 校验, 无效名字直接失败。
#   7. 不使用 --enable-small。FFmpeg 默认已用 -O3, 无需额外指定。
#   8. 4 架构, 每架构独立 out-of-tree 构建目录。
#   9. 不打源码补丁; 仅在 configure 后调整生成的 ffbuild/config.mak。
# 注意: LGPL 不授予专利许可。本脚本只能降低专利风险, 不能消除; 商用发布请让法务确认。
# =============================================================================
set -euo pipefail

# 记录每个架构的 OpenSSL / 16KB 对齐 / SONAME / 许可证结论, 供最终摘要输出
declare -A SSL_STATUS=()
declare -A PAGE16_STATUS=()
declare -A SONAME_STATUS=()
declare -A LICENSE_STATUS=()

# -----------------------------------------------------------------------------
# 用户可配置变量 (修改此处即可, 无需改动下方逻辑)
# -----------------------------------------------------------------------------
# NDK 路径 - 必须通过 ANDROID_NDK_ROOT 指定, 兼容旧 NDK_PATH 覆盖
#   export ANDROID_NDK_ROOT=/home/louis/AndroidDev/android-ndk-r28c
NDK_PATH="${ANDROID_NDK_ROOT:-${NDK_PATH:-}}"
# 最低 Android API 级别 (对应 minSdkVersion); API 24 = Android 7.0 (Nougat)
API_LEVEL="${API_LEVEL:-24}"

# safe | full
PROFILE="${PROFILE:-full}"

# FFmpeg 源码版本与下载来源
FFMPEG_VERSION="7.1.6"
FFMPEG_SRC_DIR="$(pwd)/ffmpeg-${FFMPEG_VERSION}"
FFMPEG_TARBALL="ffmpeg-${FFMPEG_VERSION}.tar.xz"
FFMPEG_URL="https://ffmpeg.org/releases/${FFMPEG_TARBALL}"
FFMPEG_SHA256="${FFMPEG_SHA256:-}"      # 可选: 校验源码包

# 输出目录 (每架构独立的 include/ + lib/)
OUTPUT_BASE_DIR="$(pwd)/ffmpeg-android"
# 每架构独立的 out-of-tree 构建目录, 互不污染
BUILD_BASE_DIR="$(pwd)/ffmpeg-build"
# 编译线程数 (自动取 CPU 核心数, 用满机器)
JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"

# 只编译指定架构 (留空=全部), 例如 ARCH_FILTER=arm64-v8a
ARCH_FILTER="${ARCH_FILTER:-}"

# OpenSSL / HTTPS: auto | true | false
#   auto  - 检测到 <abi> 的 OpenSSL 产物时自动启用 (默认)
#   true  - 强制启用, 产物缺失直接报错
#   false - 强制关闭, https/rtmps 不可用
#   OpenSSL 的 SONAME 必须是不带 .so.N 的形式 (如 libssl_3.so), 否则 Android 无法打包加载。
ENABLE_OPENSSL="${ENABLE_OPENSSL:-auto}"
# OpenSSL 产物根目录; 留空用 ${OUTPUT_BASE_DIR}/<abi>/openssl
# 依次尝试 <root>/<abi>、<root>/<abi>/openssl、<root>/openssl/<abi>
OPENSSL_ROOT_DIR="${OPENSSL_ROOT_DIR:-}"   # 留空则用 ${OUTPUT_BASE_DIR}/<abi>/openssl

# -----------------------------------------------------------------------------
# 工具链
# -----------------------------------------------------------------------------
case "$(uname -s)" in
    Darwin) HOST_TAG="darwin-x86_64" ;;
    *)      HOST_TAG="linux-x86_64" ;;
esac
TOOLCHAIN="${NDK_PATH}/toolchains/llvm/prebuilt/${HOST_TAG}"

# 支持的架构配置: ARCH_CONFIG 字段用于 ./configure --arch
# 格式: "目录名|configure_arch|toolchain_prefix|cpu|extra_cflags"
ARCHS=(
    "arm64-v8a|aarch64|aarch64-linux-android|armv8-a|-fPIC"
    "armeabi-v7a|arm|armv7a-linux-androideabi|armv7-a|-fPIC -march=armv7-a -mfloat-abi=softfp -mfpu=neon"
    "x86|i686|i686-linux-android|i686|-fPIC -march=i686 -mtune=generic -msse2 -mfpmath=sse"
    "x86_64|x86_64|x86_64-linux-android|x86-64|-fPIC -march=x86-64 -mtune=generic -msse4.2 -mpopcnt"
)

# -----------------------------------------------------------------------------
# 组件白名单 (分类维护, 最终各合并成一个 --enable-xxx= 参数)
# -----------------------------------------------------------------------------
case "${PROFILE}" in
    safe)
        # 只软解免版税/专利已过期的格式。
        # 代价: H.264/HEVC/MPEG4/AV1 等视频没有软解, 由 HW_DEC 的 MediaCodec 包装交给系统解码;
        #       AAC/AC3/DTS 等音频既无软解也未列入硬解白名单, 需上层处理 (见下)。
        # 注意: FFmpeg 7.1.6 实际提供 aac_mediacodec 音频解码包装 (与视频硬解共用
        #       mediacodecdec.o), safe 档无声的原因是白名单未列 aac/aac_mediacodec,
        #       而非 FFmpeg 缺失该组件。需有声时在 HW_DEC 加 aac_mediacodec,
        #       或由上层用 Android MediaCodec 自行解码。
        VIDEO_DEC=(vp8 vp9 theora mjpeg png bmp gif webp)
        AUDIO_DEC=(
            mp1float mp2float mp3float opus vorbis flac alac ape wavpack
            pcm_s8 pcm_u8 pcm_s16le pcm_s16be pcm_s24le pcm_s24be pcm_s32le
            pcm_f32le pcm_f64le pcm_alaw pcm_mulaw
        )
        ;;
    full)
        VIDEO_DEC=(
            h264 hevc mpeg4 mpeg1video mpeg2video
            msmpeg4v2 msmpeg4v3 vc1 wmv1 wmv2 wmv3 rv30 rv40 theora
            vp8 vp9
            mjpeg png bmp gif webp
        )
        AUDIO_DEC=(
            aac aac_latm mp1float mp2float mp3float opus vorbis flac
            ac3 eac3 dca truehd alac ape wavpack
            amrnb amrwb cook wmav1 wmav2 wmapro
            pcm_s8 pcm_u8 pcm_s16le pcm_s16be pcm_s24le pcm_s24be pcm_s32le
            pcm_f32le pcm_f64le pcm_alaw pcm_mulaw
            adpcm_ima_wav adpcm_ms
        )
        ;;
    *) echo "PROFILE 只能是 safe / full" >&2; exit 1 ;;
esac

# movtext: FFmpeg 7.1 组件名无下划线 (ff_movtext_decoder), mov_text 无效
SUB_DEC=(subrip srt ass ssa webvtt movtext dvdsub pgssub)

# MediaCodec 硬解包装 (实际解码由系统完成, 含 AV1; 不启用 dav1d)
HW_DEC=(
    h264_mediacodec hevc_mediacodec mpeg2_mediacodec mpeg4_mediacodec
    vp8_mediacodec vp9_mediacodec av1_mediacodec
)

# parser / bsf / demuxer 不是解码器, 两个 profile 都保留 (把码流送给 MediaCodec 需要)
PARSERS=(
    h264 hevc mpeg4video mpegvideo mpegaudio aac aac_latm ac3 dca flac
    opus vorbis vp8 vp9 av1 vc1 mjpeg
)

# 无独立 mp4 demuxer: mp4/m4a/3gp/mov 都由 mov 处理; webm 由 matroska 处理
# DASH 暂不支持 (dash demuxer 依赖 libxml2)
# hls 用于 m3u8 + mpegts/fMP4; crypto/data 用于 AES-128 加密分片与 EXT-X-MAP
# rtp/rtp/sdp 用于 RTP/RTSP 接收; image2 用于封面图解码
DEMUXERS=(
    mov matroska mpegts mpegps flv avi asf rm ogg wav hls rtsp rtp sdp
    mp3 aac flac aiff ac3 eac3 dts truehd amr ape wv caf
    h264 hevc mpegvideo vc1 ivf gif image2 image2pipe
    srt ass webvtt
)

# buffer/buffersink/abuffer/abuffersink 是 filter graph 必需锚点, 但不列入本白名单:
#   7.1.6 的 allfilters.c 里它们是 "extern  const" (双空格), configure 提取正则只认
#   单空格, 故 --list-filters 查不到它们; 它们也不在 FILTER_LIST, 不受
#   --disable-everything 影响, 默认就是启用的, 无需(也无法)显式 --enable-filter。
# eq 为 GPL 不启用; 亮度/饱和度用 hue, 对比度用 lutyuv/lutrgb 或渲染层处理
FILTERS=(
    null anull
    scale format aformat aresample volume atempo
    crop transpose hflip vflip rotate overlay
    hue colorchannelmixer lutyuv lutrgb
)

# vp9_superframe 是 7.1 规范名 (master 新版才更名为 vp9_superframe_segmenter)
# h264/hevc_mp4toannexb 供 MediaCodec 把 MP4 码流转成 Annex-B 送解码器
BSFS=(
    h264_mp4toannexb hevc_mp4toannexb aac_adtstoasc
    vp9_superframe vp9_superframe_split av1_frame_merge
    extract_extradata mpeg4_unpack_bframes
)

# https/tls/rtmps 依赖 TLS, 只有真正启用 OpenSSL 时才请求,
# 否则 configure 会打印一堆 "Disabled xxx because ..." 警告
BASE_PROTOCOLS=(file fd subfile async http httpproxy tcp udp rtp crypto data rtmp)
TLS_PROTOCOLS=(https tls rtmps)

join_by() { local IFS=,; echo "$*"; }

# -----------------------------------------------------------------------------
# configure 通用参数
# -----------------------------------------------------------------------------
COMMON_CONFIGURE_FLAGS=(
    --target-os=android
    --enable-cross-compile
    # 关键: FFmpeg 7.x 交叉编译时 host_cc 默认取系统 gcc, 版本太老会报
    # "Host compiler lacks C11 support"。显式用 NDK 自带裸 clang (host target,
    # 支持 C11), 免装系统包。
    --host-cc="${TOOLCHAIN}/bin/clang"
    --sysroot="${TOOLCHAIN}/sysroot"

    # 只出动态库, 便于最终用户替换库文件 (LGPL 要求)
    --enable-shared
    --disable-static
    --disable-doc
    --disable-ffmpeg --disable-ffplay --disable-ffprobe
    --disable-avdevice --disable-postproc
    # 禁用 ELF 符号版本 (android target 本身也会 disable symver), 保持 .so 简洁
    --disable-symver
    --disable-debug
    # 发布版 strip 掉符号, 减小 .so 体积
    --enable-stripping
    --enable-pic
    --enable-pthreads
    --enable-network
    # JNI 是 MediaCodec 硬解包装的依赖
    --enable-jni
    --enable-mediacodec
    --disable-vulkan

    # 先关掉全部组件, 再用下方 --enable-* 点名 (单写 enable 清单并不限制范围)
    --disable-everything
    # 关 autodetect 后外部库必须显式点名: zlib 是解封装/解码的硬依赖 (HLS AES、gzip 等)
    --disable-autodetect
    --enable-zlib

    --enable-decoder="$(join_by "${VIDEO_DEC[@]}" "${AUDIO_DEC[@]}" "${SUB_DEC[@]}" "${HW_DEC[@]}")"
    --enable-parser="$(join_by "${PARSERS[@]}")"
    --enable-demuxer="$(join_by "${DEMUXERS[@]}")"
    --enable-filter="$(join_by "${FILTERS[@]}")"
    --enable-bsf="$(join_by "${BSFS[@]}")"
    # --enable-protocol 在 build_arch 中按 OpenSSL 结果组装
)

# -----------------------------------------------------------------------------
# 辅助函数
# -----------------------------------------------------------------------------
log_info()  { echo -e "\033[1;32m[INFO]\033[0m $*"; }
log_warn()  { echo -e "\033[1;33m[WARN]\033[0m $*"; }
log_error() { echo -e "\033[1;31m[ERROR]\033[0m $*"; }

# 检查 ELF 所有 LOAD 段对齐 >= 16KB; 返回 0=对齐 1=未对齐 2=无法检查
# readelf -l 的 Align 是表头, 实际对齐值在每行 LOAD 的最后一列
check_page_align() {
    local file="$1" readelf="${TOOLCHAIN}/bin/llvm-readelf" a seen=0
    [[ -x "${readelf}" ]] || return 2
    while read -r a; do
        [[ -z "${a}" ]] && continue
        seen=1
        (( a >= 0x4000 )) || return 1
    done < <("${readelf}" -lW "${file}" 2>/dev/null | awk '$1 == "LOAD" {print $NF}')
    (( seen )) || return 2
    return 0
}

# 校验白名单名字是否存在于当前 FFmpeg 版本
validate_list() {
    local kind="$1"; shift
    local valid n bad=0
    valid="$("${FFMPEG_SRC_DIR}/configure" "--list-${kind}s" 2>/dev/null \
             | tr ' ' '\n' | sed -E "s/_${kind}\$//")"
    if [[ -z "${valid}" ]]; then
        log_error "无法获取 --list-${kind}s"; return 1
    fi
    for n in "$@"; do
        if ! grep -qxF -- "${n}" <<<"${valid}"; then
            log_error "无效的 ${kind} 名: ${n} (FFmpeg ${FFMPEG_VERSION} 中不存在)"
            bad=1
        fi
    done
    return "${bad}"
}

validate_components() {
    log_info "校验组件白名单 (PROFILE=${PROFILE})..."
    local rc=0
    validate_list decoder  "${VIDEO_DEC[@]}" "${AUDIO_DEC[@]}" "${SUB_DEC[@]}" "${HW_DEC[@]}" || rc=1
    validate_list parser   "${PARSERS[@]}"   || rc=1
    validate_list demuxer  "${DEMUXERS[@]}"  || rc=1
    validate_list filter   "${FILTERS[@]}"   || rc=1
    validate_list bsf      "${BSFS[@]}"      || rc=1
    validate_list protocol "${BASE_PROTOCOLS[@]}" "${TLS_PROTOCOLS[@]}" || rc=1
    (( rc == 0 )) || { log_error "白名单校验失败, 请修正后重试"; return 1; }
    log_info "白名单校验通过"
}

# configure 之后调用 (当前目录为构建目录): 确认没有 GPL / nonfree
verify_license() {
    local arch="$1" h="config.h"
    [[ -f "${h}" ]] || { log_error "找不到 ${h}"; return 1; }
    local flag
    for flag in GPL GPLV3 NONFREE; do
        if grep -qE "^#define CONFIG_${flag} 1" "${h}"; then
            log_error "${arch}: 配置含 ${flag}, 不符合 LGPL 商用要求"
            return 1
        fi
    done
    if grep -qE '^#define CONFIG_VERSION3 1' "${h}"; then
        LICENSE_STATUS["${arch}"]="LGPLv3"
    else
        LICENSE_STATUS["${arch}"]="LGPLv2.1+"
    fi
    log_info "${arch}: 许可证校验通过 (${LICENSE_STATUS[${arch}]})"
}

check_prerequisites() {
    log_info "检查编译环境..."
    [[ -n "${NDK_PATH}" ]] || { log_error "请先 export ANDROID_NDK_ROOT=/path/to/android-ndk"; exit 1; }
    [[ -d "${NDK_PATH}" ]] || { log_error "NDK 不存在: ${NDK_PATH}"; exit 1; }
    [[ -d "${TOOLCHAIN}" ]] || { log_error "找不到工具链: ${TOOLCHAIN}"; exit 1; }
    local entry dir prefix
    for entry in "${ARCHS[@]}"; do
        IFS='|' read -r dir _ prefix _ _ <<<"${entry}"
        [[ -x "${TOOLCHAIN}/bin/${prefix}${API_LEVEL}-clang" ]] || {
            log_error "找不到 ${dir} 编译器: ${prefix}${API_LEVEL}-clang, 请检查 NDK 与 API_LEVEL"; exit 1; }
    done
    command -v make >/dev/null || { log_error "未安装 make"; exit 1; }
    command -v tar  >/dev/null || { log_error "未安装 tar"; exit 1; }
    # 已有源码包时不需要联网工具, 别误报
    if [[ ! -f "${FFMPEG_TARBALL}" ]]; then
        command -v curl >/dev/null || command -v wget >/dev/null || {
            log_error "需要 curl 或 wget 下载源码"; exit 1; }
    fi
    if command -v nasm >/dev/null; then
        log_info "检测到 nasm, x86_64 将启用汇编优化"
    else
        log_warn "未检测到 nasm, x86_64 将禁用汇编 (仅影响模拟器性能)"
    fi
    log_info "环境检查通过: NDK=${NDK_PATH}, API=${API_LEVEL}, JOBS=${JOBS}, PROFILE=${PROFILE}"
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
    if [[ -n "${FFMPEG_SHA256}" ]]; then
        echo "${FFMPEG_SHA256}  ${FFMPEG_TARBALL}" | sha256sum -c - || {
            log_error "源码包 sha256 校验失败"; exit 1; }
    fi
    if [[ -d "${FFMPEG_SRC_DIR}" ]]; then
        log_info "源码目录已存在: ${FFMPEG_SRC_DIR}，跳过解压"
    else
        log_info "解压源码..."
        tar -xf "${FFMPEG_TARBALL}"
    fi
    # FFmpeg 不允许源码目录有 config.h 时进行 out-of-tree 编译;
    # 升级或复用旧目录时先清理残留 (无论新解压还是复用)
    if [[ -f "${FFMPEG_SRC_DIR}/config.h" ]]; then
        log_info "检测到源码目录残留 in-tree 配置，执行 make distclean..."
        ( cd "${FFMPEG_SRC_DIR}" && make distclean ) || {
            log_error "清理失败，请手动执行: cd ${FFMPEG_SRC_DIR} && make distclean"; exit 1; }
    fi
}

# 构建后检查: FFmpeg 库的 SONAME 形式 + 16KB 对齐
verify_outputs() {
    local arch="$1" libdir="$2"
    local readelf="${TOOLCHAIN}/bin/llvm-readelf"
    local lib soname rc so_bad=0 align_bad=0 count=0
    for lib in "${libdir}"/libav*.so "${libdir}"/libsw*.so; do
        [[ -f "${lib}" ]] || continue
        count=$((count + 1))
        soname="$("${readelf}" -d "${lib}" 2>/dev/null | sed -n 's/.*SONAME.*\[\(.*\)\].*/\1/p')"
        if [[ ! "${soname}" =~ ^lib[a-z]+\.so$ ]]; then
            log_warn "${arch}: $(basename "${lib}") SONAME=${soname:-<无>} 不是 libxxx.so 形式"
            so_bad=1
        fi
        rc=0; check_page_align "${lib}" || rc=$?
        if (( rc == 1 )); then
            log_warn "${arch}: $(basename "${lib}") LOAD 段对齐 < 16KB"
            align_bad=1
        fi
    done
    if (( count == 0 )); then
        SONAME_STATUS["${arch}"]="无产物"
        PAGE16_STATUS["${arch}"]="无产物"
        return 0
    fi
    if (( so_bad )); then SONAME_STATUS["${arch}"]="异常"; else SONAME_STATUS["${arch}"]="正常"; fi
    if (( align_bad )); then PAGE16_STATUS["${arch}"]="FFmpeg 未对齐"; else PAGE16_STATUS["${arch}"]="FFmpeg 已对齐"; fi
}

# 检查 OpenSSL 产物: 16KB 对齐 + SONAME 不带 .so.N
verify_openssl() {
    local libdir="$1" lib so rc
    local readelf="${TOOLCHAIN}/bin/llvm-readelf"
    for lib in libssl.so libcrypto.so; do
        [[ -e "${libdir}/${lib}" ]] || continue
        so="$("${readelf}" -d "${libdir}/${lib}" 2>/dev/null | sed -n 's/.*SONAME.*\[\(.*\)\].*/\1/p')"
        if [[ "${so}" =~ \.so\.[0-9] ]]; then
            log_warn "${lib} 的 SONAME=${so} 带版本号, Android 无法打包加载, 请用无版本 SONAME 重新构建 OpenSSL"
        fi
        rc=0; check_page_align "${libdir}/${lib}" || rc=$?
        if (( rc == 1 )); then
            log_warn "${lib} LOAD 段对齐 < 16KB, target Android 15+/64 位在 Google Play 2027-02-01 起将不合规"
        fi
    done
}

# 注意: 不要以 `build_arch ... || xxx` 方式调用, 否则 set -e 在函数内失效,
#       make 失败也不会中止。直接调用, 失败即退出。
build_arch() {
    local arch_entry="$1"
    local ARCH_DIR ARCH_CONFIG TOOLCHAIN_PREFIX CPU EXTRA_CFLAGS
    IFS='|' read -r ARCH_DIR ARCH_CONFIG TOOLCHAIN_PREFIX CPU EXTRA_CFLAGS <<<"${arch_entry}"
    log_info "==================== 编译 ${ARCH_DIR} (arch=${ARCH_CONFIG}, cpu=${CPU}) ===================="

    local start_dir; start_dir="$(pwd)"
    local ARCH_OUTPUT_DIR="${OUTPUT_BASE_DIR}/${ARCH_DIR}"
    local BUILD_DIR="${BUILD_BASE_DIR}/${ARCH_DIR}"
    mkdir -p "${ARCH_OUTPUT_DIR}"
    # 清掉旧的 FFmpeg 产物 (不动 openssl 子目录), 避免残留 .so.NN
    rm -rf "${ARCH_OUTPUT_DIR}"/lib/libav* "${ARCH_OUTPUT_DIR}"/lib/libsw* \
           "${ARCH_OUTPUT_DIR}"/include/libav* "${ARCH_OUTPUT_DIR}"/include/libsw*
    # out-of-tree: 每架构全新目录, 避免上一个架构的 config/目标文件残留
    rm -rf "${BUILD_DIR}"
    mkdir -p "${BUILD_DIR}"
    cd "${BUILD_DIR}"

    # NDK 里 bin/clang 仍是裸编译器 (host target), 没有 target triple, 必须用带 API 后缀的 wrapper
    local CC="${TOOLCHAIN}/bin/${TOOLCHAIN_PREFIX}${API_LEVEL}-clang"
    local CXX="${TOOLCHAIN}/bin/${TOOLCHAIN_PREFIX}${API_LEVEL}-clang++"
    [[ -x "${CC}" ]] || { log_error "编译器不存在: ${CC}"; exit 1; }
    log_info "CC=${CC}"

    # ---------------- OpenSSL 检测 ----------------
    local ssl_prefix="" ssl_libdir=""
    if [[ -n "${OPENSSL_ROOT_DIR}" ]]; then
        local candidate
        for candidate in \
            "${OPENSSL_ROOT_DIR}/${ARCH_DIR}" \
            "${OPENSSL_ROOT_DIR}/${ARCH_DIR}/openssl" \
            "${OPENSSL_ROOT_DIR}/openssl/${ARCH_DIR}"; do
            if [[ -f "${candidate}/include/openssl/ssl.h" ]]; then
                ssl_prefix="${candidate}"; break
            fi
        done
    else
        ssl_prefix="${OUTPUT_BASE_DIR}/${ARCH_DIR}/openssl"
    fi
    [[ -n "${ssl_prefix}" ]] && ssl_libdir="${ssl_prefix}/lib"

    local extra_cflags="${EXTRA_CFLAGS}"
    # 16KB page size: target Android 15+/64 位的 Google Play 要求 (2027-02-01 起强制);
    # common-page-size 一并设为 16KB
    local extra_ldflags="-Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384"
    local extra_libs=""
    local ssl_mode="disabled"

    if [[ "${ENABLE_OPENSSL}" != "false" ]]; then
        if [[ -n "${ssl_prefix}" && -f "${ssl_prefix}/include/openssl/ssl.h" && -d "${ssl_libdir}" ]]; then
            # OpenSSL 3 产物一般是 libssl.so.3 / libcrypto.so.3 + libssl.so 符号链接。
            # 如果用户只拷了带版本号的文件, 这里补上 -lssl/-lcrypto 需要的链接名。
            local lib_name ver_file
            for lib_name in libssl libcrypto; do
                if [[ ! -e "${ssl_libdir}/${lib_name}.so" ]]; then
                    ver_file=$(ls "${ssl_libdir}/${lib_name}.so."* 2>/dev/null | head -n1 || true)
                    [[ -n "${ver_file}" ]] && ln -s "$(basename "${ver_file}")" "${ssl_libdir}/${lib_name}.so"
                fi
            done
            # 两个都有时 clang 默认优先选 .so, 此处按同样优先级标注
            if [[ -e "${ssl_libdir}/libssl.so" && -e "${ssl_libdir}/libcrypto.so" ]]; then
                ssl_mode="shared"
            elif [[ -e "${ssl_libdir}/libssl.a" && -e "${ssl_libdir}/libcrypto.a" ]]; then
                ssl_mode="static"
            fi
        fi
        if [[ "${ssl_mode}" == "disabled" && "${ENABLE_OPENSSL}" == "true" ]]; then
            log_error "ENABLE_OPENSSL=true 但未找到 ${ARCH_DIR} 的 OpenSSL 产物 (查找: ${ssl_prefix:-${OPENSSL_ROOT_DIR}})"
            exit 1
        fi
    fi

    if [[ "${ssl_mode}" != "disabled" ]]; then
        extra_cflags="${extra_cflags} -I${ssl_prefix}/include"
        extra_ldflags="${extra_ldflags} -L${ssl_libdir} -Wl,-rpath-link,${ssl_libdir}"
        extra_libs="-lssl -lcrypto"
        log_info "启用 OpenSSL (${ssl_mode}): ${ssl_prefix}"
        [[ "${ssl_mode}" == "shared" ]] && verify_openssl "${ssl_libdir}"
    elif [[ "${ENABLE_OPENSSL}" == "false" ]]; then
        # 用户主动关闭, 不需要提示"请放置产物"
        log_info "OpenSSL 已显式禁用，https/rtmps 不可用"
    else
        # auto 模式确实没找到产物, 仍提示如何启用
        log_warn "auto 模式未找到 OpenSSL 产物，https/rtmps 不可用"
    fi
    SSL_STATUS["${ARCH_DIR}"]="${ssl_mode}"

    # 只在 SSL 可用时请求 https/tls/rtmps; 禁用时连请求都不发,
    # 避免 FFmpeg configure 输出 "Disabled tls_protocol because ..." 警告
    local -a proto_list=("${BASE_PROTOCOLS[@]}")
    [[ "${ssl_mode}" != "disabled" ]] && proto_list+=("${TLS_PROTOCOLS[@]}")

    # ---------------- 组装 configure 参数 ----------------
    local configure_flags=("${COMMON_CONFIGURE_FLAGS[@]}")
    configure_flags+=(
        --prefix="${ARCH_OUTPUT_DIR}"
        --arch="${ARCH_CONFIG}"
        --cpu="${CPU}"
        --cc="${CC}"
        --cxx="${CXX}"
        --ar="${TOOLCHAIN}/bin/llvm-ar"
        --nm="${TOOLCHAIN}/bin/llvm-nm"
        --ranlib="${TOOLCHAIN}/bin/llvm-ranlib"
        --strip="${TOOLCHAIN}/bin/llvm-strip"
        --enable-protocol="$(join_by "${proto_list[@]}")"
        # 不要再 -D__ANDROID_API__: 带 API 后缀的 clang wrapper 已自动定义,
        # 手动加会报满屏 macro redefined 警告
        --extra-cflags="${extra_cflags}"
        --extra-ldflags="${extra_ldflags}"
    )
    if [[ "${ssl_mode}" != "disabled" ]]; then
        # FFmpeg 官方视 OpenSSL 与 LGPL 兼容, 纯 LGPL 构建无需 --enable-version3,
        # 产物保持 LGPLv2.1+ (configure 仅在启用 GPL 时才强制 version3)
        configure_flags+=(--enable-openssl --extra-libs="${extra_libs}")
    fi

    # 汇编策略: x86 禁用 (32 位非 PIC 汇编链接错误); x86_64 有 nasm 则保留; arm 不受影响
    case "${ARCH_DIR}" in
        x86)
            log_info "x86 禁用汇编 (--disable-asm)"
            configure_flags+=(--disable-asm) ;;
        x86_64)
            if ! command -v nasm >/dev/null; then
                log_info "x86_64 无 nasm, 禁用汇编 (--disable-asm)"
                configure_flags+=(--disable-asm)
            fi ;;
    esac

    log_info "执行 configure (out-of-tree: ${BUILD_DIR})..."
    # 屏蔽宿主机 pkg-config, 防止 configure 误取宿主机库
    # (--disable-autodetect 只关自动探测, pkg-config 命中仍会拉进宿主机库)
    PKG_CONFIG_LIBDIR=/dev/null PKG_CONFIG_PATH= \
        "${FFMPEG_SRC_DIR}/configure" "${configure_flags[@]}"

    # 许可证校验: 含 GPL / nonfree 立即失败
    verify_license "${ARCH_DIR}"

    # 不改写 config.mak 的 SLIB* 变量: FFmpeg 的 android target 默认就输出
    # 单个 libxxx.so (无版本号、无软链、soname=libxxx.so), 正是 Android 所需。

    log_info "编译中 (make -j${JOBS})..."
    make -j"${JOBS}"
    make install

    verify_outputs "${ARCH_DIR}" "${ARCH_OUTPUT_DIR}/lib"
    cd "${start_dir}"
    log_info "${ARCH_DIR} 完成: ${ARCH_OUTPUT_DIR}"
}

create_summary() {
    log_info "==================== 编译摘要 (PROFILE=${PROFILE}) ===================="
    local entry dir
    for entry in "${ARCHS[@]}"; do
        IFS='|' read -r dir _ _ _ _ <<<"${entry}"
        [[ -n "${ARCH_FILTER}" && "${ARCH_FILTER}" != "${dir}" ]] && continue
        echo "架构 ${dir}:"
        if [[ -d "${OUTPUT_BASE_DIR}/${dir}/lib" ]]; then
            ls -lh "${OUTPUT_BASE_DIR}/${dir}/lib/"lib*.so 2>/dev/null \
                | awk '{print "  " $9 " (" $5 ")"}' || true
        else
            echo "  (未找到输出)"
        fi
        echo "  许可证: ${LICENSE_STATUS[${dir}]:-未检查}"
        echo "  SONAME: ${SONAME_STATUS[${dir}]:-未检查}"
        echo "  OpenSSL: ${SSL_STATUS[${dir}]:-disabled}"
        echo "  16KB: ${PAGE16_STATUS[${dir}]:-未检查}"
    done
    echo ""
    log_info "头文件: ${OUTPUT_BASE_DIR}/<arch>/include/"
    log_info "库文件: ${OUTPUT_BASE_DIR}/<arch>/lib/ (libxxx.so, 无版本号无软链, 可直接放进 jniLibs)"
    log_info ""
    log_info "=== 商用合规清单 (脚本无法代办) ==="
    log_info "1. 应用的开源许可页声明使用 FFmpeg (LGPL) 并附许可文本; 启用 OpenSSL 时一并声明 Apache-2.0"
    log_info "2. 提供所用 FFmpeg 源码的获取方式, 并附本脚本 (含 configure 参数)"
    log_info "3. 不静态链接进闭源代码; 如修改 FFmpeg 源码需公开修改"
    log_info "4. 保留库内版权与 NOTICE 信息"
    if [[ "${PROFILE}" == "safe" ]]; then
        log_info "5. safe 档: H.264/HEVC/AAC/AC3/DTS 无软解, 需由系统 MediaCodec/上层解码, 请确认播放器已覆盖"
    else
        log_info "5. full 档: 含 H.264/HEVC/AAC/AC3/DTS 软解, LGPL 不授予专利许可, 请让法务评估"
    fi
    log_info "6. 建议用样片回归测试 (mp4/mkv/ts/flv/avi/rmvb/HLS/字幕/封面图) 验证白名单无遗漏"
}

# -----------------------------------------------------------------------------
# 主流程
# -----------------------------------------------------------------------------
main() {
    [[ "${ENABLE_OPENSSL}" == "auto" || "${ENABLE_OPENSSL}" == "true" || "${ENABLE_OPENSSL}" == "false" ]] || {
        log_error "ENABLE_OPENSSL 只能是 auto / true / false"; exit 1; }

    log_info "================================================================="
    log_info "FFmpeg ${FFMPEG_VERSION} Android 播放器专用编译开始"
    # 先校验开关取值, 避免先打印出无效值再报错
    log_info "PROFILE: ${PROFILE}"
    log_info "NDK: ${NDK_PATH}"
    log_info "API Level: ${API_LEVEL}"
    log_info "输出目录: ${OUTPUT_BASE_DIR}"
    log_info "构建目录: ${BUILD_BASE_DIR}"
    log_info "OpenSSL/HTTPS: ${ENABLE_OPENSSL}"
    log_info "================================================================="

    check_prerequisites
    download_ffmpeg
    validate_components || exit 1

    local arch_entry dir
    for arch_entry in "${ARCHS[@]}"; do
        IFS='|' read -r dir _ _ _ _ <<<"${arch_entry}"
        [[ -n "${ARCH_FILTER}" && "${ARCH_FILTER}" != "${dir}" ]] && continue
        build_arch "${arch_entry}"
    done
    create_summary
    log_info "所有架构编译完成！"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi