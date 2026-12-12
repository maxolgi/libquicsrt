# libquicsrt

C++ client library for QuicSRT (SRT live streaming over HTTP/3
WebTransport): Publisher/Subscriber façades with a blocking,
exception-free API, an extern-C ABI (`include/quicsrt/quicsrt_c.h`) for
FFmpeg's `quicsrt://` protocol, talking to any QuicSRT gateway.

## Build & test

    ./build.sh setup     # one-time: submodule init + BoringSSL build + cmake configure
    ./build.sh lib       # build everything (ninja, build/release)
    ./build.sh test      # ctest --preset release; no external services needed

- Order matters: `setup` once, then `lib`/`test` freely.
- After any libquicsrt rebuild (including a deps/srt bump), re-run
  `./build.sh ffmpeg`: the FFmpeg gate loads the staged `libquicsrt.so`,
  which only that command refreshes - a stale stage runs the old fork.
- `QUICSRT_ENABLE_WT=OFF ./build.sh setup` = srt-only fast path (no
  BoringSSL, no lsquic, no WebTransport code) for quick iteration.
- Single test: `ctest --preset release -R capsule_test`.
- Sanitizers: `cmake --preset asan && cmake --build --preset asan &&
  ctest --preset asan` (likewise `tsan`; suppression file
  `cmake/tsan.supp`). CI runs release + asan + tsan.
- Toolchain: gcc 13+, CMake 3.24+, ninja, nasm and go (BoringSSL),
  zlib1g-dev.

## Live gateway (supervisord)

Live testing uses the supervised `QuicSRT-gateway` (test stream
`browsertest` from its test publisher). WT 127.0.0.1:4435, health
http://127.0.0.1:9292, logs `/var/log/QuicSRT-gateway/`. Cert pin: `curl -k
https://127.0.0.1:8443/cert-hash.js`.

## Dependencies (deps/)

- `deps/srt` — submodule: the fork `maxolgi/srt`, branch `ci-rehearsal`
  (upstream SRT `dev`/1.6.0 base). `ci-rehearsal` is the integration
  branch until Haivision accepts the upstream PR (split into
  functionality and fixes the same way): the `quicsrt-vt` virtual
  transport series plus the separate fix series, which lives only there.
  Virtual transport via the public `srt_bind_virtual` + the
  `srttransport` push queue; the conclusion-first (skip-induction)
  handshake form rides the fork's internal C++ path
  (`srt::CUDT::bind_virtual` in `srtcore/core.h`), deliberately not the
  public C API. No built-in crypto. Bumps are normal commits: "Bump
  deps/srt to <sha>: ...".
- `deps/lsquic` — submodule: the fork `maxolgi/lsquic`, branch `quicsrt`
  (upstream master + carried patches; currently: advertise draft-07+
  SETTINGS_WEBTRANSPORT_MAX_SESSIONS 0xc671706a so strict clients like
  Safari connect). Bumps follow upstream master head: ff, rebase the
  patch commits, bump as "Bump deps/lsquic to <sha>: ...". Upstream's
  WT rewrite (lsquic PR #629, new lsquic_wt.h API) is the eventual
  migration target that would drop the carried patch.
- `deps/boringssl` — submodule: upstream `google/boringssl`, pinned at
  0.20261105.0 (`3dc4b638`). From 0.20260713.0 on its default
  supported_groups leads with X25519MLKEM768, the post-quantum default
  the WT tunnel rides (lsquic configures no groups itself);
  `tls_groups_test` fails on older BoringSSL, so a stale pin shows up
  there. `./build.sh setup` builds it out-of-source with
  POSITION_INDEPENDENT_CODE=ON (the shared FFmpeg flavor links it).
- `deps/ffmpeg` — fetched at a pinned commit by `build.sh`, gitignored.
  Never commit anything under it, and never commit `cert-hash.js`
  (runtime artifact).

## CMake flavors and the srt symbol rule

- `QUICSRT_ENABLE_WT` (default ON) — WebTransport via lsquic+BoringSSL.
- `QUICSRT_BUILD_SHARED` — `libquicsrt.so` exporting only the `quicsrt_*`
  C ABI (`cmake/quicsrt_shared.map`); the flavor FFmpeg links.
- `QUICSRT_RECEIVER_ONLY` — WT-free `quicsrt::receiver-core` for the
  Emscripten consumer (QuicSRT-wasm).
- **Never link the static chain (`-lquicsrt -lsrt -llsquic -lssl
  -lcrypto`) into anything that also links a system srt.** One flat
  `srt_*` symbol namespace per process: whichever copy the linker binds
  first silently wins and breaks the other. That collision is what the
  shared flavor exists to avoid (README "Coexisting with system srt").
- Out-of-tree consumers link only the exported aliases `quicsrt::quicsrt`,
  `quicsrt::srt-deps`, `quicsrt::wt-deps`. `tests/consumer/` compiles
  against exactly those with no source-tree include paths — keep it
  green when touching exports.

## Layout

- `include/quicsrt/` — public API. `src/core/` (epoll EventLoop),
  `src/wt/` (lsquic WebTransport client), `src/srt_session/` (forked-srt
  session layers, TsChunker), `src/quicsrt/` (façades).
- `apps/quicsrt-dump.cpp` — a complete subscriber example.
- `examples/ffmpeg/` — the committed FFmpeg protocol patch (cut against
  the pinned master snapshot; `deps/ffmpeg` is a fetched scratch copy,
  not the source of truth).

## Style

- `.clang-format` (LLVM base, 4-space, Allman, 120 cols, unsorted
  includes), `.clang-tidy` curated checks. C++20, `CXX_EXTENSIONS OFF`
  everywhere.
- Tests: no framework, no asserts — Release-safe `Check()` lambdas and
  typed status expectations; follow the existing `tests/*.cpp` pattern.
- Commits: lowercase `area: summary` (see `git log`).
