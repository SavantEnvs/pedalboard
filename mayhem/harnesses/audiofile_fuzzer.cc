// libFuzzer harness for pedalboard's audio-file readers (pedalboard.io.AudioFile).
//
// pedalboard.io.AudioFile opens audio through ReadableAudioFile
// (pedalboard/io/ReadableAudioFile.h), which registers the reader set from
// registerPedalboardAudioFormats() (pedalboard/io/AudioFile.h): PatchedWav
// (dr_wav), AIFF, PatchedFlac (libFLAC), OggVorbis and PatchedMP3. That class
// is header-only and tied to pybind11, so this harness repeats its two open
// paths over the same JUCE format objects without the Python layer:
//
//   * default build: AudioFile(io.BytesIO(data)) -- every registered format's
//     createReaderFor(stream) is tried in order, seeking back between tries,
//     exactly like ReadableAudioFile(std::unique_ptr<PythonInputStream>).
//   * -DPEDALBOARD_FUZZ_BY_FILENAME: AudioFile("/tmp/x.<ext>") -- the first
//     input byte picks the extension, the rest is written to a temp file and
//     opened by extension first, then by sniffing, like
//     ReadableAudioFile(std::string filename).
//
// After opening, the harness reads the file in chunks (as AudioFile.read()
// does), then seeks to an input-derived position and reads again.
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <stdexcept>
#include <string>
#include <unistd.h>

#include "JuceHeader.h"
#include "juce_overrides/juce_PatchedFLACAudioFormat.h"
#include "juce_overrides/juce_PatchedMP3AudioFormat.h"
#include "juce_overrides/juce_PatchedWavAudioFormat.h"

namespace {

// Same registration order and flags as registerPedalboardAudioFormats(manager,
// /*forWriting=*/false) on Linux.
void registerReadFormats(juce::AudioFormatManager &manager) {
  manager.registerFormat(new juce::PatchedWavAudioFormat(), true);
  manager.registerFormat(new juce::AiffAudioFormat(), false);
  manager.registerFormat(new juce::PatchedFlacAudioFormat(), false);
#if JUCE_USE_OGGVORBIS
  manager.registerFormat(new juce::OggVorbisAudioFormat(), false);
#endif
  manager.registerFormat(new juce::PatchedMP3AudioFormat(), false);
}

// Bounds on the work done per input. Headers can claim arbitrary lengths and
// channel counts; reading them all would only measure memory/time, not find
// memory-safety bugs. pedalboard callers read in bounded chunks as well.
constexpr int kChunkFrames = 4096;
constexpr juce::int64 kMaxFramesRead = 1 << 16;
constexpr unsigned kMaxChannels = 64;

void readFrom(juce::AudioFormatReader &reader, juce::int64 start) {
  // Accessors that AudioFile exposes as properties.
  (void)reader.sampleRate;
  (void)reader.bitsPerSample;
  (void)reader.usesFloatingPointData;
  (void)reader.getFormatName();

  const unsigned numChannels = reader.numChannels;
  if (numChannels > kMaxChannels)
    return;
  // A zero-channel reader still gets a read call: ReadableAudioFile::read
  // performs it too (this is what upstream fix 1273304d9f hardened).
  juce::AudioBuffer<float> buffer((int)std::max(numChannels, 1u), kChunkFrames);
  juce::int64 pos = start;
  juce::int64 done = 0;
  const juce::int64 length = reader.lengthInSamples;
  while (done < kMaxFramesRead && pos < length) {
    int n = (int)std::min<juce::int64>(kChunkFrames, length - pos);
    if (n <= 0)
      break;
    float *const *ptrs = buffer.getArrayOfWritePointers();
    bool ok;
    // Same split as ReadableAudioFile::readInternal: float/32-bit data via
    // read(float**), integral data via readSamples(int**).
    if (reader.usesFloatingPointData || reader.bitsPerSample == 32)
      ok = reader.read(ptrs, (int)numChannels, pos, n);
    else
      ok = reader.readSamples((int **)ptrs, (int)numChannels, 0, pos, n);
    if (!ok)
      break;
    pos += n;
    done += n;
  }
}

void exercise(juce::AudioFormatReader &reader, const uint8_t *data,
              size_t size) {
  readFrom(reader, 0);
  // seek(): derive a target position from the input's last bytes.
  uint32_t seed = 0;
  for (size_t i = 0; i < 4 && i < size; i++)
    seed = (seed << 8) | data[size - 1 - i];
  const juce::int64 length = reader.lengthInSamples;
  if (length > 0)
    readFrom(reader, (juce::int64)(seed % (uint64_t)length));
}

juce::AudioFormatManager &manager() {
  static juce::AudioFormatManager *m = [] {
    auto *fm = new juce::AudioFormatManager();
    registerReadFormats(*fm);
    return fm;
  }();
  return *m;
}

} // namespace

#ifndef PEDALBOARD_FUZZ_BY_FILENAME

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  auto &fm = manager();
  // The stream does not copy the data; it lives until this call returns.
  auto *stream = new juce::MemoryInputStream(data, size, false);
  std::unique_ptr<juce::AudioFormatReader> reader;
  try {
    for (int i = 0; i < fm.getNumKnownFormats(); i++) {
      auto *af = fm.getKnownFormat(i);
      if (auto *r = af->createReaderFor(stream, false)) {
        reader.reset(r); // the reader now owns the stream
        stream = nullptr;
        break;
      }
      stream->setPosition(0);
    }
  } catch (const std::exception &) {
    // PatchedWavAudioFormat::createReaderFor throws std::domain_error for
    // known-but-unsupported WAV codecs: pedalboard's documented "cannot open"
    // error, which ReadableAudioFile lets propagate to Python as an exception.
    // With deleteStreamIfOpeningFails=false the stream is still ours.
    delete stream;
    return 0;
  }
  if (!reader) {
    delete stream;
    return 0;
  }
  exercise(*reader, data, size);
  return 0;
}

#else

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  static const char *const kExtensions[] = {".mp3", ".wav", ".flac",
                                            ".aiff", ".ogg", ".bin"};
  if (size < 1)
    return -1;
  // Bias towards .mp3 (half of the selector space), the format of the
  // by-filename fixes upstream (1273304d9f, 694dc73e15).
  uint8_t sel = data[0];
  const char *ext = sel < 128 ? kExtensions[0] : kExtensions[1 + sel % 5];
  data++;
  size--;

  const char *tmpdir = getenv("TMPDIR");
  if (!tmpdir || !*tmpdir)
    tmpdir = "/tmp";
  std::string tmpl = std::string(tmpdir) + "/pedalboard-fuzz-XXXXXX" + ext;
  std::unique_ptr<char[]> path(new char[tmpl.size() + 1]);
  memcpy(path.get(), tmpl.c_str(), tmpl.size() + 1);
  int fd = mkstemps(path.get(), (int)strlen(ext));
  if (fd < 0)
    abort();
  size_t off = 0;
  while (off < size) {
    ssize_t w = write(fd, data + off, size - off);
    if (w <= 0)
      abort();
    off += (size_t)w;
  }
  close(fd);

  try {
    auto &fm = manager();
    juce::File file{juce::String(path.get())};
    // Extension-based first, then content sniffing -- as ReadableAudioFile.
    std::unique_ptr<juce::AudioFormatReader> reader(fm.createReaderFor(file));
    if (!reader)
      reader.reset(fm.createReaderFor(file.createInputStream()));
    if (reader)
      exercise(*reader, data, size);
  } catch (const std::exception &) {
    // pedalboard's documented "cannot open" error (std::domain_error from
    // PatchedWavAudioFormat for unsupported codecs), raised to Python by
    // ReadableAudioFile. AudioFormatManager owns and frees the stream itself.
  }
  unlink(path.get());
  return 0;
}

#endif
