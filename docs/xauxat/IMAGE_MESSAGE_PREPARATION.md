# Message image preparation (iOS)

A still image is sent as before: a JPEG, or a PNG if it has transparency, of at
most 255 KB (`MAX_IMAGE_SIZE`), with a small inline preview. The format, the
limit and the preview do not change, so nothing changes for a recipient or for
another client. What changes is how the app gets a picture under that limit:
how long it takes, how much memory it needs, and how much of the picture is
left afterwards.

The file is not smaller. Build 377 already filled the 255 KB limit with almost
every photo, and it still does: at that size the file is one 256 KB transfer
chunk, and a file between 128 and 192 KB would be three 64 KB chunks, which is
three requests instead of one. The same bytes now carry a better picture and
are ready sooner.

## What Build 377 did

1. Decoded the picked file at full size, and read the file twice to do it.
2. Built the inline preview by encoding the full-size picture, then shrinking
   it by at most half and encoding again, until it fit 14,000 characters.
3. Drew the full-size picture into a second bitmap and scanned every pixel for
   transparency, including photos, which have no alpha channel.
4. Encoded the full-size picture at JPEG quality 0.85, then shrank it by at
   most half and encoded again, until it fit 255 KB. Quality stayed at 0.85;
   only pixels were given up.

Step 4 is why a detailed picture arrived small. A screenshot of dense text
1179 pixels wide was sent 522 pixels wide. A 12-megapixel photo of a printed
page was sent at 741 × 989.

## What it does now

**Nothing works on more pixels than a message image can carry.** A 255 KB JPEG
holds about 4.2 megapixels at any quality used here (16 pixels per byte). A
file picked or pasted for a message with more than that is decoded by ImageIO
at no more than twice that size on each edge, upright, and reduced once to the
budget. A picture that is already in memory, such as a photo taken in the app,
is reduced once before anything else looks at it.

**Only a picture for a message is decoded to that budget.** The same picker
serves wallpapers and profile pictures, which have their own limits. They are
loaded whole, as in Build 377: `UploadContent.loadFromURL` and
`LibraryMediaListPicker` take `forMessage`, false unless the composer asks.

**A picked picture waits in the composer at 8 bits a channel.** Up to ten wait
there until they are sent. The reduced bitmap is drawn in sRGB, or in Display
P3 if the file is wide-gamut, which is what a sent file holds anyway. Through
the renderer a wide-gamut file, which is what a phone camera writes, became a
64-bit bitmap of 33 MB; it is now 32-bit and 16 MB. The file's own colour
profile is not kept.

**A picture without an alpha channel is not scanned for transparency.** One
with an alpha channel still is, after the reduction, so a picture with a single
clear pixel is still sent as a PNG.

**A message image gives up quality before pixels.** If the picture does not fit
at quality 0.85, it is encoded at 0.6. If that still does not fit, it is
reduced, directly to the size the last encoding calls for. If that reduction
gave up more than it had to and the result is under nine tenths of the limit,
the larger picture is reduced once more, aimed from the size that did fit. Then
the quality is raised again as far as the limit allows. The result is between 0.6 and 0.85 and
never lower. At 255 KB, more pixels at 0.6 keep more of a detailed picture than
fewer pixels at 0.85; the measurements are below.

**Previews, profile pictures and wallpapers keep quality 0.85** and give up
pixels only, as before. Their limits are in characters or are far above a
message image's, and the pixel budget follows the limit it is given: a
wallpaper keeps every pixel.

`messageImageData(_:)` is the one preparation of a message image. A photo, a
view-once photo and a code-locked photo all go through it; the code-locked
path used to repeat the same two calls.

## Measurements

iOS 26.3 simulator on an Apple Silicon Mac, production functions, one run per
picture. The pictures are generated or taken from the system's desktop
pictures; none is a user's. Time is from the picked file to the prepared file
and preview. A device will be slower in both columns. The table was measured at
commit `17a35f5e4`, before the second reduction and the 8-bit bitmap described
above; it was not measured again in the simulator. What those two changed is
under the table.

| Picture | Build 377 | Now | Time, ms | Peak memory, MB |
| --- | --- | --- | --- | --- |
| 12 MP landscape (HEIC) | 2016 × 1512 | 2360 × 1770 | 668 → 174 | 141 → 130 |
| 12 MP aerial, fine detail (JPEG) | 1146 × 860 | 1622 × 1217 | 748 → 209 | 129 → 148 |
| 12 MP portrait, rotated by EXIF | 1489 × 1986 | 1770 × 2360 | 656 → 187 | 128 → 148 |
| 12 MP low light, noisy (HEIC) | 1050 × 787 | 1462 × 1097 | 1839 → 298 | 162 → 133 |
| 12 MP photo of a printed page | 741 × 989 | 1027 × 1370 | 1622 → 212 | 142 → 151 |
| 48 MP landscape (HEIC) | 2016 × 1512 | 2360 × 1769 | 3882 → 433 | 524 → 227 |
| Chat screenshot, 1179 × 2556 | 1021 × 2215 | 1179 × 2556 | 214 → 70 | 57 → 24 |
| Dense text screenshot, 1179 × 2556 | 522 × 1134 | 682 × 1481 | 193 → 98 | 44 → 39 |
| Flat graphic, 3000 × 3000 | 1403 × 1403 | 2043 × 2043 | 910 → 193 | 120 → 120 |
| Small JPEG, 800 × 600, 107 KB | 800 × 600 | 800 × 600 | 56 → 29 | 15 → 13 |
| Transparent PNG, 1024 × 1024 | 1024 × 1024 | 1024 × 1024 | 94 → 36 | 22 → 21 |
| Transparent PNG, 3000 × 3000 | 778 × 778 | 2043 × 2043 | 5846 → 105 | 1350 → 110 |

Every file is between 192,000 and 261,000 bytes before and after, except the
two small ones, which are unchanged byte for byte. Memory for a 12-megapixel file is
about what it was: the file is still decoded at full size once, because
ImageIO's own reduction of a HEIC photo to the target size measurably lost
detail (see below). Memory falls where the old path held several full-size
bitmaps at once.

After `17a35f5e4`, measured on the host with the generated pictures of the
check below (one run each, Mac Catalyst):

| Picture | At `17a35f5e4` | Now |
| --- | --- | --- |
| Page of text, 12 MP, as a message | 610 × 813, 97 % of the limit | 642 × 855, 95 % |
| Page of text, 12 MP, quality 0.85 only | 479 × 639, 82 % | 516 × 688, 96 % |
| Text screenshot, 1179 × 2556, quality 0.85 only | 374 × 811, 87 % | 392 × 851, 96 % |
| Detailed photo, 3 MP, as a message | 896 × 672, 98 % | 935 × 701, 95 % |
| Detailed photo, 12 MP, as a message | 906 × 679, 90 % | unchanged |
| Preview of the text screenshot | 10,914 characters | 13,866 of 14,000 |
| Wide-gamut 12 MP JPEG held in the composer | 64 bits a pixel, 33 MB, 246 ms | 32 bits, 16 MB, 113 ms |
| sRGB 12 MP JPEG held in the composer | 32 bits a pixel, 16 MB | unchanged |

A photo taken in the app arrives as a bitmap, not a file. Preparing it took
237 → 141 ms at 12 megapixels and 910 → 167 ms at 48.

### Picture quality

Structural similarity (SSIM, luminance, 1.0 is identical) between the sent file
and the original, both shown 1290 pixels wide (a phone screen) and 2580 wide
(zoomed in).

| Picture | Build 377, fit / zoomed | Now, fit / zoomed |
| --- | --- | --- |
| 12 MP landscape | 0.9948 / 0.9921 | 0.9945 / 0.9920 |
| 12 MP aerial | 0.9768 / 0.9486 | 0.9899 / 0.9714 |
| 12 MP portrait | 0.9929 / 0.9899 | 0.9939 / 0.9909 |
| 12 MP low light | 0.9452 / 0.7741 | 0.9561 / 0.7912 |
| Photo of a printed page | 0.9458 / 0.8854 | 0.9781 / 0.9165 |
| 48 MP landscape | 0.9944 / 0.9911 | 0.9936 / 0.9906 |
| Chat screenshot | 0.9987 / 0.9860 | 0.9993 / 0.9974 |
| Dense text screenshot | 0.9554 / 0.8990 | 0.9878 / 0.9348 |
| Flat graphic | 0.9917 / 0.9851 | 0.9924 / 0.9862 |

Pictures that were already close to the original stay where they were, within
0.001. Detailed pictures and text improve. Crops of the text screenshot and the
printed page were compared by eye next to the original; the new files are
visibly sharper and show no blocking at the size they are displayed.

The floor of 0.6 was chosen from the same measurement on a prototype of the
policy. With a floor of 0.7 the printed page scored 0.9631 and the text
screenshot 0.9682 at fit size; with 0.6, 0.9776 and 0.9904; with 0.5, 0.9813
and 0.9916. The step from 0.7 to 0.6 is large and the step from 0.6 to 0.5 is
small, so the floor is 0.6. The files were not compared on a phone screen.

### What was measured and not adopted

- **Decoding a large file directly at the target size.** It saves the full-size
  bitmap, but ImageIO's reduction of the HEIC photos lost detail: the landscape
  fell from 0.9948 to 0.9911 and the low-light photo from 0.9452 to 0.9098.
  Decoding at up to twice the target and reducing with the renderer's filter
  gives the figures above.
- **A fixed longest edge (1600, 1920, 2048 or 2560).** No single edge suits
  both a smooth landscape, which fits at 2360, and a page of text, which needs
  its bytes at 1027. The pixel budget is derived from the size limit instead.
- **HEIC or WebP for the sent file.** Both would be smaller at equal quality,
  but the file has to open on every client that receives it. JPEG and PNG are
  what those clients send and show today; no other format was tested against
  them, so none is sent.
- **Sending a small JPEG's own bytes.** The 107 KB file above is re-encoded to
  141 KB, as it was in Build 377. Sending the original bytes would avoid that,
  but re-encoding is how every image and GIF here loses its metadata, and a
  byte-level metadata remover would be a new privacy-critical parser. It is not
  part of this change.

## What did not change

- The file formats, `MAX_IMAGE_SIZE`, the preview size and its `data:` prefixes.
- Metadata: the sent file is still written from pixels, so location, camera,
  capture time and every other tag are left behind.
- Videos, animated GIFs, files and documents sent as files, the share
  extension's own downsampling, and received images.
- Wallpapers and profile pictures: picked whole and fitted to their own limits
  at quality 0.85.
- A sticker is not picked from a file, but its PNG is fitted by the same
  function as any picture with transparency. One too large for the limit can
  come out a few pixels smaller on each edge than in Build 377, because a
  reduction now aims at the limit instead of halving towards it.
- View-once, press-to-view and code-locked photos, cancellation, progress and
  the rest of the attachment lifecycle. They receive the same bytes they would
  have, prepared by the same function as an ordinary photo.

## Known limits

- An opaque picture with more than 4.2 megapixels that would have fit 255 KB at
  full size and quality 0.85, such as a nearly empty tablet screenshot, used to
  be sent at full size and is now reduced to 4.2 megapixels.
- The pixel budget is what a JPEG can carry. A PNG of flat colour with more
  than 4.2 megapixels might have fit at full size and is reduced to the budget
  all the same: finding out would mean encoding it at full size first, and
  full-size encodings are what made the 3000 × 3000 picture above take 5.8
  seconds in Build 377.
- A 12-megapixel file is still decoded at full size once.
- Each picked picture waits in the composer as a bitmap of up to 16 MB, so ten
  of them hold about 168 MB until they are sent. Build 377 held the compressed
  files and decoded each one at full size when it was shown or sent. Holding
  the file and decoding at send time would bring that back down, but it changes
  what `UploadContent` carries and every place that reads it. It is not part of
  this change.
- The timings are from a simulator on a Mac. Nothing here was timed on a phone,
  and delivery time over Tor was not measured: the transfer is the same single
  chunk it was.

## Verification

`bash scripts/ios/test-image-preparation.sh` compiles the production functions
as a Mac Catalyst binary and runs 161 checks on generated pictures: size limit,
pixel budget, proportions, quality never below the floor, pixels kept where
quality suffices, transparency kept or correctly absent, all eight EXIF
orientations for large and small files, no location, camera or capture time in
the sent file, preview size, prefix and quality, and wallpapers left uncapped.
It also runs the production loader on files: a picture picked for a wallpaper
or a profile picture keeps every pixel and one picked for a message does not,
and a wide-gamut, a 16-bit and a grayscale file are held as described above.
