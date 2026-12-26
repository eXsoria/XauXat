# Local stickers and soundboard (iOS)

The composer has a keyboard-sized tray with sticker and soundboard tabs. Its
pack shortcuts show all items, recents, favorites, built-in XauXat items and
imports. Search matches local titles only. Long-press an item to favorite or
remove it. The built-in emoji stickers and three synthesized sounds are created
on-device; no catalog, search endpoint, analytics or remote media URL is used.

A sticker tap sends an ordinary SimpleX image attachment immediately and keeps
the tray and unsent text. Sounds have independent preview and selection buttons;
selection stages a fresh voice-message draft, and the composer Send button
performs the actual send. Recipients use the existing tap-to-play voice UI.
Soundboard preview is disabled during calls. There is no microphone recording or
permission request in the library. This version does not mix sounds into calls.

Imports accept local PNG/JPEG/WebP or M4A/MP3/WAV/AIFF/CAF files, up to 10 MiB
each. Images are downsampled to a maximum 512-pixel edge and rebuilt as PNGs,
preserving transparency and dropping source metadata. Sounds are decoded to
bounded PCM and encoded into a fresh AAC/M4A file; the maximum duration is 15
seconds. There are at most 100 entries per profile, including built-in media.
Multiple selected files are committed individually; earlier imports remain if a
later file fails. Animated images are imported as a static frame.

## The sticker file

A sticker is stored as the file that is sent: a PNG of at most 512 pixels on
its longer edge, 8 bits a channel in sRGB, at most 261,120 bytes (255 KiB, the
size of a message image), with an alpha channel only if a pixel is clear. It is made
once, when the sticker is created. 512 pixels is kept because a sticker is
shown 180 points wide, which is 540 pixels on a 3x screen; 384 would be
enlarged there.

Three things used to make stickers heavy, and they are fixed at creation:

- **16-bit PNGs.** The image renderer, left to choose, draws a Display P3
  picture at 16 bits a channel. Every iPhone camera photo is Display P3, so a
  sticker cropped from one was stored as a 16-bit PNG of 530-870 KB. Stickers
  are now always drawn at 8 bits in sRGB. Colours outside sRGB are brought into
  it.
- **Fitting at every send.** A stored sticker larger than a message image was
  decoded, shrunk and encoded again for each send, and because the 16-bit file
  was so large the recipient received about 224 to 280 pixels of the 512.
  The sticker is now fitted once, when it is created, and from 8-bit pixels.
- **A full-size PNG of the crop.** A cropped photo was first encoded as a PNG
  at its full size, on the main thread, and then decoded again. The crop is now
  drawn straight to the sticker.

Sending reads the stored bytes and writes them to the attachment. The inline
preview is made at the first send and sealed beside the sticker
(`<id>.message.sealed`, same key, its own authenticated context), so later
sends do no image work. Removing a sticker removes it.

Stickers saved by an earlier build are not rewritten. One that fits a message
image is sent as it is. One that does not is fitted with the new 8-bit path at
its first send, and that fitted file is sealed beside the original for later
sends. Favorites, recents and the order of the pack are untouched.

Measured once on the iOS 26.3 simulator on an Apple Silicon Mac (a phone is
slower) with a harness that is not part of the repository. Sizes are in units
of 1,000 bytes, so a file at the 261,120-byte limit reads as 261 KB:

| Sticker | Stored, Build 377 | Stored now | Sent, Build 377 | Sent now | Image work per send |
| --- | --- | --- | --- | --- | --- |
| Crop of a 12 MP photo | 865 KB, 512 px, 16-bit | 257 KB, 417 px | 224 px | 417 px | 73 ms → 5 ms once, then none |
| 900 px crop of a photo | 529 KB, 512 px, 16-bit | 230 KB, 512 px | 248 px | 512 px | 73 ms → 6 ms once, then none |
| Photo cut-out with transparency | 561 KB, 512 px, 16-bit | 251 KB, 471 px | 281 px | 471 px | 106 ms → 15 ms once, then none |
| Meme with text (sRGB) | 462 KB, 512 px | 260 KB, 406 px | 334 px | 406 px | 42 ms → 5 ms once, then none |
| Simple graphic | 27 KB, 512 px | unchanged | 512 px | 512 px | 17 ms → 15 ms once, then none |
| Detailed graphic | 252 KB, 512 px | unchanged | 401 px | 512 px | 106 ms → 15 ms once, then none |
| Thin outlines and small text | 85 KB, 512 px | unchanged | 512 px | 512 px | 10 ms → 7 ms once, then none |

Creating the sticker from the 12 MP crop took 334 ms and now takes 49 ms.

A photographic sticker is still about 250 KB when sent, the same single
transfer chunk as before: PNG cannot store a photograph in less without
giving up pixels. The same 512-pixel photo is 82 KB as a JPEG at quality 0.85
and 374 KB as a PNG, but a recipient recognizes a sticker by its
`sticker_<UUID>.png` name, so a solid sticker in another format needs
recipients that accept it before senders use it. That is not part of this
version. iOS cannot encode WebP, so WebP was not measured.

Library media, titles, favorites and recents are AES-GCM encrypted with a random
device-only key in the existing Keychain access group. Each profile in each
primary/decoy storage scope has a separate key and directory under app_files.
Files use complete iOS file protection and are excluded from system backups.
Profile deletion removes the directory and key; whole-database/decoy deletion
also removes the library directories and keys. Device migration does not transfer the
device-only keys, so users must import their packs again on another device.
If a transferred or damaged pack cannot be decrypted, opening it offers an
explicit reset of only that profile's local pack before reimporting.

Outgoing attachments use the existing native SimpleX send APIs and configured
Tor route; no transport or cryptographic protocol is added. Standard image and
voice rendering preserves compatibility with existing clients. In this first
version, a generated `sticker_<UUID>.png` filename identifies presentation only;
it remains an ordinary image attachment on the wire. XauXat shows the sticker
without a photo frame and lets the recipient tap or long-press to add it to
Favorites. Existing clients show a regular image. The marker never grants
permissions or bypasses media download, blur, encryption or export policies.
Packs are local: there is no WhatsApp pack/ZIP import or pack sharing.

The simulator harness compiles the production library and tray. It exercises
real media encoding/metadata removal, encrypted persistence, wrong keys,
tampering, swapped ciphertext, profile isolation, deletion, local file limits,
remote-URL rejection, favorites/recents, permissions and separate sound preview.
Its surrounding chat/composer are fixtures. Full application CI also compiles
the integration for device and simulator. Real-device audio, Files-provider
imports and two-device encrypted delivery still need acceptance testing.
