#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Run from GNPL root. No fetch, hooks, database writes or runtime downloads.
set -euo pipefail
store=${1:?supply the Lithoglyph checkout}
zig=${LITH_ZIG:-zig}
pin=3c3aaab0b662b2faa8213d4ece3ffc8db37c9781
if [[ $("$zig" version) != 0.15.2 ]]; then
    echo "Use LITH_ZIG to select Zig 0.15.2 for Lithoglyph" >&2
    exit 2
fi
if [[ $(git -C "$store" rev-parse HEAD) != "$pin" ]]; then
    echo "Expected Lithoglyph $pin" >&2
    exit 2
fi
for unit in blocks crypto; do
    file=core-zig/src/$unit.zig
    [[ $(git -C "$store" hash-object --no-filters "$file") == "$(git -C "$store" rev-parse "$pin:$file")" ]] ||
        { echo "Modified Lithoglyph $file" >&2; exit 2; }
done
mkdir -p .lake/build/bin
"$zig" build-exe --dep lith -Mroot=adapter/snapshot.zig \
    -Mlith="$store/core-zig/src/blocks.zig" -femit-bin=.lake/build/bin/gnpl-snapshot
