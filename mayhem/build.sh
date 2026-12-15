#!/usr/bin/env bash
#
# mayhem/build.sh — build pedalboard's audio-reader fuzz harnesses and the upstream test-suite build.
#
# pedalboard is a pybind11 extension; its audio readers (pedalboard.io.AudioFile) are JUCE's
# AudioFormat classes plus pedalboard's patched WAV (dr_wav), FLAC (libFLAC) and MP3 readers in
# pedalboard/juce_overrides/. This builds exactly those translation units (the same ones
# CMakeLists.txt compiles into pedalboard_native, with its JUCE compile definitions) with the
# fuzz/sanitizer flags, plus the harnesses in mayhem/harnesses/. It also builds the whole extension with
# upstream's CMakeLists.txt and normal flags, for the upstream pytest suite mayhem/test.sh runs. JUCE is
# an upstream git submodule (pinned at the submodule commit) that the Dockerfile fetches into /opt/toolchains/deps; it is
# compiled here because it is part of the decoders under test.
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
: "${SRC:=/mayhem}"
: "${JUCE_SRC:=/opt/toolchains/deps/juce-ddaa0911/src}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS

cd "$SRC"
[ -f "$JUCE_SRC/modules/juce_core/juce_core.h" ] || { echo "JUCE not found at $JUCE_SRC" >&2; exit 1; }

OUT="$SRC/mayhem/out"
mkdir -p "$OUT"
# pedalboard's patched FLAC reader includes "../../JUCE/modules/..." relative to its own directory
# (the submodule checkout). The submodule dir is empty here, so give the preprocessor a fallback
# include dir whose ../../JUCE is the pinned JUCE tree: the Dockerfile's deps/juce-*/inc/a/b
# (inc/JUCE -> src), or, if JUCE_SRC points elsewhere, a shim under mayhem/out.
JUCE_INC="$(dirname "$JUCE_SRC")/inc/a/b"
if [ ! -f "$JUCE_INC/../../JUCE/modules/juce_core/juce_core.h" ]; then
  JUCE_INC="$OUT/juce-inc/a/b"
  mkdir -p "$JUCE_INC"
  ln -sfn "$JUCE_SRC" "$OUT/juce-inc/JUCE"
fi

# JUCE compile definitions from CMakeLists.txt (JUCE_COMPILE_DEFINITIONS, Linux).
DEFS=(
  -DJUCE_DISPLAY_SPLASH_SCREEN=1 -DJUCE_USE_DARK_SPLASH_SCREEN=1
  -DJUCE_MODULE_AVAILABLE_juce_audio_basics=1 -DJUCE_MODULE_AVAILABLE_juce_audio_formats=1
  -DJUCE_MODULE_AVAILABLE_juce_audio_processors=1 -DJUCE_MODULE_AVAILABLE_juce_core=1
  -DJUCE_MODULE_AVAILABLE_juce_data_structures=1 -DJUCE_MODULE_AVAILABLE_juce_dsp=1
  -DJUCE_MODULE_AVAILABLE_juce_events=1 -DJUCE_MODULE_AVAILABLE_juce_graphics=1
  -DJUCE_MODULE_AVAILABLE_juce_gui_basics=1 -DJUCE_MODULE_AVAILABLE_juce_gui_extra=1
  -DJUCE_MODULE_AVAILABLE_juce_audio_devices=1 -DJUCE_GLOBAL_MODULE_SETTINGS_INCLUDED=1
  -DJUCE_STRICT_REFCOUNTEDPOINTER=1 -DJUCE_STANDALONE_APPLICATION=1
  -DJUCE_APP_VERSION=1.0.0 -DJUCE_APP_VERSION_HEX=0x10000
  -DJucePlugin_Build_VST=0 -DJucePlugin_Build_VST3=0 -DJucePlugin_Build_AU=0
  -DJucePlugin_Build_AUv3=0 -DJucePlugin_Build_RTAS=0 -DJucePlugin_Build_AAX=0
  -DJucePlugin_Build_Standalone=0 -DJucePlugin_Build_Unity=0
  -DJUCE_DISABLE_JUCE_VERSION_PRINTING=1 -DJUCE_WEB_BROWSER=0 -DJUCE_USE_CURL=0
  -DJUCE_USE_MP3AUDIOFORMAT=0 -DJUCE_USE_FLAC=0 -DJUCE_MODAL_LOOPS_PERMITTED=1
)
INCS=(
  -I"$SRC/pedalboard" -I"$JUCE_SRC/modules"
  -I"$JUCE_SRC/modules/juce_audio_processors/format_types/VST3_SDK"
  -I"$JUCE_SRC/modules/juce_audio_formats/codecs" -I"$SRC/vendors"
  -I"$JUCE_INC"
)
UNITS=(
  pedalboard/juce_overrides/include_juce_core.cpp
  pedalboard/juce_overrides/include_juce_audio_basics.cpp
  pedalboard/juce_overrides/include_juce_audio_formats.cpp
  pedalboard/juce_overrides/juce_PatchedMP3AudioFormat.cpp
  pedalboard/juce_overrides/juce_PatchedFLACAudioFormat.cpp
  vendors/dr_wav_impl.cpp
  mayhem/harnesses/juce_colour.cc
)
LIBS=(-lpthread -ldl -lrt -latomic)

# build_variant <dir> <flags...>: compile the reader units into <dir>/*.o (parallel).
build_variant() {
  local dir="$1"; shift
  mkdir -p "$dir"
  local pids=() u
  for u in "${UNITS[@]}"; do
    "$CXX" -std=c++17 "$@" "${DEFS[@]}" "${INCS[@]}" -w -c "$SRC/$u" \
      -o "$dir/$(basename "${u%.*}").o" &
    pids+=($!)
  done
  local p rc=0
  for p in "${pids[@]}"; do wait "$p" || rc=1; done
  return $rc
}

# 1) Fuzz build: reader units + harnesses with sanitizers, SanCov and DWARF 3.
# UBSan's shift-base check is relaxed (only that one): the FLAC/PCM sample paths left-shift negative
# sample values by design (juce_PatchedFLACAudioFormat.cpp:291 `samples << shift` trips it on
# upstream's own tests/audio/correct/*.flac). ASan and every other UBSan check stay on and halting.
UB_RELAX=""
case "$SANITIZER_FLAGS" in *undefined*) UB_RELAX="-fno-sanitize=shift-base" ;; esac
# Map the shim path (.../a/b/../../JUCE/...) to the real JUCE tree in the debug info.
PREFIX_MAP=(-ffile-prefix-map="$JUCE_INC/../../JUCE=$JUCE_SRC")
FUZZ_FLAGS=(-O1 $SANITIZER_FLAGS $UB_RELAX $DEBUG_FLAGS "${PREFIX_MAP[@]}" -fsanitize=fuzzer-no-link)
build_variant "$OUT/obj-fuzz" "${FUZZ_FLAGS[@]}"
"$CXX" -std=c++17 $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/lsan_off.cc" -o "$OUT/lsan_off.o"
"$CC" $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$OUT/standalone_main.o"

for variant in audiofile_fuzzer audiofile_by_filename_fuzzer; do
  extra=()
  [ "$variant" = audiofile_by_filename_fuzzer ] && extra=(-DPEDALBOARD_FUZZ_BY_FILENAME=1)
  "$CXX" -std=c++17 "${FUZZ_FLAGS[@]}" "${extra[@]}" "${DEFS[@]}" "${INCS[@]}" -w \
    -c "$SRC/mayhem/harnesses/audiofile_fuzzer.cc" -o "$OUT/$variant.o"
  "$CXX" $SANITIZER_FLAGS $UB_RELAX $DEBUG_FLAGS $LIB_FUZZING_ENGINE "$OUT/$variant.o" \
    "$OUT"/obj-fuzz/*.o "$OUT/lsan_off.o" "${LIBS[@]}" -o "$OUT/$variant"
  "$CXX" $SANITIZER_FLAGS $UB_RELAX $DEBUG_FLAGS "$OUT/$variant.o" "$OUT/standalone_main.o" \
    "$OUT"/obj-fuzz/*.o "$OUT/lsan_off.o" "${LIBS[@]}" -o "$OUT/$variant-standalone"
done

# 2) Upstream test suite build: pedalboard_native (the real Python extension) with upstream's
#    CMakeLists.txt and NORMAL flags (Release, as pyproject.toml's cmake.build-type), for the pytest run
#    in mayhem/test.sh. The submodules (JUCE, rubberband, lame, libgsm, pybind11) are empty in this
#    checkout; the Dockerfile fetched each at its pinned commit into /opt/toolchains/deps.
#    mayhem/out/pysrc is a tree of real directories and symlinks to the repo's files, with the submodule
#    paths pointing at deps/, so CMake builds the working-tree sources (a patch to pedalboard/ is built)
#    and pedalboard's relative "../../JUCE/..." includes resolve inside pysrc.
DEPS=/opt/toolchains/deps
PYENV="${PYENV:-$DEPS/pyenv-pedalboard}"
PYSRC="$OUT/pysrc"
rm -rf "$PYSRC"; mkdir -p "$PYSRC/vendors"
for f in CMakeLists.txt pyproject.toml; do ln -s "$SRC/$f" "$PYSRC/$f"; done
cp -as "$SRC/pedalboard" "$PYSRC/pedalboard"
ln -s "$JUCE_SRC" "$PYSRC/JUCE"
for f in "$SRC"/vendors/*; do
  case "$(basename "$f")" in rubberband|lame|libgsm|pybind11) ;; *) cp -as "$f" "$PYSRC/vendors/" ;; esac
done
ln -s "$DEPS/rubberband-2be46b0d/src" "$PYSRC/vendors/rubberband"
ln -s "$DEPS/lame-1f5cc948/src" "$PYSRC/vendors/lame"
ln -s "$DEPS/libgsm-98f1708f/src" "$PYSRC/vendors/libgsm"
ln -s "$DEPS/pybind11-0c69e1eb/src" "$PYSRC/vendors/pybind11"
cmake -S "$PYSRC" -B "$OUT/pybuild" -G Ninja -DSKBUILD=1 -DCMAKE_BUILD_TYPE=Release \
  -DPython_EXECUTABLE="$PYENV/bin/python" -Dpybind11_DIR="$DEPS/pybind11-0c69e1eb/share/cmake/pybind11" \
  -DCMAKE_C_FLAGS="$COVERAGE_FLAGS" -DCMAKE_CXX_FLAGS="$COVERAGE_FLAGS"
cmake --build "$OUT/pybuild" -j "$MAYHEM_JOBS"
mkdir -p "$OUT/py"
cp "$OUT"/pybuild/pedalboard_native*.so "$OUT/py/"

echo "built: $(ls "$OUT" | grep -E 'fuzzer' | tr '\n' ' ') py/$(ls "$OUT/py")"
