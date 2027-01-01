#!/usr/bin/env bash
# Runs FFmpeg's own configure script and make, with Zig as the C compiler, for a target, and keeps what the Zig build needs from
# the result in config/<zig-target>/. See generate-config.md.
set -euo pipefail

if [ $# -lt 1 ] || [ "$1" = "--help" ]; then
    echo "Usage: generate-config.sh <zig-target> [<libc-file>]" >&2
    echo "  <zig-target>  x86_64-linux-gnu, aarch64-linux-gnu, x86_64-linux-android, aarch64-linux-android," >&2
    echo "                x86_64-windows-gnu, aarch64-windows-gnu, x86_64-windows-msvc, x86_64-macos, aarch64-macos," >&2
    echo "                aarch64-ios, aarch64-ios-simulator or x86_64-ios-simulator (a Mac with Xcode only)" >&2
    echo "  <libc-file>   Zig's libc file for the NDK, required for the Android targets" >&2
    exit 1
fi

ZIG_TARGET="$1"
LIBC_FILE="${2:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
FFMPEG_DIR="$SCRIPT_DIR/vendor/ffmpeg"
WORK_DIR="$REPO_ROOT/tmp/ffmpeg-config/$ZIG_TARGET"
OUTPUT_DIR="$SCRIPT_DIR/config/$ZIG_TARGET"

if [ ! -f "$FFMPEG_DIR/configure" ]; then
    echo "ERROR: third-party/ffmpeg/vendor/ffmpeg is not there. Run third-party/ffmpeg/update-ffmpeg.sh." >&2
    exit 1
fi

ZIG="$(command -v zig)"
# The target the compiler is given. On Linux with glibc it names the glibc version, so the answers are for the headers of that version
# whatever glibc the machine running this script has: 2.35 is old enough that a program built from them runs where glibc is newer,
# and new enough that the headers glibc later removed (such as sys/sysctl.h, gone in 2.32) are not counted on.
COMPILER_TARGET="$ZIG_TARGET"
case "$ZIG_TARGET" in
    x86_64-linux-gnu | aarch64-linux-gnu)
        COMPILER_TARGET="$ZIG_TARGET.2.35"
        ;;
esac
EXTRA_LDFLAGS=""
# The suffix of a program's file name, which names the programs make is asked to plan.
EXECUTABLE_SUFFIX=""
# The prefix and suffix of a static library's file name, which name the libraries make is asked to plan.
LIBRARY_PREFIX="lib"
LIBRARY_SUFFIX=".a"
# Extra arguments for the compiler: the iOS SDK, which Zig does not ship and which Xcode provides.
SDK_ARGUMENT=""
case "$ZIG_TARGET" in
    x86_64-linux-gnu)
        TARGET_ARGUMENTS=(--arch=x86_64 --target-os=linux)
        ;;
    aarch64-linux-gnu)
        TARGET_ARGUMENTS=(--arch=aarch64 --target-os=linux)
        ;;
    x86_64-linux-android | aarch64-linux-android)
        TARGET_ARGUMENTS=(--arch="${ZIG_TARGET%%-*}" --target-os=android)
        if [ -z "$LIBC_FILE" ]; then
            echo "ERROR: $ZIG_TARGET needs the NDK's libc file as the second argument (see apps/photosphere/scripts/android-common.sh)." >&2
            exit 1
        fi
        # Zig has no C library for Android; the libc file names the NDK's. Linking an executable (which configure's checks do)
        # needs the dynamic form, because the NDK's libc is a shared library.
        export ZIG_LIBC="$(cd "$(dirname "$LIBC_FILE")" && pwd)/$(basename "$LIBC_FILE")"
        EXTRA_LDFLAGS="-dynamic"
        ;;
    x86_64-windows-gnu)
        TARGET_ARGUMENTS=(--arch=x86_64 --target-os=mingw32)
        EXECUTABLE_SUFFIX=".exe"
        ;;
    x86_64-windows-msvc)
        # win64 rather than mingw32, so that configure takes the C library to be Microsoft's, which it also checks the compiler
        # for. The compiler is Zig for the MSVC target, which reads the Windows SDK's headers, so this runs only on Windows with
        # Visual Studio or its Build Tools.
        TARGET_ARGUMENTS=(--arch=x86_64 --target-os=win64)
        # configure names the static libraries of win64 as MSVC does (avutil.lib).
        LIBRARY_PREFIX=""
        LIBRARY_SUFFIX=".lib"
        EXECUTABLE_SUFFIX=".exe"
        ;;
    aarch64-windows-gnu)
        TARGET_ARGUMENTS=(--arch=aarch64 --target-os=mingw32)
        EXECUTABLE_SUFFIX=".exe"
        ;;
    x86_64-macos)
        TARGET_ARGUMENTS=(--arch=x86_64 --target-os=darwin)
        ;;
    aarch64-macos)
        TARGET_ARGUMENTS=(--arch=aarch64 --target-os=darwin)
        ;;
    aarch64-ios | aarch64-ios-simulator | x86_64-ios-simulator)
        if ! command -v xcrun >/dev/null 2>&1; then
            echo "ERROR: $ZIG_TARGET needs Apple's iOS SDK, which only a Mac with Xcode has (xcrun was not found)." >&2
            exit 1
        fi
        case "$ZIG_TARGET" in
            aarch64-ios)
                SDK_NAME="iphoneos"
                ;;
            *)
                SDK_NAME="iphonesimulator"
                ;;
        esac
        case "$ZIG_TARGET" in
            x86_64-*)
                TARGET_ARGUMENTS=(--arch=x86_64 --target-os=darwin)
                ;;
            *)
                TARGET_ARGUMENTS=(--arch=aarch64 --target-os=darwin)
                ;;
        esac
        SDK_PATH="$(xcrun --sdk "$SDK_NAME" --show-sdk-path)"
        SDK_ARGUMENT="--sysroot=$SDK_PATH"
        # Zig ships no C library for iOS and finds neither the SDK's headers nor its libSystem from the sysroot alone, so it is given a
        # libc file naming the SDK's usr/include and usr/lib, as third-party/zlib-ng/support/apple-sdk.zig gives the build.
        mkdir -p "$WORK_DIR"
        printf 'include_dir=%s/usr/include\nsys_include_dir=%s/usr/include\ncrt_dir=%s/usr/lib\nmsvc_lib_dir=\nkernel32_lib_dir=\ngcc_dir=\n' "$SDK_PATH" "$SDK_PATH" "$SDK_PATH" > "$WORK_DIR/libc.txt"
        export ZIG_LIBC="$WORK_DIR/libc.txt"
        ;;
    *)
        echo "ERROR: unknown target '$ZIG_TARGET'." >&2
        exit 1
        ;;
esac

mkdir -p "$WORK_DIR/bin" "$WORK_DIR/build" "$WORK_DIR/tmp"
# configure makes its test programs in the temporary directory, which is under the work directory and not the machine's.
export TMPDIR="$WORK_DIR/tmp"

# Configure takes the compiler as one program, so Zig's is wrapped. The host compiler makes the programs FFmpeg's make runs while it
# builds, so it is for this machine.
cat > "$WORK_DIR/bin/cc" <<WRAPPER
#!/bin/sh
# configure gives the linker options Zig's linker does not take (Apple's -Wl,-dynamic,-search_paths_first and the Windows executable
# options of mingw), so they are left out of the link tests it makes.
for argument; do
    shift
    case "\$argument" in
        -Wl,-dynamic,-search_paths_first | -Wl,--pic-executable,-e,mainCRTStartup)
            ;;
        *)
            set -- "\$@" "\$argument"
            ;;
    esac
done
exec "$ZIG" cc -target $COMPILER_TARGET $SDK_ARGUMENT "\$@"
WRAPPER
printf '#!/bin/sh\nexec env -u ZIG_LIBC "%s" cc "$@"\n' "$ZIG" > "$WORK_DIR/bin/host-cc"
printf '#!/bin/sh\nexec "%s" ar "$@"\n' "$ZIG" > "$WORK_DIR/bin/ar"
printf '#!/bin/sh\nexec "%s" ranlib "$@"\n' "$ZIG" > "$WORK_DIR/bin/ranlib"
# Zig has no nm, so the machine's own is used. configure reads the prefix C symbols get in the target's objects from it (an
# underscore on macOS and iOS), so it must read the target's object format: GNU nm on Linux does not read Mach-O, which is one reason
# the Apple targets are generated on a Mac.
NM="$(command -v nm)" || {
    echo "ERROR: there is no nm on the path, which configure needs to find the prefix of C symbols." >&2
    exit 1
}
printf '#!/bin/sh\nexec "%s" "$@"\n' "$NM" > "$WORK_DIR/bin/nm"
chmod +x "$WORK_DIR/bin/cc" "$WORK_DIR/bin/host-cc" "$WORK_DIR/bin/ar" "$WORK_DIR/bin/ranlib" "$WORK_DIR/bin/nm"

# zlib is the same zlib-ng the rest of the program is built over, built for the target by its own build in third-party/zlib-ng, which
# installs it under a directory named after the target.
ZLIB_DIR="$WORK_DIR/zlib"
(cd "$REPO_ROOT/third-party/zlib-ng" && zig build ${LIBC_FILE:+--libc "$LIBC_FILE"} -Dtarget="$ZIG_TARGET" -p "$ZLIB_DIR")
# Linked to as zlib/include and zlib/lib, because configure writes the paths it is given into config.h, which is kept in the
# repository and so names no target.
ZLIB_TARGET_DIR="$(basename "$(find "$ZLIB_DIR" -mindepth 1 -maxdepth 1 -type d)")"
ln -sfn "$ZLIB_TARGET_DIR/include" "$ZLIB_DIR/include"
ln -sfn "$ZLIB_TARGET_DIR/lib" "$ZLIB_DIR/lib"

# The paths in the arguments are relative to the directory configure runs in, because configure writes its arguments into config.h
# and a path of this machine would end up in a file that is kept in the repository.

# What is built is what the app runs and nothing else, because every demuxer, decoder and parser is code that reads files the app
# was handed, from an import or over LAN share, and a part that is not built cannot be attacked. --disable-everything turns every
# component off, and the lists below turn back on exactly what the app uses:
#
# - Demuxers, for the containers phones and cameras record into: mov (MP4, MOV, M4V, 3GP and 3G2, and HEIC and HEIF stills, which
#   are the same ISO media format), matroska (MKV and WebM), avi (older cameras' AVI), mpegps (MPG, MPEG and VOB from older
#   cameras and camcorders), asf (WMV from older Windows phones and cameras) and dv (DV from MiniDV camcorders), with mpegvideo,
#   the demuxer of raw MPEG-1 and MPEG-2 video, because mpegps names the codec of a video
#   stream by asking the raw video demuxers which of them reads its first packets, and finds no codec without it. The import takes
#   any file whose content type is video/, and one in any other container is refused because no demuxer reads it.
# - Decoders, for the video in those containers: h264 and hevc (every current phone, and the tiles of a HEIC), vp8 and vp9 (WebM),
#   mpeg4 and h263 (older phones' MP4 and 3GP), mjpeg (cameras' AVI and MOV), mpeg1video and mpeg2video (MPG and VOB), prores
#   (a Pro iPhone's ProRes), wmv1, wmv2, wmv3, vc1 and vc1image (WMV), msmpeg4v1, msmpeg4v2 and msmpeg4v3 (Microsoft's MPEG-4, in older
#   WMV and AVI), dvvideo (DV in its own files, AVI and MOV) and asv2 (ASUS V2, in AVI from ASUS video capture cards). The WMA decoders wmav1, wmav2 and wmapro are built so a WMV keeps
#   reading as it did before the trim. There is no other audio decoder: ffprobe reports an audio stream and its codec from the container without
#   one, and the ffmpeg program never decodes the audio of a file it turns into a JPEG. There is no AV1 decoder: FFmpeg's own
#   decodes only through hardware acceleration, which is not built.
# - Parsers, which ffprobe and ffmpeg use to find the size and the frames of a stream the container does not describe in full:
#   h264, hevc, vp8, vp9, mpeg4video, h263, mjpeg, mpegvideo (MPEG-1 and MPEG-2) and vc1. The bitstream filters the decoders need
#   (vp9_superframe_split) are turned on by configure itself.
# - For output only what writing one JPEG takes: the mjpeg encoder, the image2 muxer and the filters a conversion to one picture
#   uses. xstack is one of those filters because a phone's HEIC is a grid of tiles, which the ffmpeg program joins with xstack
#   whenever it opens one, and fails to open the file at all without it. ImageMagick is built without HEIC support, so FFmpeg is
#   what turns a HEIC into a picture the app can work with.
# - The file protocol, and no other.
#
# No external library but zlib, no hardware acceleration, no network and no devices. The result is licensed LGPL version 2.1 or
# later: configure says so at its end, and none of its --enable-gpl or --enable-nonfree options is given.
cd "$WORK_DIR/build"
"$FFMPEG_DIR/configure" \
    --cc=../bin/cc --host-cc=../bin/host-cc --ar=../bin/ar --ranlib=../bin/ranlib --nm=../bin/nm \
    --enable-cross-compile "${TARGET_ARGUMENTS[@]}" \
    --extra-cflags=-I../zlib/include --extra-ldflags="-L../zlib/lib $EXTRA_LDFLAGS" \
    --disable-autodetect --enable-zlib \
    --disable-doc --disable-debug --disable-network --disable-avdevice \
    --disable-x86asm --disable-everything \
    --enable-demuxer=mov,matroska,avi,mpegps,mpegvideo,asf,dv \
    --enable-decoder=h264,hevc,vp8,vp9,mpeg4,h263,mjpeg,mpeg1video,mpeg2video,prores,wmv1,wmv2,wmv3,vc1,vc1image,msmpeg4v1,msmpeg4v2,msmpeg4v3,dvvideo,asv2,wmav1,wmav2,wmapro \
    --enable-parser=h264,hevc,vp8,vp9,mpeg4video,h263,mjpeg,mpegvideo,vc1 \
    --enable-encoder=mjpeg \
    --enable-muxer=image2 \
    --enable-protocol=file \
    --enable-filter=buffer,buffersink,scale,format,null,nullsink,transpose,hflip,vflip,rotate,fps,trim,setpts,crop,xstack \
    > configure.log 2>&1 || {
    echo "ERROR: configure failed. See $WORK_DIR/build/configure.log" >&2
    exit 1
}

# configure decides HAVE_SYSCTL by linking a call to sysctl, and Zig's stand-in for glibc has every symbol glibc ever had,
# including the ones it keeps only for programs built long ago. glibc 2.32 and later have neither the header nor a function a new
# program can link, so on Linux with glibc the answer is wrong and is corrected here. FFmpeg uses sysctl for BSD and macOS only.
case "$ZIG_TARGET" in
    x86_64-linux-gnu | aarch64-linux-gnu)
        sed -i.bak 's/^#define HAVE_SYSCTL 1$/#define HAVE_SYSCTL 0/' config.h
        ;;
esac

# With HAVE_COMMANDLINETOARGVW the command line programs on Windows throw away the arguments main is called with and read the
# process's own command line instead (prepare_app_arguments in fftools/cmdutils.c). The programs are called as functions here, with
# arguments of their own, inside a process whose command line is something else, so it is turned off. configure has no option for it.
case "$ZIG_TARGET" in
    *-windows-*)
        sed -i.bak 's/^#define HAVE_COMMANDLINETOARGVW 1$/#define HAVE_COMMANDLINETOARGVW 0/' config.h
        ;;
esac

# The files configure and make write that the sources include or that are lists of the components, and the sources of the
# resources of the command line programs, which make writes from files it compresses.
mkdir -p fftools/resources
make V=1 libavutil/ffversion.h fftools/resources/graph.html.c fftools/resources/graph.css.c > make-generated.log 2>&1 || {
    echo "ERROR: make could not write the generated files. See $WORK_DIR/build/make-generated.log" >&2
    exit 1
}

# The commands make would run to build the libraries and the two programs hold which source files are built and with which flags.
libraries=()
for library in avutil avcodec avformat swscale swresample avfilter; do
    libraries+=("lib$library/$LIBRARY_PREFIX$library$LIBRARY_SUFFIX")
done
make -n -B V=1 "${libraries[@]}" \
    "ffmpeg_g$EXECUTABLE_SUFFIX" "ffprobe_g$EXECUTABLE_SUFFIX" > make-plan.log 2>&1 || {
    echo "ERROR: make could not plan the build. See $WORK_DIR/build/make-plan.log" >&2
    exit 1
}

# The plan names the sources relative to the source directory FFmpeg's make was started for ("src/" or "./src/"), or, on Windows, where
# configure cannot make the src link, by the source directory's own path.
sed -i.bak -e 's| \./src/| src/|g' -e "s| $FFMPEG_DIR/| src/|g" make-plan.log

rm -f "$WORK_DIR/lists.txt" "$WORK_DIR/flags.txt" "$WORK_DIR/fftools-flags.txt" "$WORK_DIR/includes.txt"
{
    # A line per source file of a library: the library, then the path under vendor/ffmpeg.
    grep ' -c -o ' make-plan.log | grep -v 'ffbuild/bin2c' | sed -n 's|^.* -c -o [^ ]* src/\([^ ]*\)$|\1|p' | while read -r source; do
        case "$source" in
            fftools/*)
                ;;
            *)
                printf '%s %s\n' "${source%%/*}" "$source"
                ;;
        esac
    done
    # A line per object of each program: the program, then the object's path (the source has the same path with .c).
    for program in ffmpeg ffprobe; do
        grep -- " -o ${program}_g$EXECUTABLE_SUFFIX " make-plan.log | tr ' ' '\n' | grep '^fftools/.*\.o$' | grep -v 'fftools/fftoolsres.o' | while read -r object; do
            printf '%s %s\n' "$program" "${object%.o}"
        done
    done
} > "$WORK_DIR/lists.txt"

# The compiler flags a file is built with: the preprocessor and optimisation flags of one compile command, without the warnings
# FFmpeg asks for (the ones that switch a warning off stay, because they keep clang from stopping at code FFmpeg's own build
# accepts), the dependency files, the include directories (the Zig build adds its own), the file names and -options:strict (an
# option of Microsoft's compiler, which configure adds when the compiler targets MSVC and which clang reads as -o). The libraries and the
# command line programs are built with different flags (only the libraries define HAVE_AV_CONFIG_H).
flags_of() {
    grep " -c -o $1 " make-plan.log | head -1 | tr ' ' '\n' | grep -v '^$' | grep -v -e '^-I' -e '^-MMD$' -e '^-MF$' -e '^-options:strict$' -e '^-MT$' -e '^-c$' -e '^-o$' -e '\.d$' -e '\.o$' -e '\.c$' -e '/cc$' -e '^-Q' | awk '!/^-W/ || /^-Wno-/'
}
flags_of libavutil/adler32.o > "$WORK_DIR/flags.txt"
flags_of fftools/ffmpeg_opt.o > "$WORK_DIR/fftools-flags.txt"
# The include directories under the source directory that configure adds for what the C library lacks (compat/stdbit for stdbit.h,
# compat/dispatch_semaphore on macOS), a directory a line, relative to vendor/ffmpeg.
grep " -c -o libavutil/adler32.o " make-plan.log | head -1 | tr ' ' '\n' | sed -n -e 's|^-I\(\./\)\{0,1\}src/\(.\{1,\}\)$|\2|p' -e 's|^-I.*/vendor/ffmpeg/\(.\{1,\}\)$|\1|p' > "$WORK_DIR/includes.txt"

mkdir -p "$OUTPUT_DIR/libavutil" "$OUTPUT_DIR/libavcodec" "$OUTPUT_DIR/libavformat" "$OUTPUT_DIR/libavfilter" "$OUTPUT_DIR/fftools/resources"
cp config.h config_components.h "$OUTPUT_DIR/"
cp libavutil/avconfig.h libavutil/ffversion.h "$OUTPUT_DIR/libavutil/"
cp libavcodec/codec_list.c libavcodec/parser_list.c libavcodec/bsf_list.c "$OUTPUT_DIR/libavcodec/"
cp libavformat/demuxer_list.c libavformat/muxer_list.c libavformat/protocol_list.c "$OUTPUT_DIR/libavformat/"
cp libavfilter/filter_list.c "$OUTPUT_DIR/libavfilter/"
cp fftools/resources/graph.html.c fftools/resources/graph.css.c "$OUTPUT_DIR/fftools/resources/"
cp "$WORK_DIR/lists.txt" "$WORK_DIR/flags.txt" "$WORK_DIR/fftools-flags.txt" "$WORK_DIR/includes.txt" "$OUTPUT_DIR/"
echo "Wrote $OUTPUT_DIR"
