# ImageConverter

A Swift 6 package and `imageconverter` command-line tool for converting still
images between AVIF, HEIC, PNG and JPEG, with decode-only support for TIFF and
WebP. It preserves HDR information by explicit signaling instead of inferring HDR
from codec names or bit depth, and refuses requests that the selected encoder
cannot actually satisfy.

- **Encoding:** AVIF (libavif/AOM), HEIC, PNG, JPEG
- **Decoding:** AVIF (libavif), HEIC/HEIF, PNG, JPEG, TIFF, WebP (Image I/O)
- **Commands:** `convert`, `batch`, `info`, `verify`
- **Default behavior:** With no options specified, original image characteristics
  are preserved as closely as possible. Same-format conversions with no
  conversion options copy the input bytes unchanged without decoding. When
  re-encoding, quality defaults to 75 across lossy formats (AVIF, HEIC, JPEG)
  and bit depth follows the input (falling back to the closest supported depth
  with a notice). AVIF preserves direct PQ by default and encodes gain-map
  photos with an SDR base and an ISO 21496-1 gain map.

The package keeps the original AVIF conversion behavior (HDR detection,
PQ/HLG handling, ISO gain maps, EXIF/XMP/orientation, resolution limits, atomic
output, verification, resume receipts and parallel batches) behind a
codec-independent library API.

## Build

Requirements:

- macOS 26 or later SDK (verified on macOS 27.4, Apple M5, Swift 6.4.4)
- Homebrew `libavif` 1.4.2 (with AOM 3.15.3) and `pkgconf`
- The SwiftPM package is the supported build definition; open `Package.swift`
  in Xcode or use the command line.

```sh
brew install libavif pkgconf
pkg-config --modversion libavif
swift build -c release
swift test
export PATH="$PWD/.build/release:$PATH"
```

The executable product is named `imageconverter`. The legacy `AVIFConverter/`
executable sources and old Xcode project were replaced by the SwiftPM modules
below.

## Architecture

| Module | Responsibility |
| --- | --- |
| `CAVIF` | System-library module map and shim for libavif. |
| `ImageCore` | Common descriptor, `PixelImage`, color/HDR/gain-map types, conversion options, resolution limits, metadata models and stable `InfoJSON`. |
| `ImageAVIFSupport` | Safe-ish Swift wrapper around libavif reading, encoding and header/full validation. |
| `ImageProcessing` | Linear-light BT.2020 working space, transfer functions (sRGB, PQ, HLG with BT.2100 OOTF), primaries conversion, tone mapping, Lanczos-3 premultiplied resampling and CGImage/CIImage bridges. |
| `ImageDecoders` | Codec detection, Image I/O probing/decoding (including gain-map renditions), AVIF probing/decoding and dimensions/budget checks. |
| `ImageEncoders` | Truthful static encoder capability table, option validation, AVIF encoder, Image I/O encoder (HEIC/PNG/JPEG) and metadata policy filtering/serialization. |
| `ImageVerification` | Output header re-parsing and optional full pixel/gain-map decode validation. |
| `ImageConverterKit` | Conversion engine, batch/resume/parallel executor and CLI argument parser/runner. |
| `ImageConverterCLI` | Thin executable calling `ImageConverterCLI.run`. |
| Tests | `ImageCoreTests`, `ImageProcessingTests`, `ImageEncoderTests`, `IntegrationTests`. |

### Common working representation

`PixelImage` stores straight-alpha RGBA `Float` values in **linear light**,
**BT.2020 primaries**, **D65**, relative to SDR reference white:

- `1.0` = SDR reference white = 203 cd/m² for PQ
- values above `1.0` are HDR highlights and are not clipped
- `hasAlpha` distinguishes an opaque RGB image from one with an alpha channel
- alpha is linearized in 0...1 and premultiplied only inside the resampler

`DecodedImage` carries the `ImageDescriptor`, decoded base pixels, optional
reconstructed HDR alternate, optional gain-map data and source metadata.
Unknown color/transfer/HDR values are represented explicitly (`unknown` / JSON
`null`) rather than guessed from codec or depth.

## Local multi-output worker

`imageconverter serve` reads newline-delimited JSON requests from stdin and
writes one JSON response per line to stdout. It is designed for a trusted local
parent process. An inspect request (`{"operation":"inspect","input":"/absolute/source"}`)
returns the info JSON as the `info` string. A convert request
(`{"operation":"convert","input":"/absolute/source","outputs":[["-o","/absolute/blur.png","--format","png","--dynamic-range","sdr","--max-long-edge","32","--verify","full"]]}`)
returns a `results` list, in request order, with `ok`, `ms` and an optional
`error`. Each output is independently validated and atomically published,
without overwriting. Up to 16 outputs share one decode and a bounded resized
linear-pixel cache; color and tone processing and verification use the same
engine as single conversion. The source is released after conversion, an
error, reset (`{"operation":"reset"}`), or EOF. The parent must serialize
requests, enforce deadlines/RSS limits, and use private input/output paths.

## Commands and options

```sh
imageconverter convert INPUT -o OUTPUT [options]
imageconverter batch INPUT_DIR -o OUTPUT_DIR [options]
imageconverter info INPUT [--json]
imageconverter verify INPUT [--verify header|full]
```

`-` reads from stdin for `convert`/`info`/`verify`, and `convert - -o -` writes
the encoded bytes to stdout. Diagnostics and status messages always go to
stderr (`convert` prints `copied (no options)` or `converted`, `batch` prints
per-file progress such as `3/42 converting foo.png → foo.avif`; pass `--quiet`
to suppress non-error output). File output is published atomically and refuses
to overwrite an existing path unless `-y`/`--overwrite` is passed. If input and
output resolve to the same path (including symlinks and relative paths), the
command fails before starting.

```sh
imageconverter info input.heic
imageconverter info input.heic --json
imageconverter convert input.heic -o output.avif --verify full
imageconverter convert - -o - --hdr-mode pq --speed 5 --quality 75 \
  --depth 10 -y 444 --verify full < input.heic > output.avif
cat input.heic | imageconverter convert - -o - > stream.avif
imageconverter batch ./originals -o ./compressed --jobs 2 --threads 5 2> batch.log
```

### Conversion options

| Option | Default | Values / behavior |
| --- | --- | --- |
| `-f`, `--format` | infer from `-o` for `convert`, `avif` for `batch` | `avif`, `heic`, `heif`, `png`, `jpeg`; decode-only formats fail |
| `--dynamic-range` | `preserve` | `preserve`, `hdr`, `sdr` |
| `--hdr-mode` | `auto` | `auto`, `pq`, `hlg`, `gainmap` |
| `--color-space` | `preserve` | `preserve`, `srgb`, `display-p3`, `bt2020` |
| `--tone-mapping` | `reference-white` | `reference-white`, `reinhard`, `hable` |
| `--metadata` | `preserve` | `preserve`, `web`, `none` |
| `-q`, `--quality` | `75` (AVIF, HEIC, JPEG) | 0...100; rejected for PNG |
| `-s`, `--speed` | 5 | 0...10; AVIF only |
| `-d`, `--depth` | match input (closest supported if unavailable) | AVIF 8/10/12, HEIC 8/10, PNG 8/16, JPEG 8 |
| `-y`, `--yuv` | `444` | 420, 422, 444; AVIF only |
| `--lossless` | off | AVIF (`quality 100`, `yuv 444`) or PNG (always lossless) |
| `--gain-quality` | 80 | 0...100; AVIF gain-map output only |
| `--gain-depth` | 10 | 8, 10, 12; AVIF gain-map output only |
| `--gain-yuv` | 444 | 400, 420, 422, 444; AVIF gain-map output only |
| `--gain-scale` | 2 | 1...64; AVIF gain-map output only |
| `--max-width` / `--max-height` / `--max-long-edge` | none | positive integer, display orientation, downscale only |
| `--max-megapixels` | none | decimal >= 0.000001, 1 MP = 1,000,000 pixels |
| `--verify` | `header` | `header`, `full` |
| `--overwrite`, standalone `-y` | off | atomically overwrite an existing output file |
| `--quiet` | off | suppress all output except errors |
| `--verbose` | off | include extra details (such as default quality 75 and depth) |
| `-t`, `--threads` | CPU count ÷ jobs | 1...CPU count |
| `-j`, `--jobs` | 2 (batch only) | 1...CPU count; batch only |

`--jobs × --threads` must not exceed the logical CPU count. `--jobs` outside
`batch` is an error. `-v` is intentionally not defined. Inapplicable codec options (for example `--quality` with
PNG, `--speed` or `--yuv` outside AVIF, `--gain-*` without AVIF gain-map output,
or `--lossless false` with PNG) fail before pixel processing.

When input and output share the same codec and no conversion options are set
(`--quality`, `--speed`, `--depth`, `--yuv`, `--lossless`, `--color-space`,
`--dynamic-range`, `--hdr-mode`, `--tone-mapping`, `--metadata` other than
`preserve`, `--gain-*`, or resolution limits), `convert` and `batch` copy the
input bytes directly without decoding.

### Format and HDR capability matrix

| Codec | Encode | Depth | Alpha | Direct PQ | Direct HLG | ISO gain map | Quality | Speed / YUV | ICC |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| AVIF | yes | 8/10/12 | yes | yes | yes | yes | yes | yes | yes |
| HEIC | yes | 8/10 | yes | yes | no | yes | yes | no | yes |
| PNG | yes | 8/16 | yes | yes (16-bit) | no | no | no | no | yes |
| JPEG | yes | 8 | no transparency | no | no | no | yes | no | yes |
| TIFF | decode only | — | — | — | — | — | — | — | — |
| WebP | decode only | — | — | — | — | — | — | — | — |
| HEIF | decode only | — | — | — | — | — | — | — | — |

HDR resolution rules:

- `--dynamic-range preserve` keeps SDR as SDR and HDR as HDR.
- `--dynamic-range hdr` requires an HDR input; SDR cannot be promoted without an
  HDR source and is rejected.
- `--dynamic-range sdr` produces a plain SDR file. Gain-map inputs reuse the SDR
  rendition stored in or reconstructed from the gain map. Direct PQ/HLG
  inputs use the selected tone mapper.
- With `--hdr-mode auto`, gain-map input uses a gain map whenever the output
  encoder supports it (AVIF and HEIC). Direct PQ input stays BT.2020 PQ in AVIF
  unless 8-bit output, an sRGB or Display P3 base, or `--gain-*` options are
  requested. Other HDR inputs use gain maps for AVIF. Use `--hdr-mode pq` for
  viewers that only display the SDR base of gain-map AVIFs.
- HEIC `auto` uses an ISO gain map for gain-map inputs and direct PQ for other
  HDR inputs. Use `--hdr-mode gainmap` to generate an 8-bit SDR base and an ISO
  gain map from direct HDR. Image I/O controls the gain map parameters, so
  `--gain-*` options are AVIF-only. PNG HDR uses PQ. JPEG HDR is rejected.
- Direct PQ/HLG output requires BT.2020 primaries; non-BT.2020 `--color-space`
  with direct HDR is rejected. HDR depth must be at least 10 (PNG must be 16).
- Explicit `--hdr-mode pq` on an SDR input stays SDR for legacy compatibility;
  use `--dynamic-range hdr` if an SDR-to-HDR attempt should error.

### Color handling

- Display P3 and BT.2020 SDR are preserved as SDR; they are **not** treated as
  HDR merely because of their primaries or bit depth.
- Pixel conversion uses linear BT.2020/D65. A validated RGB ICC describes the
  source. Explicit container CICP must agree with its primaries and transfer.
  PNG iCCP/cICP and primary HEIF item properties are checked before accepting
  Image I/O's resolved color space. AVIF uses libavif's ICC and CICP fields.
  Without an ICC, a recognized complete CICP or named color space is required.
  BT.709 and sRGB use distinct transfer curves (CICP 1 and 13 respectively).
- Standard outputs use a canonical profile for the **output** primaries,
  D65 white and transfer, or equivalent container signaling. PQ/HLG → SDR
  replaces the HDR profile with the SDR profile. AVIF gain maps use CICP
  for both renditions because libavif cannot apply a map with a base ICC.
- Custom RGB ICC data is interpreted through ColorSync. Preserving a custom
  SDR space requires rendering back into it and verifying the exact bytes.
  An ambiguous custom profile plus explicit CICP, a conflicting profile or
  an unsupported representation fails conversion.
- Core Image color conversion can produce tiny negative linear components for
  saturated colors; `renderCGImageToLinear` clamps those to zero (physical light)
  while keeping HDR highlights above 1.0.

### Tone mapping parameters

Tone mapping operates in linear light and scales RGB together by the mapped
maximum channel, preserving hue/chromaticity and leaving alpha unchanged.

- **reference-white** (default): preserve `x ≤ 0.95`. For larger values,
  `t = (x - 0.95) / 0.05` and `f(x) = 0.95 + 0.05 × t / (t + 4)`.
  The previous exponential shoulder compressed clouds and bright lamps into
  nearly identical values. At 1.5×, 2× and 4× SDR white the old curve produced
  0.999999, ~1 and ~1. The new curve produces 0.98667, 0.99200 and 0.99692
  (8-bit sRGB codes 253, 254 and 255). The fixed curve trades some contrast
  just above the knee for highlight separation. The encoder compresses
  out-of-gamut chroma toward neutral in the target space.
- **reinhard**: white point `W = max(peak channel, 2^sourceHeadroomStops)`;
  `f(x) = x * (1 + x / W²) / (1 + x)`.
- **hable**: standard Hable constants
  `(a,b,c,d,e,f) = (0.15, 0.50, 0.10, 0.20, 0.02, 0.30)`, normalized by
  `hable(W)` with the same `W` as Reinhard.

These curves are fixed and reproducible; they are not display-adaptive.
Tests validate transfer-function round trips, primary conversions, linear-light
resizing, and monotonic/hue-preserving PQ-to-SDR gradients.

### Metadata policies

All policies preserve color/transfer/ICC-or-CICP/headroom/gain-map/reconstruction/
orientation/alpha. Metadata policy controls descriptive tags only.

- **preserve** (default): keeps supported EXIF, GPS, TIFF, ExifAux, MakerNote,
  XMP and embedded thumbnails subject to Image I/O/libavif container limits.
- **web**: drops the entire XMP tree, including unknown namespaces and
  nested properties, GPS, ExifAux, MakerNote, serial numbers, dates and
  thumbnails. Only selected camera settings and the TIFF model can accompany
  essential display fields. PNG export also strips synthesized XMP chunks.
- **none**: writes no EXIF/XMP descriptive tags. Orientation is still preserved
  through container transform/Exif orientation, and display/color signaling
  remains intact.

For AVIF, preserved orientation is written as both EXIF orientation and AVIF
`irot`/`imir` transforms; `none` omits EXIF/XMP but keeps `irot`/`imir`, ICC
(where applicable) and CICP. Image I/O outputs keep orientation as a display
essential under every policy. Resized outputs update stored Exif/XMP dimensions.

### Resolution limits

`convert` and `batch` keep input dimensions unless a limit is supplied.
Limits only downscale, preserve aspect ratio and never crop or upscale. Width
and height are evaluated in display orientation (after Exif/AVIF rotation).
Multiple limits choose the largest size satisfying every constraint, rounded to
nearest integer pixels (minimum 1) after picking the long side. Memory-budget
checks apply to the original input dimensions before resizing.

Resizing is performed in linear light with a Lanczos-3 resampler, premultiplied
alpha, and un-premultiplication afterward. Gain-map SDR base and HDR alternate
are resized to matching dimensions; the gain map itself is regenerated/resized
at the configured `--gain-scale`.

## `info --json` schema

`info --json` writes only valid JSON to stdout (no logs/progress); diagnostics
go to stderr. `schemaVersion` is `1`. Unknown values are JSON `null` rather than
guessed strings. Example:

```json
{
  "schemaVersion": 1,
  "codec": "png",
  "width": 64,
  "height": 32,
  "displayWidth": 64,
  "displayHeight": 32,
  "bitDepth": 16,
  "alpha": true,
  "colorSpace": "kCGColorSpaceITU_R_2100_PQ",
  "transferFunction": "pq",
  "colorPrimaries": "bt2020",
  "whitePoint": "D65",
  "dynamicRange": "hdr",
  "hdr": true,
  "hdrRepresentation": "pq",
  "headroom": 4.1,
  "headroomStops": 2.04,
  "iccPresent": true,
  "iccSize": 3144,
  "cicp": null,
  "frameCount": 1,
  "fileSize": 12345,
  "gainMap": {
    "present": false,
    "format": null,
    "width": null,
    "height": null,
    "bitDepth": null,
    "headroomStops": null,
    "baseHeadroomStops": null,
    "alternateTransfer": null,
    "alternatePrimaries": null,
    "alternateCICP": null
  },
  "metadata": {
    "orientation": 1,
    "exif": false,
    "xmp": false,
    "gps": false,
    "camera": false,
    "dateTime": false,
    "makerNote": false,
    "thumbnail": false
  }
}
```

The `gainMap` object is always present; its fields are `null` when no gain map
exists. `cicp` is `null` when the container/profile does not expose raw CICP
values (common for Image I/O formats); AVIF exposes `colorPrimaries`,
`transferCharacteristics` and `matrixCoefficients`. Headroom is linear
luminance multiplier relative to SDR white (203 nits for PQ).

## Gain maps and verification

- ISO 21496-1 gain maps are encoded by libavif/AOM (`avifRGBImageComputeGainMap`)
  from the SDR base and HDR alternate. Apple gain-map HEIC input is decoded
  into SDR and HDR renditions. Use `--hdr-mode gainmap` to encode both in AVIF.
- For Apple auxiliary planes with explicit Adobe `hdrgm` 1.0 tags, the
  scalar path reads an 8-bit L008 plane, interpolates at pixel centers and
  applies the specified log gain, gamma and offsets in linear light.
  Other Apple inputs rely on Image I/O. Tests compare the decoded HDR peak
  with the expected gain, including cases where SDR white is never reached.
- For SDR output use the SDR rendition, including reconstruction from an HDR
  primary when alternate headroom is zero. Direct HDR needs tone mapping.
  Full decoding normalizes the two renditions to an SDR base and HDR alternate.
  Unsupported gain-map metadata or missing HDR reconstruction causes an error.
- `--verify header` checks container, raster and display dimensions, orientation,
  stored depth, alpha, range, primaries, transfer, white point, ICC/CICP,
  auxiliary dimensions/depth, headroom and requested metadata policy. Image I/O
  may load image or auxiliary data to report this information. Conversion checks
  the result against the requested output before publishing. Standalone
  `verify` checks the file's internal consistency without a conversion request.
- `--verify full` also decodes both renditions where applicable and checks
  dimensions, finite pixels, RGB and alpha ranges. When the source rendition
  exceeds 1.5× SDR white, a decoded HDR peak at or below 1.05× fails conversion.
  Dark PQ/HLG content can lack highlight pixels. Headroom metadata is checked
  where available. These checks cannot establish perceptual equivalence.

## Batch and resume

`batch` recursively processes still images (`jpg/jpeg/heic/heif/png/tif/tiff/
webp/avif`) from an input tree into a separate output tree. Symlinks are not
followed and overlapping input/output trees are rejected.

- Default AVIF naming appends `.avif` (`a.jpg` → `a.jpg.avif`) for compatibility
  with existing workflows. Explicit non-AVIF `--format` replaces the extension
  (`a.jpg` → `a.png`).
- Outputs are written to hidden `.partial` files in the destination directory,
  verified, tagged with an extended attribute receipt containing SHA-256 of
  input bytes + conversion options + output bytes, then published with an
  atomic rename. Existing paths are never overwritten unless `-y`/`--overwrite`
  is specified.
- Rerunning with identical input/options skips outputs whose receipt matches.
  Receipt version `v5` invalidates earlier engine output after default quality,
  depth inheritance, and passthrough changes. A missing, stale or mismatched
  receipt causes an error and protects the existing file (unless `-y`/
  `--overwrite` is passed). Interrupted `.partial` files are ignored.
- Progress, per-file errors, elapsed time and size summary are written to stderr;
  any file error exits with status 1. Empty or unsupported-only directories
  finish successfully. Output collisions are rejected before workers start.
- Parallelism is bounded by `--jobs`, with per-image thread budget inside the
  job. Per-image pixel budget is `min(100M, physicalMemory / 192 / jobs)`
  (approximate memory guard, not a hard RSS limit). Use `--jobs 1` for very
  large images.

Requires filesystems supporting extended attributes and exclusive rename
(APFS on macOS).

## Tests and benchmarks

The macOS workflow runs `swift test` and `swift build -c release`. To repeat
the photographic checks with pinned [libavif test data](https://github.com/AOMediaCodec/libavif/tree/main/tests/data),
run `brew install imagemagick` and `bash Tests/photographs.sh`. The script
uses a temporary directory, tests SDR PNG and HDR AVIF output, invokes
`sips` and `avifdec`, and compares opposite gain-map base renditions with
ImageMagick. The two SDR results had normalized mean absolute error 0.0137
on this machine (regression limit 0.035). This measures agreement between
two compressed renditions, including differences in their source encoding.

Coverage includes:

- sRGB, Display P3, BT.2020 SDR, direct PQ/HLG PNG/HEIC/AVIF, ISO and synthetic
  Apple gain-map HEIC, alpha PNG, orientation, corruption, unsupported inputs
- codec matrix and alpha rules for AVIF/HEIC/PNG/JPEG, TIFF/WebP decode-only
- HDR-to-SDR tone mappings validated in linear light (monotonicity, preserved
  low-end gradient, highlight separation, reference-white agreement)
- resize linearity/premultiplication, tone mapping, transfer/primary round trips
- metadata preserve/web/none on real AVIF/PNG/HEIC/JPEG files
- `info --json` schema/null behavior, clean stdout and stdin
- `verify`, CLI errors, no partial output on rejected options
- batch parallel/resume, receipts, naming and collision behavior

### Benchmark

Release binaries from the original PR (`90c9729`) and this revision, measured
with `/usr/bin/time -l` on Apple M5. Each cell gives the median of three runs,
alternating the order. Inputs were sRGB gradient JPEGs generated with
ImageMagick, quality 92. Both versions used AVIF with
`--threads 4 --speed 5 --quality 75 --depth 10 --yuv 444` and no resizing.

| Raster | Verify | Seconds before → after | Peak RSS MiB before → after | Bytes before → after |
| --- | --- | ---: | ---: | ---: |
| 4032×3024 | header | 1.57 → 1.40 | 940.7 → 942.9 | 9,830 → 9,830 |
| 4032×3024 | full | 1.75 → 1.53 | 1129.6 → 943.7 | 9,830 → 9,830 |
| 6000×4000 | header | 2.96 → 2.74 | 1605.6 → 1605.8 | 12,056 → 12,056 |
| 6000×4000 | full | 3.35 → 3.00 | 1972.7 → 1606.6 | 12,056 → 12,056 |

Full verification releases the input's linear buffers before decoding the
output. Peak RSS fell by 16–19% in these runs. Header RSS was nearly flat.
The gradients compress readily. A separate two-job batch used two copies
of the same 4032×3024 input and `--jobs 2 --threads 4 --verify full`. In one
run per version, elapsed time went from 1.95 to 1.71 s and process peak RSS
from 2,045 to 1,673 MiB. Both produced 19,660 bytes total. Memory depends
on codec, auxiliary images and concurrency. Photographic throughput can vary.

## Limitations and unverified items

- Sony ARW and other camera RAW files have no supported development pipeline.
  TIFF-based RAW can share a file signature with TIFF. The decoder rejects
  types that Image I/O identifies as camera RAW, and batch skips RAW extensions.
  Develop to a tagged RGB TIFF, PNG or JPEG before converting.
- HEIC and PNG output depend on the installed Image I/O encoder. A container,
  sample depth or color mismatch fails before publication. HEIF, TIFF and WebP
  are input-only. Native Apple gain-map encoding is unavailable.


- Verified only on macOS 27.4 / Apple Silicon / Swift 6.4.4 / libavif 1.4.2.
  Older macOS, other architectures, Linux and Windows are unverified.
- Apple gain-map tests cover a synthetic HEIC and an external JPEG fixture. Real
  iPhone/Apple Photos captures, actual hardware HDR rendering and third-party
  viewer compatibility are unverified.
- Direct PQ signaling in Image I/O HEIC/PNG and 10/16-bit profiles depends on
  platform support; viewer behavior outside this environment is unverified.
- Lossless AVIF means quality 100 + 4:4:4 and is not guaranteed bit-exact due to
  RGB↔YUV conversion/quantization.
- Multi-image, animated and multi-page inputs are rejected. CMYK/grayscale/
  floating-point inputs may be converted to RGB by Image I/O; exotic profiles
  and unsupported codecs are errors or best-effort.
- Metadata preservation/filtering is limited by Image I/O/libavif and best-effort
  for preservation of XMP namespaces, MakerNote, thumbnails and edit histories.
  `web` filtering should be checked on sensitive files before publishing.
- Verification checks structural integrity and decodability, not visual identity
  or colorimetric equality. Gain-map re-encoding recomputes rather than clones
  source map bytes; headroom may differ from the source.

## Homepage-5 integration approach

Do not modify or vendor files from Homepage-5, Homepage-Content, existing AVIF
binaries or the photo archive for this package. Recommended integration:

1. Build `imageconverter` release in this repo and invoke it from Homepage-5
   build/import scripts as an external macOS tool (no runtime dependency needed
   in the web app).
2. Read `imageconverter info INPUT --json` to classify HDR/color/metadata and
   generate a manifest before choosing output variants.
3. Write derivatives to a staging tree separate from originals using `batch`
   with `--format avif` (or explicit HEIC/PNG/JPEG) and `--metadata web` for
   public assets; keep `preserve` for archival/internal derivatives. Use
   `--verify full` and `--max-*` limits appropriate for web delivery.
4. Publish only after exit status 0; batch outputs are atomic and never
   overwrite, and reruns resume via receipts. Use `--jobs`/`--threads` within the
   host CPU budget.
5. For universal web delivery, generate SDR derivatives with `--dynamic-range
   sdr` (reusing gain-map bases where present); additionally generate HDR AVIF
   variants for capable clients using `--hdr-mode gainmap` or `--hdr-mode pq`.
6. Keep originals in Homepage-Content untouched; copy or link only verified
   derivatives into the build output. For a native Swift service, depend on
   `ImageConverterKit` as a local SwiftPM package instead of shelling out.

## Future improvements

- True bit-exact/lossless encoding options and richer codec controls.
- Apple-style gain-map encoding, ISO gain-map-aware editing/resizing without
  re-encoding where possible, and direct reuse of existing gain-map maps.
- HLG support for HEIC/PNG and broader HDR profile coverage.
- More tone-mapping operators, optional adaptive/display-referred mapping, and
  perceptual/colorimetric regression tests.
- Encode support for additional formats (e.g. WebP), animated/multi-page
  handling, streaming I/O, SIMD acceleration and cross-platform builds.
