#!/bin/bash
# External photographic fixtures stay outside the checkout. Run after a release build.
set -euo pipefail
converter=${1:-.build/release/imageconverter}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
data=https://raw.githubusercontent.com/AOMediaCodec/libavif/5fe987bb5a79625e084b92675b7f4193a3ad815e/tests/data
for file in paris_exif_xmp_icc.jpg seine_hdr_gainmap_srgb.avif seine_sdr_gainmap_srgb.avif \
  seine_hdr_rec2020.avif apple_gainmap_v2.jpg
do
  curl --fail --silent --show-error --retry 3 "$data/$file" -o "$work/$file"
  "$converter" convert "$work/$file" -o "$work/$file.png" --dynamic-range sdr --metadata web --verify full
  sips -g pixelWidth -g pixelHeight "$work/$file.png"
  "$converter" info "$work/$file.png" --json > "$work/info.json"
  python3 - "$work/info.json" <<'PYTHON'
import json
import sys

with open(sys.argv[1]) as source:
    info = json.load(source)
if info["hdr"] or info["gainMap"]["present"] or info["codec"] != "png":
    sys.exit("expected a plain SDR PNG")
for tag in ("gps", "xmp", "dateTime", "makerNote", "thumbnail", "serialNumber"):
    if info["metadata"][tag]:
        sys.exit(f"unexpected web metadata: {tag}")
PYTHON
  if [[ "$file" != paris_exif_xmp_icc.jpg ]]; then
    for mode in pq hlg gainmap; do
      out="$work/$file.$mode.avif"
      "$converter" convert "$work/$file" -o "$out" --dynamic-range hdr --hdr-mode "$mode" \
        --verify full --metadata web
      avifdec "$out" "$out.png"
    done
  fi
done

# The two independently encoded Seine files store opposite base renditions.
# Compare the reconstructed SDR with the stored SDR, allowing codec error.
magick compare -metric MAE "$work/seine_hdr_gainmap_srgb.avif.png" \
  "$work/seine_sdr_gainmap_srgb.avif.png" null: 2>"$work/metric" || test "$?" = 1
cat "$work/metric"
awk -F '[()]' 'NF >= 3 && $2 + 0 < 0.035 { ok = 1 } END { exit !ok }' "$work/metric"
