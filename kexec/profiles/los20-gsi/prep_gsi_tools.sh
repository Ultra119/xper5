#!/bin/bash
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
GSIDIR="${1:-$REPO/../gsi}"
mkdir -p "$GSIDIR"

# Create isolated virtual ext4 disk images on PC (zero phone flash writes!)
if [ ! -f "$GSIDIR/userdata.img" ]; then
    truncate -s 6G "$GSIDIR/userdata.img"
    mkfs.ext4 -F -L userdata -O ^metadata_csum "$GSIDIR/userdata.img"
fi
if [ ! -f "$GSIDIR/metadata.img" ]; then
    truncate -s 16M "$GSIDIR/metadata.img"
    mkfs.ext4 -F -L metadata -O ^metadata_csum "$GSIDIR/metadata.img"
fi
if [ ! -f "$GSIDIR/persist.img" ] && [ -f "$REPO/../backups/persist.img" ]; then
    cp "$REPO/../backups/persist.img" "$GSIDIR/persist.img"
fi
ls -lh "$GSIDIR"
