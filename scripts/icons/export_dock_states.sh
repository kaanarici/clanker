#!/bin/zsh
# scripts/icons/export_dock_states.sh <doc.icon> <state> <outdir> [rendition...]
# Renders one Dock state (home, out or stop) from an Icon Composer document in every icon style:
# 512 px PNGs with the standard macOS icon margin, as Resources/DockStates expects. Needs Xcode.
set -eu
I="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
doc=$1; state=$2; out=$3; shift 3
renditions=("$@")
(( $# )) || renditions=(Default Dark ClearLight ClearDark TintedLight-{0..7} TintedDark-{0..7})
tmp=$(mktemp -d)
for r in $renditions; do
  base=${r%%-*}; extra=()
  if [[ $r == *-* ]]; then hue=${r##*-}; extra=(--tint-color $(python3 -c "print($hue/8)") --tint-strength ${TINT_STRENGTH:-0.75}); fi
  "$I" "$doc" --export-image --output-file "$tmp/$r.png" --platform macOS --rendition $base --width 824 --height 824 --scale 1 $extra >/dev/null
  python3 -I -c "
from PIL import Image
import sys
a=Image.open(sys.argv[1]).convert('RGBA'); c=Image.new('RGBA',(1024,1024),(0,0,0,0)); c.alpha_composite(a,(100,100))
c.resize((512,512),Image.LANCZOS).save(sys.argv[2])" "$tmp/$r.png" "$out/$state-$r.png"
done
rm -rf "$tmp"
