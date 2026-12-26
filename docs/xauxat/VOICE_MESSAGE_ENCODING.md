# Voice message encoding and size (iOS)

Voice messages stay what every SimpleX-compatible client already plays: AAC-LC
in an M4A file, 16 kHz, mono. Two things change how large that file is. Neither
changes the format, the sample rate, or anything a recipient has to support.

## What changed

**The file no longer carries reserved container space.** AVFoundation writes an
M4A as `ftyp | moov | free | mdat` and always places the audio at byte 24,568.
The `free` box is zero padding that fills whatever the index (`moov`) does not
use: about 23 KB of a 5-second recording and 21 KB of a 30-second one. When a
recording is finished, `XauXatM4APadding` removes that box and moves every
chunk offset in the index back by the same amount. No audio packet is decoded,
encoded or reordered; the audio bytes are identical before and after.

**The encoder target is 28 kbps instead of 32 kbps.** `XauXatVoiceEncoding` is
the one configuration used by the recorder and by voice mask rendering, which
previously repeated the same values in two places. 28 kbps is the lowest target
at which the system encoder keeps the whole 8 kHz band of a 16 kHz recording.
It applies to 16 kHz mono, which is every recording today; the encoder refuses
28 kbps at several other sample rates, so any other format keeps 32 kbps.

| Target (constrained VBR) | Rate produced | Audio band kept | 30 s of speech, audio only |
| --- | --- | --- | --- |
| 32 kbps (Build 377) | 36.1 kbps | 8.0 kHz | 135 KB |
| **28 kbps** | **31.0 kbps** | **8.0 kHz** | **116 KB** |
| 24 kbps | 26.5 kbps | 7.1 kHz | 99 KB |
| 20 kbps | 22.1 kbps | 6.0 kHz | 83 KB |
| 16 kbps | 17.8 kbps | 4.7 kHz | 67 KB |

At the durations in the next table, 24 kbps needs no fewer transfer chunks than
28 kbps, so the narrower band would not buy fewer requests.

The other encoder modes were measured and not adopted. True VBR at medium
quality produces the same sizes as the Build 377 setting, and at low quality
cuts the band at 6 kHz. Long-term-average mode at 28 kbps is about 7% smaller
only because it holds the average to the target, where constrained VBR runs
about 10% above it. HE-AAC at 24 kbps is 27% smaller than the new setting, but
it is a different AAC profile: a decoder without spectral band replication
plays only its half-rate core, and the other SimpleX clients were not tested
with it. Opus through the system encoder was measured in a CAF container, where
every file carries about 250 KB of fixed overhead, and the voice-message format
shared with other SimpleX clients is AAC in M4A.

## Sizes

Measured on macOS with the system encoder and the production settings, on
synthesized speech in English and Portuguese (four voices, normalized to
-23 dBFS). File sizes are in units of 1,000 bytes. The transfer columns are what
XFTP uploads and the recipient downloads: a file is split into chunks padded to
65,536 or 262,144 bytes (written 64 KB and 256 KB below), one request per chunk.

| Duration | Build 377 | Now | Smaller by | Build 377 transfer | Transfer now |
| --- | --- | --- | --- | --- | --- |
| 5 s | 48.2 KB | 22.2 KB | 54% | 1 × 64 KB | 1 × 64 KB |
| 10 s | 71.6 KB | 42.9 KB | 40% | 2 × 64 KB | 1 × 64 KB |
| 15 s | 93.9 KB | 62.9 KB | 33% | 2 × 64 KB | 1 × 64 KB |
| 30 s | 159.8 KB | 119.3 KB | 25% | 3 × 64 KB | 2 × 64 KB |
| 60 s | 295.5 KB | 239.7 KB | 19% | 256 KB + 64 KB | 1 × 256 KB |
| 120 s | 559.3 KB | 479.3 KB | 14% | 2 × 256 KB + 64 KB | 2 × 256 KB |

Quiet, loud and noisy speech is within 8% of these sizes. A near-silent
recording is 6% to 15% smaller: the constrained encoder does not spend much
less on silence. A recording of about 5 seconds or less was already one chunk,
so its file is smaller on disk but its transfer is not. Because chunk sizes are quantized, a smaller file is not always
fewer requests: a 120-second recording with room noise went from two 256 KB
chunks (520 KB) to one 256 KB and three 64 KB chunks (449 KB).

The padding saving shrinks as the index grows, by about 70 bytes per second of
audio: 23 KB at 5 seconds, 15 KB at two minutes.

## Safety of the rewrite

`XauXatM4APadding.removing(from:)` only accepts the plain layout a recording
has. It returns nothing, and the file is left exactly as it was, when:

- a top-level box is anything other than `ftyp`, `moov`, `free`, `skip`, `wide`
  or `mdat`, or there is more than one `moov` or `mdat`;
- any box uses a 64-bit or to-end-of-file size, or the boxes do not add up to
  the file length;
- the index has no chunk offset table, every table is empty, or a table is
  longer than its box;
- a chunk offset points anywhere outside the audio data;
- there is no padding ahead of the audio.

Both 32-bit (`stco`) and 64-bit (`co64`) offset tables are rewritten.

`AudioPlayer.removeContainerPadding(at:)` then replaces the recording only if
the smaller copy has the same number of frames and decodes to the same samples
in its first and last second. The copy that is checked is written to the app's
temporary directory with the recording's own file protection class and deleted
afterwards; the replacement itself is atomic, and the result is excluded from
system backups as before.

It runs in two places, both before the draft is offered for sending:

- when a recording is finished or paused (`AudioRecorder.pause()`), after
  resumed parts are joined;
- on the rendered output of a voice mask, before it replaces the draft.

It takes 1 to 2.5 ms for recordings up to two minutes on an Apple silicon Mac.

## What did not change

- Live call audio. Calls use the WebRTC Opus path and none of this code.
- The 16 kHz mono capture format that Stealth rendering requires.
- Soundboard sounds (64 kbps AAC) and the five-second voice test sample.
- Recording gestures, lock, slide to cancel, pause and resume, the crop editor,
  the waveform, durations, playback speeds, forwarding, listen-once and
  code-locked audio. They operate on the same file as before.
- Voice messages already stored or received. Nothing rewrites existing files.
- A paused and resumed recording is still joined by AVFoundation. Where the
  system refuses a packet copy for the joined parts (macOS 27 does) it
  re-encodes them with its M4A preset, as it did before this change; that
  output has no padding.

## Verification

- `bash scripts/ios/test-voice-container.sh` compiles the production settings
  and rewrite and runs them on recordings written by the system encoder at 1,
  5, 30 and 120 seconds: identical audio bytes, every decoded sample identical,
  unchanged duration, no temporary file left, backup exclusion kept, at least
  20 KB saved on a 30-second message, and hand-built layouts that must be
  rewritten exactly or refused.
- `bash scripts/ios/test-voice-recording.sh` records through the real composer
  in the simulator and asserts that the released and the resumed recording
  start their audio within 8 KB of the file start.

Not verified by these tests: how 28 kbps sounds. The measurements above compare
spectra, not perception, on synthesized speech. A listening comparison on a
device, including a masked voice note (which is decoded and encoded a second
time), is required before release.
