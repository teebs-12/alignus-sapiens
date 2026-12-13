#!/bin/sh
# Install Alignus Sapiens into REAPER on this Mac: the script and its lib/ go to Scripts/AlignusSapiens.
# Only this script's own folder is written to. A running Alignus Sapiens window keeps the old code until it is
# closed and opened again.
set -e
here=$(cd "$(dirname "$0")/.." && pwd)
dest="$HOME/Library/Application Support/REAPER/Scripts/AlignusSapiens"
mkdir -p "$dest/lib"
cp "$here/AlignusSapiens.lua" "$dest/"
cp "$here"/lib/*.lua "$dest/lib/"
echo "Installed in $dest"
