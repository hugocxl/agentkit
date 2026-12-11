#!/bin/bash
# Renders the home page's pictures into assets/pictures/.
# The pictures are composed by the hugocxl.com repository (scripts/shots/compose.mjs there, which
# holds AgentKit's shot layouts and reads the screenshot library); this script only encodes them,
# at the widths the page's srcset names. The results are committed, so the site's build needs neither.
# Usage: scripts/pictures.sh <hugocxl.com checkout> [screenshot library folder]
set -euo pipefail
cd "$(dirname "$0")/.."
SITE="${1:?Usage: scripts/pictures.sh <hugocxl.com checkout> [screenshot library folder]}"
[ -z "${2:-}" ] || export SHOTS_LIBRARY="$2"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SHOTS_OUT="$WORK" node "$SITE/scripts/shots/compose.mjs" agentkit
rm -rf assets/pictures
mkdir -p assets/pictures
for picture in "$WORK"/agentkit/*; do
    name="$(basename "${picture%.*}")"
    case "$name" in
        hero-*) widths="800 1000 1400 2000" ;;
        *) widths="840 1680" ;;
    esac
    for width in $widths; do
        cwebp -quiet -q 80 -alpha_q 90 -resize "$width" 0 "$picture" -o "assets/pictures/$name-$width.webp"
    done
done
ls -l assets/pictures
