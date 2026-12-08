#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: ./build.sh <command>

Commands:
    setup      One-time: submodule init, BoringSSL fetch+build, CMake configure (release)
    lib        Build libquicsrt (+ libsrt, lsquic)
    test       Run tests via ctest (release)
    install    Stage a cmake --install tree ([prefix], default build/release/stage)
    ffmpeg     Build patched upstream FFmpeg with the quicsrt protocol AND the
               system libsrt (--enable-libsrt): stages the shared libquicsrt.so
               (C-ABI-only exports) so both protocols coexist in one binary
               NOTE: re-run this after EVERY libquicsrt rebuild (./build.sh lib,
               a deps/srt bump, ...): FFmpeg loads the staged libquicsrt.so,
               which only this command refreshes

Environment:
    QUICSRT_ENABLE_WT=OFF  setup without WebTransport: skips BoringSSL and
                          configures CMake with -DQUICSRT_ENABLE_WT=OFF
                          (M0/CI fast path, no lsquic either)
EOF
}

# Pinned to the 0.20261105.0 release, deliberately ahead of the BoringSSL
# revision lsquic's CI builds against: from 0.20260713.0 on, the default
# supported_groups puts X25519MLKEM768 first, which is what makes the WT
# tunnel's key exchange post-quantum (lsquic configures no groups itself).
# tests/tls_groups_test.cpp fails if that default ever regresses.
BORINGSSL_COMMIT=3dc4b63808921e914a3fb1fa61869abc3938781b

# Pinned FFmpeg master snapshot: the quicsrt protocol patch
# (examples/ffmpeg/) is cut against master for upstream submission, so the
# local gate builds that same snapshot. Deliberately pinned for
# reproducibility; bumping = update the SHA, re-verify ./build.sh ffmpeg
# + the golden gate. deps/ffmpeg is fetched (not a submodule, gitignored)
# and the committed patch is applied on top.
FFMPEG_MASTER_COMMIT=f8bb61cd57a714b4eb8a9f8002dbb5214eed48c7

# deps/boringssl is fetched (not a submodule, gitignored) and built
# out-of-source; idempotent: no-op clone when the pin matches, fetch+checkout
# otherwise, incremental rebuild when already built.
setup_boringssl() {
    if [ ! -d deps/boringssl/.git ]; then
        git clone https://github.com/google/boringssl.git deps/boringssl
    fi
    if [ "$(git -C deps/boringssl rev-parse HEAD)" != "$BORINGSSL_COMMIT" ]; then
        git -C deps/boringssl fetch origin
        git -C deps/boringssl checkout -f "$BORINGSSL_COMMIT"
    fi
    # POSITION_INDEPENDENT_CODE: the archives must link into the shared
    # libquicsrt.so flavor (QUICSRT_BUILD_SHARED); harmless for static
    # consumers.
    cmake -S deps/boringssl -B deps/boringssl/build \
        -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON
    cmake --build deps/boringssl/build -j "$(nproc)"
}

# Stage a cmake --install tree: libquicsrt.a + static dep chain + headers +
# quicsrt.pc under the given prefix (default build/release/stage). The
# ffmpeg target points pkg-config at <stage>/lib/pkgconfig.
stage_install() {
    local prefix="${1:-$PWD/build/release/stage}"
    cmake --install build/release --prefix "$prefix"
}

# The shared C-ABI flavor staged for FFmpeg: libquicsrt.so exports only
# quicsrt_* (cmake/quicsrt_shared.map); the srt fork, lsquic, and BoringSSL
# are baked in as local symbols. This is what lets the same ffmpeg binary
# also link a system libsrt (--enable-libsrt) - two srt copies in one
# process must not share the flat srt_* namespace.
build_shared() {
    cmake -S . -B build/shared -DCMAKE_BUILD_TYPE=Release -DQUICSRT_BUILD_SHARED=ON
    cmake --build build/shared --target quicsrt -j "$(nproc)"
    cmake --install build/shared --prefix build/shared/stage
    # The srt and lsquic submodules' own install rules leak their headers,
    # static archives, and a non-relocatable srt.pc into the stage. Prune:
    # this prefix must export exactly the quicsrt C ABI, and pkg-config
    # `srt` has to keep resolving to the system for --enable-libsrt.
    rm -rf build/shared/stage/include/srt \
           build/shared/stage/include/lsquic \
           build/shared/stage/lib/libsrt.a \
           build/shared/stage/lib/liblsquic.a \
           build/shared/stage/lib/pkgconfig/srt.pc \
           build/shared/stage/lib/pkgconfig/haisrt.pc \
           build/shared/stage/bin \
           build/shared/stage/share
}

# Patched upstream FFmpeg with the quicsrt:// protocol (examples/ffmpeg/).
# deps/ffmpeg is fetched (gitignored) at the pinned master snapshot, the
# committed patch applied, and ffmpeg + ffprobe built against the staged
# shared libquicsrt.so's quicsrt.pc (build_shared above) PLUS the system
# libsrt (--enable-libsrt) - one binary, both protocols, no shared
# symbols between the two srt copies. Idempotent: skips the clone when
# the pin matches, the apply when the tree is already patched, and the
# compile is incremental.
build_ffmpeg() {
    local patch="examples/ffmpeg/0001-avformat-add-libquicsrt-protocol.patch"
    local repo_dir="$PWD"

    [ -f deps/boringssl/build/libssl.a ] || {
        echo "build.sh: ffmpeg: BoringSSL not built (run ./build.sh setup with QUICSRT_ENABLE_WT=ON)" >&2
        exit 1
    }

    build_shared
    [ -f "$repo_dir/build/shared/stage/lib/pkgconfig/quicsrt.pc" ] || {
        echo "build.sh: ffmpeg: staged quicsrt.pc missing" >&2
        exit 1
    }

    # A raw SHA can't be used with `git clone --branch`, so init + fetch
    # the pin directly. reset+clean matter: an already-patched tree would
    # otherwise leave the patch's untracked files (libquicsrt.c) behind,
    # breaking the apply step below.
    if [ ! -d deps/ffmpeg/.git ]; then
        git init -q deps/ffmpeg
        git -C deps/ffmpeg remote add origin https://github.com/FFmpeg/ffmpeg.git
    fi
    if [ "$(git -C deps/ffmpeg rev-parse HEAD)" != "$FFMPEG_MASTER_COMMIT" ]; then
        git -C deps/ffmpeg fetch --depth 1 origin "$FFMPEG_MASTER_COMMIT"
        git -C deps/ffmpeg checkout -f --detach "$FFMPEG_MASTER_COMMIT"
        git -C deps/ffmpeg reset --hard HEAD
        # -x: build artifacts (*.o/*.d) are gitignored; without -x they
        # survive a pin bump and dangle against the new sources (stale
        # .d files reference removed .c files and break the build).
        git -C deps/ffmpeg clean -fdqx
    fi

    if [ ! -f deps/ffmpeg/libavformat/libquicsrt.c ]; then
        git -C deps/ffmpeg apply "$repo_dir/$patch"
    fi

    # libx264 for the golden output command (install when missing).
    if ! pkg-config --exists x264; then
        echo "build.sh: ffmpeg: installing libx264-dev..."
        sudo apt-get install -y libx264-dev || {
            echo "build.sh: ffmpeg: libx264-dev unavailable; the golden gate cannot run" >&2
            exit 1
        }
    fi

    # System srt for --enable-libsrt: the coexistence pair of quicsrt://.
    # Checked WITHOUT the staged prefix on PKG_CONFIG_PATH (that env is
    # configure-only below), so this probes the system module.
    if ! pkg-config --exists srt; then
        echo "build.sh: ffmpeg: installing libsrt-openssl-dev (system srt for --enable-libsrt)..."
        sudo apt-get install -y libsrt-openssl-dev || {
            echo "build.sh: ffmpeg: libsrt-openssl-dev unavailable; coexistence cannot build" >&2
            exit 1
        }
    fi

    (cd deps/ffmpeg && PKG_CONFIG_PATH="$repo_dir/build/shared/stage/lib/pkgconfig" ./configure \
        --enable-gpl --enable-libx264 --enable-libquicsrt --enable-libsrt)
    make -C deps/ffmpeg -j "$(nproc)" ffmpeg ffprobe
    echo "build.sh: ffmpeg: binaries at deps/ffmpeg/ffmpeg and deps/ffmpeg/ffprobe"
}


case "${1:-}" in
    setup)
        # lsquic declares the ls-qpack and ls-hpack submodules, so --recursive
        git submodule update --init --recursive
        wt="${QUICSRT_ENABLE_WT:-ON}"
        if [ "$wt" = "ON" ]; then
            setup_boringssl
        fi
        cmake --preset release -DQUICSRT_ENABLE_WT="$wt"
        ;;
    lib)
        cmake --build --preset release
        ;;
    test)
        ctest --preset release
        ;;
    install)
        stage_install "${2:-}"
        ;;
    ffmpeg)
        build_ffmpeg
        ;;
    -h | --help | help)
        usage
        ;;
    *)
        usage >&2
        exit 1
        ;;
esac
