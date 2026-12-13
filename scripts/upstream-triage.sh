#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."

fetch=true
ref=upstream/main
usage() { echo "usage: $0 [--no-fetch] [--upstream-ref <ref>]" >&2; exit 2; }
while (($#)); do
    case "$1" in
        --no-fetch) fetch=false ;;
        --upstream-ref) (($# >= 2)) || usage; ref=$2; shift ;;
        *) usage ;;
    esac
    shift
done

# The final Sync Log row is the high-water mark. Keep the fork base as historical context.
base=$(awk -F'`' '/^## Sync Log$/ { logbook=1; next }
    logbook && /^\| [0-9]/ { sha=$2 } END { print sha }' docs/UPSTREAM_SYNC.md)
[[ "$base" =~ ^[0-9a-f]{40}$ ]] || { echo "Invalid Sync Log SHA" >&2; exit 1; }
if "$fetch"; then git fetch upstream; fi
tip=$(git rev-parse --verify --end-of-options "$ref^{commit}")
git merge-base --is-ancestor "$base" "$tip" || { echo "Sync Log SHA is not an ancestor of $ref" >&2; exit 1; }

paths=(Sources/ReelCore Sources/ReelEngine Sources/CReelDeps scripts/deps.sh)
seams=$(mktemp)
trap 'rm -f "$seams"' EXIT
git diff --name-only "$base..HEAD" -- "${paths[@]}" > "$seams"
printf 'Reviewed %s..%s (%s)\n' "$base" "$tip" "$ref"
git log --reverse --topo-order --format=%H "$base..$tip" -- "${paths[@]}" |
while IFS= read -r sha; do
    files=$(git diff-tree --no-commit-id --name-only -r -m "$sha" -- "${paths[@]}")
    risk=STANDARD
    if grep -Fxf "$seams" <<< "$files" >/dev/null; then risk="HIGH-RISK SEAM OVERLAP"; fi
    printf '[%s] %.12s %s\n' "$risk" "$sha" "$(git show -s --format=%s "$sha")"
done

cat <<'GATE'

Mandatory merge gate for sync/upstream-YYYY-MM-DD
set -e
unset REEL_ALLOW_AUDIO
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=8 REEL_NO_UPDATES=1
scratch=$(mktemp -d "$TMPDIR/psycho-frame-sync.XXXXXXXX")
swift package dump-package
swiftlint lint --strict
swiftlint lint --strict Examples/PsychoFrameHarness/Package.swift Examples/PsychoFrameHarness/Sources
swift build --scratch-path "$scratch/root" --target PsychoFrame
swift test --scratch-path "$scratch/root" --filter PsychoFrameTests
swift test --scratch-path "$scratch/root" --filter ReelCoreTests
swift run --package-path Examples/PsychoFrameHarness --scratch-path "$scratch/harness" PsychoFrameHarness --self-test
GATE
