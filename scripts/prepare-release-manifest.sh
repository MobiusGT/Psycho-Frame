#!/usr/bin/env bash
# Validate a release copy in isolation and emit it to stdout. Never edit the input.
set -euo pipefail
if [[ $# -lt 3 || $# -gt 4 ]]; then
    echo "usage: $0 deps-X.Y.Z gpl|lgpl <SwiftPM-checksum> [Package.swift]" >&2
    exit 2
fi
tag=$1
flavor=$2
checksum=$3
source_manifest=${4:-"$(dirname "$0")/../Package.swift"}
[[ "$tag" =~ ^deps-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { echo "Expected deps-X.Y.Z" >&2; exit 2; }
[[ "$flavor" == gpl || "$flavor" == lgpl ]] || { echo "Invalid flavor" >&2; exit 2; }
[[ "$checksum" =~ ^[0-9a-f]{64}$ ]] || { echo "Invalid checksum" >&2; exit 2; }
work=$(mktemp -d "${TMPDIR:-/tmp}/pf-release.XXXXXXXX")
trap 'rm -r "$work"' EXIT

python3 - "$source_manifest" "$work/Package.swift" "$tag" "$flavor" "$checksum" <<'PY'
import pathlib, sys
source, output, tag, flavor, digest = sys.argv[1:]
text = pathlib.Path(source).read_bytes()
marker = b'let release: (tag: String, flavor: String, checksum: String)? = nil'
if text.count(marker) != 1:
    sys.exit("Expected exactly one local release tuple")
pin = f'("{tag}", "{flavor}", "{digest}")'.encode()
pathlib.Path(output).write_bytes(text.replace(marker, marker[:-3] + pin))
PY
swift package --package-path "$work" dump-package > "$work/dump.json"
python3 - "$work/dump.json" "$tag" "$flavor" "$checksum" <<'PY'
import json, sys
path, tag, flavor, digest = sys.argv[1:]
with open(path) as stream:
    manifest = json.load(stream)
targets = [t for t in manifest["targets"] if t["name"] == "PsychoFrameDeps"]
url = f"https://github.com/MobiusGT/Psycho-Frame/releases/download/{tag}/PsychoFrameDeps-{flavor}.xcframework.zip"
if (len(targets) != 1 or targets[0]["type"] != "binary" or targets[0].get("path")
        or targets[0].get("url") != url or targets[0].get("checksum") != digest
        or any(term in str(manifest) for term in ("unsafeFlags", "Sparkle", "ReelUI", "PsychoFrameHarness"))
        or not all("library" in p["type"] for p in manifest["products"])):
    sys.exit("Unexpected release manifest")
PY
cat "$work/Package.swift"
