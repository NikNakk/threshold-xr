#!/bin/zsh
# Sequential private replays. Run from the development checkout with Steam ready.
set -eu
umask 077
if (( $# != 2 )); then
    print -u2 'Usage: scripts/regression/earth-sweep.zsh INSTRUMENTED_XRIZER NEW_OUTPUT'
    exit 2
fi
xrizer=${1:A}
runs=${2:A}
driver="$HOME/Code/Builds/txr-zink-replay"
txr=.build/debug/threshold-xr-service
clip="$HOME/Code/threshold-captures/session-20261125-001925/session.jsonl"
[[ -x $txr && -f $clip && -f "$xrizer/openvr/bin/vrclient_x64.dll" ]] || {
    print -u2 'Check the development CLI, recording and timing DLL.'
    exit 2
}
(cd "$driver" && shasum -a 256 -c SHA256SUMS)
mkdir "$runs"
common=(dev probe earth --replay "$clip" --start 25 --seconds 2 --height-offset 1.2
        --warmup 480 --earth-timings "$xrizer")
zink=(--earth-zink --earth-icd "$driver/driver.json")
for size in 896x1007 1400x1428 2000x2040 2800x2856; do
    order=(wine zink)
    if [[ $size == 896x1007 || $size == 2000x2040 ]]; then
        order=(zink wine)
    fi
    for route in "${order[@]}"; do
        flags=()
        if [[ $route == zink ]]; then flags=("${zink[@]}"); fi
        "$txr" "${common[@]}" --earth-eye "$size" "${flags[@]}" --output "$runs/$route-$size"
    done
done
"$txr" "${common[@]}" "${zink[@]}" --earth-eye 2000x2040 --earth-kk-profile --output "$runs/profile-2000x2040"
for size in 2000x2040 1400x1428 2800x2856; do
    "$txr" "${common[@]}" "${zink[@]}" --earth-eye "$size" --earth-fdm \
        --baseline "$runs/zink-$size" --output "$runs/fdm-$size"
done
