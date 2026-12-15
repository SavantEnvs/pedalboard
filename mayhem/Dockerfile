# syntax=docker/dockerfile:1.7
#
# Commit-image Dockerfile (SMALL form, PREFERRED) — builds ON TOP of the org C/C++ base
# image (ghcr.io/savantenvs/base). The base already provides debian + clang/llvm +
# libFuzzer/afl++ + the identities + the build-contract ENV, so this only adds the
# per-commit build (built on top of the prebuilt base, rather than building the toolchain in-image).
#
# Build (from the repo root):
#   DOCKER_BUILDKIT=1 docker build -f mayhem/Dockerfile \
#       --build-arg COMMIT=$(git rev-parse HEAD) \
#       [--build-arg SOURCE_DATE_EPOCH=$(date +%s)] \
#       -t mytag .

# The org base, pinned to a fixed DATE-tagged base (YYYYMMDD; shared by all integrations
# minted against it). Use the current dated tag; pin by digest in production: ...base@sha256:<digest>.
FROM ghcr.io/savantenvs/base:20261023

ARG COMMIT
ARG REPO_URL
# SOURCE_DATE_EPOCH stays an ARG (available to build.sh); do NOT bake it as an ENV — an
# empty value breaks clang ("must be a non-negative decimal integer") both here and for
# any in-image rebuild. build.sh unsets it when empty.
ARG SOURCE_DATE_EPOCH

# Sanitizer override: the base exports SANITIZER_FLAGS (ASan+UBSan, halting) as the default.
# To change it for a build (e.g. ASan-only, or add MSan): --build-arg SANITIZER_FLAGS="...".
# Declare it WITHOUT a default (no '='): an undefaulted ARG lets the base ENV flow through to
# build.sh when not passed, and an explicit --build-arg overrides it. (An empty default — `=` —
# would instead shadow the base ENV and silently wipe the sanitizers.)
ARG SANITIZER_FLAGS
# Coverage (optional, off by default): instrument the TEST build to measure how much of the project
# the suite exercises — --build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping".
# Empty by default (no effect on the normal oracle build); build.sh appends it to the test build only.
ARG COVERAGE_FLAGS=
# Build parallelism (optional). build.sh falls back to nproc when unset: --build-arg MAYHEM_JOBS=8
ARG MAYHEM_JOBS=

# If mayhem/build.sh needs EXTRA apt packages, install them as root before the build
# (re-pin to SOURCE_DATE_EPOCH first for reproducibility — repro-sources-list.sh ships
# in the base):
#   USER root
#   RUN [ -n "$SOURCE_DATE_EPOCH" ] && repro-sources-list.sh || true ; \
#       apt-get update && apt-get install -yq --no-install-recommends <pkgs> \
#    && rm -rf /var/lib/apt/lists/*
#   USER mayhem

# Anything the upstream build would download, or a library apt lacks or ships at the wrong version, is
# built once from pinned source into a static prefix under /opt/toolchains/deps/<name>-<version>/
# (root-owned, world-readable, no .so); build.sh just points at it, e.g. via PKG_CONFIG_PATH
# (SPEC §6.2 item 19). The source stays in $d/src and the build runs out of tree with -gdwarf-3, so
# backtraces show /opt/toolchains/deps/... paths and the harness binary stays DWARF <= 3. Example:
#   USER root
#   ARG JANSSON_VER=2.14.1
#   ARG JANSSON_SHA256=<sha256 of the tarball>
#   RUN d=/opt/toolchains/deps/jansson-${JANSSON_VER} && mkdir -p "$d/src" /tmp/dep-build \
#    && curl -fsSL -o /tmp/dep.tgz \
#         https://github.com/akheron/jansson/releases/download/v${JANSSON_VER}/jansson-${JANSSON_VER}.tar.gz \
#    && echo "${JANSSON_SHA256}  /tmp/dep.tgz" | sha256sum -c - \
#    && tar -xzf /tmp/dep.tgz --strip-components=1 -C "$d/src" && cd /tmp/dep-build \
#    && "$d/src/configure" --prefix="$d" --disable-shared --enable-static CFLAGS="-O2 -g -gdwarf-3" \
#    && make -j"$(nproc)" install \
#    && cd / && rm -rf /tmp/dep-build /tmp/dep.tgz && chmod -R a+rX "$d"
#   USER mayhem

# JUCE is an upstream git submodule (JUCE/ @ ddaa0911, see `git submodule status`); the CI checkout
# does not fetch submodules, so the pinned commit is fetched once into deps/ (SPEC §6.2 item 19).
# build.sh compiles the JUCE audio modules from here, since they are part of the readers under test.
# inc/a/b is the include dir for pedalboard's `#include "../../JUCE/..."` (inc/JUCE -> src), kept
# under deps/ so sanitizer reports show libFLAC frames as /opt/toolchains/deps/... and not as ours.
USER root
ARG JUCE_COMMIT=ddaa09110392a4419fecbb6d3022bede89b7e841
RUN d=/opt/toolchains/deps/juce-ddaa0911 && mkdir -p "$d/src" && cd "$d/src" \
 && git init -q && git remote add origin https://github.com/juce-framework/JUCE.git \
 && git fetch -q --depth 1 origin "${JUCE_COMMIT}" && git checkout -q FETCH_HEAD \
 && test "$(git rev-parse HEAD)" = "${JUCE_COMMIT}" \
 && rm -rf .git && mkdir -p "$d/inc/a/b" && ln -s ../src "$d/inc/JUCE" \
 && chmod -R a+rX,go-w "$d"

# Upstream test suite (mayhem/test.sh runs it): pytest over the real pedalboard_native extension, which
# build.sh compiles with upstream's CMakeLists.txt. That needs the other submodules at their pinned
# commits (rubberband, lame, libgsm, pybind11 — pybind11 also installed for its CMake config), the Linux
# packages CMakeLists.txt/JUCE require (pyproject.toml's cibuildwheel before-all list), and the Python
# packages of test-requirements.txt in a venv. The venv uses --copies so its python is not a /usr/bin
# binary (the oracle's sabotage check neuters every non-system executable).
RUN [ -n "$SOURCE_DATE_EPOCH" ] && repro-sources-list.sh || true ; \
    apt-get update && apt-get install -yq --no-install-recommends \
      python3-dev python3-venv pkg-config libfreetype-dev libasound2-dev \
      libx11-dev libxext-dev libxrandr-dev libxinerama-dev libxrender-dev libxcomposite-dev libxcursor-dev \
 && rm -rf /var/lib/apt/lists/*
RUN set -e; fetch() { d=/opt/toolchains/deps/$1/src; mkdir -p "$d"; cd "$d"; \
      git init -q; git remote add origin "$3"; git fetch -q --depth 1 origin "$2"; git checkout -q FETCH_HEAD; \
      test "$(git rev-parse HEAD)" = "$2"; rm -rf .git; }; \
    fetch rubberband-2be46b0d 2be46b0dffb13273a67396c77bc9278736bb03d2 https://github.com/BreakfastQuay/Rubberband.git; \
    fetch lame-1f5cc948 1f5cc9487284d5950343aa5d4f70de433468070a https://github.com/lameproject/lame.git; \
    fetch libgsm-98f1708f 98f1708fb5e06a0dfebd58a3b40d610823db9715 https://github.com/timothytylee/libgsm.git; \
    fetch pybind11-0c69e1eb 0c69e1eb2177fa8f8580632c7b1f97fdb606ce8f https://github.com/pybind/pybind11.git; \
    v=/opt/toolchains/deps/pyenv-pedalboard; python3 -m venv --copies "$v"; \
    "$v/bin/pip" install -q --no-cache-dir numpy==2.5.5 pytest==9.2.0 pytest-mock==3.17.0 tqdm==4.70.1 \
      psutil==7.2.2 mido==1.3.3 mutagen==1.48.1 'mypy<2'; \
    p=/opt/toolchains/deps/pybind11-0c69e1eb; \
    cmake -S "$p/src" -B /tmp/pybind11-build -G Ninja -DPYBIND11_TEST=OFF -DCMAKE_INSTALL_PREFIX="$p" \
      -DPython_EXECUTABLE="$v/bin/python" >/dev/null; \
    cmake --install /tmp/pybind11-build >/dev/null; rm -rf /tmp/pybind11-build; \
    chmod -R a+rX,go-w /opt/toolchains/deps
USER mayhem

# Source enters from the build CONTEXT (the CI checkout): the FULL repo (incl. .git
# history) is copied to /mayhem as `mayhem`; build.sh builds in place.
USER mayhem
WORKDIR /mayhem
COPY --chown=2000:2000 . /mayhem

# Anything a Dockerfile step materializes into the tree (downloaded fixtures, generated headers,
# vendored deps) MUST be committed or (re)created by build.sh: rlenv's patch grader runs
# `git clean -ffdX` before every graded build, so a gitignored, untracked file is gone by then and
# every honest patch scores zero (SPEC §6.2 item 16; verify-repo.sh checks it).
#
# OPTIONAL compile-cache pre-fill (SPEC §6.2 item 18). Bases minted with /opt/mayhem/ccache/prefill
# run the build under rlenv's pinned ccache, so the patch grader's first (otherwise cold) rebuild is
# warm — this is what keeps large C/C++ targets inside the build time limit. Older bases fall back to
# the plain build; a missing or stale pre-fill only costs a cold cache. Never enable ccache in
# build.sh or via ENV/PATH, and keep the compiler resolving by name (CC=clang) or nothing is cached.
RUN if [ -x /opt/mayhem/ccache/prefill ]; then /opt/mayhem/ccache/prefill bash mayhem/build.sh; \
    else bash mayhem/build.sh; fi

# Run the project's functional tests at build time IF the repo ships them (mayhem/test.sh is
# optional — omit it only when the repo has no tests meaningful for RL). A failing suite fails the
# image build, so the commit image is guaranteed to build AND pass its own tests.
RUN if [ -f mayhem/test.sh ]; then bash mayhem/test.sh; else echo "no mayhem/test.sh — repo ships no functional tests"; fi

LABEL org.opencontainers.image.source="${REPO_URL}" \
      org.opencontainers.image.revision="${COMMIT}" \
      rlenv.tier="commit" \
      rlenv.source_date_epoch="${SOURCE_DATE_EPOCH}" \
      rlenv.user="mayhem"

USER mayhem
WORKDIR /mayhem
