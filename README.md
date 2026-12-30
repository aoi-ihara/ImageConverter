# ImageConverter

A Swift 6 package and `imageconverter` command-line tool for converting still
images between AVIF, HEIC, PNG and JPEG, with decode-only support for TIFF and
WebP. It preserves HDR information by explicit signaling instead of inferring HDR
from codec names or bit depth, and refuses requests that the selected encoder
cannot actually satisfy.

- **Encoding:** AVIF (libavif/AOM), HEIC, PNG, JPEG
- **Decoding:** AVIF (libavif), HEIC/HEIF, PNG, JPEG, TIFF, WebP (Image I/O)
- **Commands:** `convert`, `batch`, `info`, `verify`
- **Default AVIF behavior:** 10-bit, quality 64, speed 5, YUV 4:2:0; HDR input
  defaults to an SDR base plus an ISO 21496-1 gain map.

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
brew install libavif aom pkgconf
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

## Commands and options

```sh
imageconverter convert INPUT -o OUTPUT [options]
imageconverter batch INPUT_DIR -o OUTPUT_DIR [options]
imageconverter info INPUT [--json]
imageconverter verify INPUT [--verify header|full]
```

`-` reads from stdin for `convert`/`info`/`verify`, and `convert - -o -` writes
the encoded bytes to stdout. Diagnostics always go to stderr. File output is
published atomically and never overwrites an existing path.

```sh
imageconverter info input.heic
imageconverter info input.heic --json
imageconverter convert input.heic -o output.avif --verify full
cat input.heic | imageconverter convert - -o - > stream.avif
imageconverter batch ./originals -o ./compressed --jobs 2 --threads 5 2> batch.log
```

### Conversion options

| Option | Default | Values / behavior |
| --- | --- | --- |
| `--format` | infer from `-o` for `convert`, `avif` for `batch` | `avif`, `heic`, `heif`, `png`, `jpeg`; decode-only formats fail |
| `--dynamic-range` | `preserve` | `preserve`, `hdr`, `sdr` |
| `--hdr-mode` | `auto` | `auto`, `pq`, `hlg`, `gainmap` |
| `--color-space` | `preserve` | `preserve`, `srgb`, `display-p3`, `bt2020` |
| `--tone-mapping` | `reference-white` | `reference-white`, `reinhard`, `hable` |
| `--metadata` | `preserve` | `preserve`, `web`, `none` |
| `--quality` | AVIF 64; HEIC/JPEG encoder default | 0...100; rejected for PNG |
| `--speed` | 5 | 0...10; AVIF only |
| `--depth` | AVIF 10; HEIC 8 SDR / 10 HDR; PNG 8 SDR / 16 HDR; JPEG 8 | AVIF 8/10/12, HEIC 8/10, PNG 8/16, JPEG 8 |
| `--yuv` | 420 | 420, 422, 444; AVIF only |
| `--lossless` | off | AVIF (`quality 100`, `yuv 444`) or PNG (always lossless) |
| `--gain-quality` | 80 | 0...100; AVIF gain-map output only |
| `--gain-depth` | 10 | 8, 10, 12; AVIF gain-map output only |
| `--gain-yuv` | 444 | 400, 420, 422, 444; AVIF gain-map output only |
| `--gain-scale` | 2 | 1...64; AVIF gain-map output only |
| `--max-width` / `--max-height` / `--max-long-edge` | none | positive integer, display orientation, downscale only |
| `--max-megapixels` | none | decimal >= 0.000001, 1 MP = 1,000,000 pixels |
| `--verify` | `header` | `header`, `full` |
| `--threads` | CPU count ÷ jobs | 1...CPU count |
| `--jobs` | 2 (batch only) | 1...CPU count; batch only |

`--jobs × --threads` must not exceed the logical CPU count. `--jobs` outside
`batch` is an error. Inapplicable codec options (for example `--quality` with
PNG, `--speed` or `--yuv` outside AVIF, `--gain-*` without AVIF gain-map output,
or `--lossless false` with PNG) fail before pixel processing.

### Format and HDR capability matrix

| Codec | Encode | Depth | Alpha | Direct PQ | Direct HLG | ISO gain map | Quality | Speed / YUV | ICC |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| AVIF | yes | 8/10/12 | yes | yes | yes | yes | yes | yes | yes |
| HEIC | yes | 8/10 | yes | yes | no | no | yes | no | yes |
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
  base already stored in the gain map; direct PQ/HLG inputs use the selected
  tone mapper.
- AVIF `--hdr-mode auto`/`gainmap` writes an ISO gain map; `pq`/`hlg` writes
  direct HDR. HEIC and PNG `auto` resolves to direct PQ, and explicit `hlg` or
  `gainmap` is rejected. JPEG HDR is rejected.
- Direct PQ/HLG output requires BT.2020 primaries; non-BT.2020 `--color-space`
  with direct HDR is rejected. HDR depth must be at least 10 (PNG must be 16).
- Explicit `--hdr-mode pq` on an SDR input stays SDR for legacy compatibility;
  use `--dynamic-range hdr` if an SDR-to-HDR attempt should error.

### Color handling

- Display P3 and BT.2020 SDR are preserved as SDR; they are **not** treated as
  HDR merely because of their primaries or bit depth.
- `--color-space` remaps pixels in linear light. A preserved ICC profile is
  written only when the source primaries are kept and the output is SDR/HDR with
  matching color signaling; explicit remapping drops the stale ICC.
- HDR outputs use CICP/gain-map signaling and do not write a conflicting source
  ICC. Custom/unknown ICC input is rendered through Core Image/ColorSync.
- Core Image color conversion can produce tiny negative linear components for
  saturated colors; `renderCGImageToLinear` clamps those to zero (physical light)
  while keeping HDR highlights above 1.0.

### Tone mapping parameters

Tone mapping operates in linear light and scales RGB together by the mapped
maximum channel, preserving hue/chromaticity and leaving alpha unchanged.

- **reference-white** (default): knee `k = 0.95`. Below the knee
  `f(x) = x`; above it
  `f(x) = k + (1 - k) * (1 - exp(-(x - k) / (1 - k)))`.
  Values below 0.95 of SDR white are preserved exactly, above-knee highlights
  roll off smoothly and asymptotically toward 1.0 instead of hard clipping.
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
- **web**: removes GPS, creator/artist/copyright, dates/times, serial numbers,
  camera owner/lens identifying fields, software/edit history, MakerNote,
  UserComment and thumbnail references. Keeps orientation and neutral container
  display fields. Filtering is best-effort for arbitrary custom XMP namespaces;
  inspect shared derivatives.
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
Multiple limits choose the largest size satisfying all of them, rounded to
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
  through Image I/O's SDR/HDR renditions and re-encoded as ISO gain map when
  targeting AVIF; byte compatibility is not assumed.
- Gain-map input to SDR output reuses the stored SDR base directly. Direct HDR
  input converted to gain-map output uses the selected tone mapper for the SDR
  base. Gain-map output is verified to contain a valid map and HDR signaling.
- Output verification (`--verify header|full`) re-parses the encoded container
  and checks dimensions/codec/signaling; `full` also decodes all pixels and gain
  map alternate and validates finite/non-negative values and alpha range. It
  does not visually compare source and output or prove perceptual equality.
- AVIF encoding additionally validates resulting header fields and, in `full`
  mode, the decoded gain map through libavif.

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
  exclusive rename. Existing paths are never overwritten.
- Rerunning with identical input/options skips outputs whose receipt matches.
  Changed content/options or a missing receipt is a collision error, not an
  overwrite. Interrupted `.partial` files are ignored.
- Progress, per-file errors, elapsed time and size summary are written to stderr;
  any file error exits with status 1.
- Parallelism is bounded by `--jobs`, with per-image thread budget inside the
  job. Per-image pixel budget is `min(100M, physicalMemory / 192 / jobs)`
  (approximate memory guard, not a hard RSS limit). Use `--jobs 1` for very
  large images.

Requires filesystems supporting extended attributes and exclusive rename
(APFS on macOS).

## Tests and benchmarks

`swift test` currently runs **38 tests**: 26 integration tests plus 4 tests each
in `ImageCoreTests`, `ImageProcessingTests` and `ImageEncoderTests`.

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

Measured in release mode on Apple M5 (10 logical CPUs, 24 GiB RAM, macOS 27.4)
with two synthetic 4032×3024 striped JPEGs (sRGB and Display P3, 831,628 bytes
total). The machine was under background load, so timings are rough:

| Run | Verification | Wall time | Max RSS | Output/input |
| --- | --- | ---: | ---: | ---: |
| batch `--jobs 1 --threads 10` | header | ~11.1 s | ~815 MiB | 10.72% |
| batch `--jobs 2 --threads 5` | header | ~9.7 s | ~1116 MiB | 10.72% |
| batch `--jobs 2 --threads 5` | full | ~6.5 s | ~1772 MiB | 10.72% |

Single 4032×3024 sRGB JPEG → `--verify full` (one run): AVIF ~6.6 s (45 KB),
HEIC ~2.0 s (237 KB), PNG ~3.4 s (1.93 MB), JPEG ~1.7 s (349 KB). Synthetic
patterns are not representative of photographic compression ratios or real-world
throughput.

## Limitations and unverified items

- Verified only on macOS 27.4 / Apple Silicon / Swift 6.4.4 / libavif 1.4.2.
  Older macOS, other architectures, Linux and Windows are unverified.
- Apple gain-map input was verified with a synthetic Apple gain-map HEIC. Real
  iPhone/Apple Photos captures, actual hardware HDR rendering and third-party
  viewer compatibility are unverified. Apple-style gain-map **encoding** is not
  implemented; only ISO gain-map AVIF output is supported.
- Direct PQ signaling in Image I/O HEIC/PNG and 10/16-bit profiles depends on
  platform support; viewer behavior outside this environment is unverified.
- Lossless AVIF means quality 100 + 4:4:4 and is not guaranteed bit-exact due to
  RGB↔YUV conversion/quantization.
- Multi-image, animated and multi-page inputs are rejected. CMYK/grayscale/
  floating-point inputs may be converted to RGB by Image I/O; exotic profiles
  and unsupported codecs are errors or best-effort.
- Metadata preservation/filtering is limited by Image I/O/libavif and best-effort
  for custom XMP namespaces, MakerNote, thumbnails and all edit histories.
  `web` filtering should be checked on sensitive files before publishing.
- Verification checks structural integrity and decodability, not visual identity
  or colorimetric equality. Gain-map re-encoding recomputes rather than clones
  source map bytes; headroom may differ from the source.
- Existing SDR/gain-map AVIF ICC profiles may not reconstruct HDR in every
  viewer; HDR outputs use CICP/explicit signaling.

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
- Stronger structured XMP namespace filtering and explicit metadata manifests.
- Encode support for additional formats (e.g. WebP), animated/multi-page
  handling, streaming I/O, SIMD acceleration and cross-platform builds.
