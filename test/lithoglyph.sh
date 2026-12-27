#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Run from GNPL root after lake build. No mocks and no optional success paths.
set -euo pipefail
umask 077
store=${1:?supply the pinned Lithoglyph checkout}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cli=.lake/build/bin/gnpl
reader=.lake/build/bin/gnpl-snapshot
examples=examples/narration
bash scripts/build-snapshot.sh "$store"
"${LITH_ZIG:-zig}" build-exe --dep lith -Mroot=test/append-journal.zig \
    -Mlith="$store/core-zig/src/blocks.zig" -femit-bin="$work/append"
append() {
    cat > "$work/event"
    "$work/append" "$1" "$work/event"
}
expect() {
    local expected=$1 result=0
    shift
    "$@" > "$work/result" || result=$?
    if [[ $result != "$expected" ]]; then
        echo "Expected $expected, got $result from $*" >&2
        cat "$work/result" >&2
        exit 1
    fi
}
project() {
    expect "$1" "$cli" narrate --lithoglyph "$2" --revision "$3" \
        --projection "$examples/${4:-inspection}.gnpl"
}
refuse_import() {
    expect 2 "$reader" "$1" "$2"
    test ! -s "$work/result"
    project 2 "$1" "$2"
    jq -e '.status == "input-error" and (has("assertions") | not)' "$work/result" >/dev/null
}
base=$work/case.lgh
refuse_import "$base" latest
test ! -e "$base"
for i in 1 2 3; do
    jq -c --argjson i "$i" '{format:"gnpl-lith-v1",stream:"bridge-case",revision:$i,assert:.evidence[$i-1]}' \
        "$examples/evidence.json" | append "$base"
done
cp "$base" "$work/original"
expect 0 "$reader" "$base" latest
jq -e --slurpfile fixture "$examples/evidence.json" '
  .format == "gnpl-evidence-v1" and .revision == 3 and
  (.snapshot | test("^lith:bridge-case:[0-9a-f]{64}$")) and
  .evidence == $fixture[0].evidence' "$work/result" >/dev/null
cp "$work/result" "$work/before.json"
project 0 "$base" 3
jq -e --slurpfile snapshot "$work/before.json" '
  .status == "warranted" and .revision == 3 and .snapshot == $snapshot[0].snapshot and
  [.assertions[].warrant.evidence] == ["inspection-17","weather-3"]' "$work/result"
cp "$work/result" "$work/account.json"
expect 0 "$cli" narrate --evidence "$work/before.json" --projection "$examples/inspection.gnpl"
cmp "$work/result" "$work/account.json"
project 0 "$base" latest witness
jq -e '.assertions[0].claim.value == "open"' "$work/result"
project 1 "$base" latest inaccessible
jq -e '.code == "inaccessible-evidence" and .revision == 3 and (has("assertions")|not)' "$work/result"
project 1 "$base" 2
jq -e '.code == "missing-evidence" and .evidence == "weather-3"' "$work/result"
cmp "$base" "$work/original"
echo "PASS: historical import, rival, audience, attribution, order and unchanged bytes"

withdraw() {
    jq -cn --arg id "$2" --argjson rev "$3" \
        '{format:"gnpl-lith-v1",stream:"bridge-case",revision:$rev,withdraw:$id}' | append "$1"
}
other=$work/other.lgh
cp "$base" "$other"
withdraw "$base" inspection-17 4
withdraw "$other" witness-22 4
cp "$base" "$work/after"
project 1 "$base" latest
jq -e '.status == "refused" and .code == "evidence-withdrawn" and
  .evidence == "inspection-17" and .revision == 4 and (has("assertions")|not)' "$work/result"
cp "$work/result" "$work/refusal.json"
project 0 "$other" 4
jq -e --slurpfile prev "$work/account.json" --slurpfile rival "$work/refusal.json" '
  .revision == 4 and .status == "warranted" and .assertions == $prev[0].assertions and
  .snapshot != $prev[0].snapshot and .snapshot != $rival[0].snapshot' "$work/result"
for db in "$base" "$other"; do
    project 0 "$db" 3
    cmp "$work/account.json" "$work/result"
done
cmp "$base" "$work/after"
echo "PASS: cited withdrawal, unrelated control, same-revision forks and byte-exact replay"

# Compare the hypothetical Lean transition against a real append for every
# (projection, withdrawn ID) pair, with expected decisions fixed independently.
# The hypothetical account retains the source identity. A real append changes it.
weather=$work/weather.lgh
cp "$work/original" "$weather"
withdraw "$weather" weather-3 4
compare_withdrawal() {
    local db=$1 id=$2 view=$3 rc=$4
    project 0 "$db" 3 "$view"
    cp "$work/result" "$work/prior"
    expect "$rc" "$cli" counterfactual --evidence "$work/before.json" \
        --projection "$examples/$view.gnpl" --withdraw "$id"
    cp "$work/result" "$work/prediction"
    cp "$db" "$work/unread"
    project "$rc" "$db" 4 "$view"
    cmp "$db" "$work/unread"
    jq -e --slurpfile prior "$work/prior" --slurpfile pred "$work/prediction" \
        --arg id "$id" --argjson rc "$rc" '
      $pred[0] as $p |
      $p.before == $prior[0] and $p.withdrawnEvidence == $id and
      .revision == 4 and .snapshot != $prior[0].snapshot and
      (if $rc == 0 then
        $p.status == "preserved" and .status == "warranted" and
        .assertions == $prior[0].assertions and
        del(.snapshot) == ($p.after | del(.snapshot))
      else
        $p.status == "invalidated" and .status == "refused" and
        .code == "evidence-withdrawn" and .evidence == $id and
        (has("assertions") | not) and del(.snapshot, .revision) == $p.after
      end)' "$work/result" >/dev/null
}
compare_withdrawal "$base"    inspection-17 inspection 1
compare_withdrawal "$other"   witness-22    inspection 0
compare_withdrawal "$weather" weather-3     inspection 1
compare_withdrawal "$base"    inspection-17 witness    0
compare_withdrawal "$other"   witness-22    witness    1
compare_withdrawal "$weather" weather-3     witness    0
echo "PASS: all six counterfactual decisions agree with real appends, including loss of the second citation"

for rev in 0 01 -1 5 1_0 nonsense; do refuse_import "$base" "$rev"; done
for bad in 'missing' 'inspection-17'; do
    cp "$base" "$work/bad"
    withdraw "$work/bad" "$bad" 5
    refuse_import "$work/bad" latest
done
for change in '.revision=6' '.stream="other"' '.format="gnpl-lith-v2"' \
    '.extra=true' '.assert.confidence=101' '.assert.confidence="80"' \
    '.assert.withdrawn=true' '.assert.source=" "' '.assert.claim.unknown=1' \
    '.assert.audience=[null]' '.assert.id="inspection-17"'; do
    cp "$base" "$work/bad"
    jq -c '{format:"gnpl-lith-v1",stream:"bridge-case",revision:5,assert:(.evidence[0] | .id="new")}' \
        "$examples/evidence.json" | jq -c "$change" | append "$work/bad"
    refuse_import "$work/bad" latest
done
for payload in 'INSERT block_id=1 size=20' '{"format":"gnpl-lith-v1","stream":"bridge-case","revision":5,"withdraw":"weather-3","withdraw":"witness-22"}'; do
    cp "$base" "$work/bad"
    echo "$payload" | append "$work/bad"
    refuse_import "$work/bad" latest
done
# No partial output on tail loss, extra bytes, CRC damage, flags, bad id,
# wrong sequence or a broken back-link (headers lie outside the payload CRC).
for offset in 0 4160 4104 4112 4152 8240; do
    cp "$base" "$work/bad"
    printf '\377' | dd of="$work/bad" bs=1 seek="$offset" conv=notrunc status=none
    refuse_import "$work/bad" latest
done
cp "$base" "$work/bad"
truncate -s -1 "$work/bad"
refuse_import "$work/bad" latest
printf 'xx' >> "$work/bad"
refuse_import "$work/bad" latest
cmp "$base" "$work/after"
echo "PASS: malformed events, invalid selectors, broken chains, damaged payloads and extent errors"
