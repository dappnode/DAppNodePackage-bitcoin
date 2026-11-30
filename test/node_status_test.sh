#!/bin/sh

# Tests for src/node-status.sh, the healthcheck that prints the node status report
# Run from anywhere with any POSIX sh: sh test/node_status_test.sh
# Needs jq and the shared helpers of dappnode/staker-package-scripts, by default
# from a clone next to this repository; set NODE_STATUS_TOOLS to use another path.
# Bitcoin Core is stubbed by a curl function that answers the batch request,
# and the clock by a date function.

cd "$(dirname "$0")/.." || exit 1
REPO=$PWD
NODE_STATUS_TOOLS=${NODE_STATUS_TOOLS:-$REPO/../staker-package-scripts/scripts/node_status_tools.sh}
export NODE_STATUS_TOOLS
if [ ! -r "$NODE_STATUS_TOOLS" ]; then
    echo "Shared helpers not found at $NODE_STATUS_TOOLS (set NODE_STATUS_TOOLS)" >&2
    exit 1
fi
SCRIPT=$REPO/src/node-status.sh

PASS=0
FAIL=0
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT

# check <name> <expected> <actual>
check() {
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
    fi
}

NOW=1764500000

# shellcheck disable=SC2329 # called by the script under test
date() {
    echo "$NOW"
}

# Reply entry of the batch for id $1: nothing when $2 is empty, a warm-up
# error for "warmup:<message>", a generic error for "error", else the result $2
reply_entry() {
    case $2 in
    "") ;;
    warmup:*) jq -cn --arg id "$1" --arg m "${2#warmup:}" '{jsonrpc: "2.0", id: $id, error: {code: -28, message: $m}}' ;;
    error) jq -cn --arg id "$1" '{jsonrpc: "2.0", id: $id, error: {code: -1, message: "boom"}}' ;;
    *) jq -cn --arg id "$1" --argjson r "$2" '{jsonrpc: "2.0", id: $id, result: $r}' ;;
    esac
}

# Stub curl: records its arguments, URL, timeout and the config it reads on
# stdin, then exits with R_RC when set (7 refused, 28 timeout) or prints the
# batch reply built from R_CHAIN, R_NET and R_INDEX (or R_BODY verbatim)
# followed by the HTTP status R_HTTP, as -w '\n%{http_code}' does.
# shellcheck disable=SC2329 # called by the script under test
curl() {
    echo call >>"$TMP/calls"
    printf '%s\n' "$*" >>"$TMP/args"
    _prev="" _url=""
    for _arg in "$@"; do
        [ "$_prev" = "--max-time" ] && printf '%s\n' "$_arg" >>"$TMP/timeouts"
        [ "$_prev" = "-K" ] && [ "$_arg" = "-" ] && cat >>"$TMP/config"
        _prev=$_arg
        _url=$_arg
    done
    printf '%s\n' "$_url" >>"$TMP/urls"
    if [ -n "$R_RC" ]; then
        printf '\n000'
        return "$R_RC"
    fi
    if [ -n "$R_BODY" ]; then
        printf '%s' "$R_BODY"
    elif [ "$R_HTTP" = 200 ]; then
        {
            reply_entry chain "$R_CHAIN"
            reply_entry net "$R_NET"
            reply_entry index "$R_INDEX"
        } | jq -cs .
    fi
    printf '\n%s' "$R_HTTP"
}

# getblockchaininfo result: chain_info <blocks> <headers> <time> <verificationprogress> <initialblockdownload> [jq update]
chain_info() {
    jq -cn --argjson b "$1" --argjson h "$2" --argjson t "$3" --argjson v "$4" --argjson i "$5" '
        {chain: "main", blocks: $b, headers: $h, bestblockhash: "00ab", time: $t, mediantime: ($t - 3000),
            verificationprogress: $v, initialblockdownload: $i, chainwork: "00ff", size_on_disk: 700000000000,
            pruned: false, warnings: []}
        | '"${6:-.}"
}

GENESIS_TIME=1231006505
TIP_TIME=$((NOW - 600))
NET_INFO='{"version":320100,"connections":10,"connections_in":0,"connections_out":10,"networkactive":true,"warnings":[]}'
INDEX_SYNCED='{"txindex":{"synced":true,"best_block_height":925000}}'

# A node at the head of mainnet with 10 peers and its transaction index built
reset_node() {
    unset BTC_RPCUSER BTC_RPCPASSWORD BTC_RPCPORT
    R_RC=""
    R_BODY=""
    R_HTTP=200
    R_CHAIN=$(chain_info 925000 925000 "$TIP_TIME" 1 false)
    R_NET=$NET_INFO
    R_INDEX=$INDEX_SYNCED
}

# Source the script, so that it sees the stubs; its exit leaves only the subshell it runs in
source_script() {
    # shellcheck source=/dev/null
    . "$SCRIPT"
}

# Run the script with the stubs: sets OUT (stdout), ERR (stderr), RC and CALLS (number of requests)
run_script() {
    : >"$TMP/calls"
    : >"$TMP/args"
    : >"$TMP/urls"
    : >"$TMP/timeouts"
    : >"$TMP/config"
    OUT=$(source_script 2>"$TMP/stderr")
    RC=$?
    ERR=$(cat "$TMP/stderr")
    CALLS=$(wc -l <"$TMP/calls" | tr -d ' ')
}

# Prints true when $1 is a status report that respects the contract
report_valid() {
    printf '%s' "$1" | jq -r '
        def count: type == "number" and . >= 0 and . == floor;
        def text($n): type == "string" and length > 0 and length <= $n;
        type == "object"
        and .version == 1
        and (.state as $s | ["starting", "syncing", "synced", "error"] | index($s) != null)
        and ((keys - ["version", "state", "phase", "progress", "height", "headTime", "position", "target",
            "unit", "peers", "awaitingTarget", "background", "issues", "details"]) == [])
        and (.phase == null or (.phase | text(60) and (endswith(".") | not) and (endswith("…") | not)))
        and (.progress == null or (.progress | type == "number" and . >= 0)
            and .progress <= (if .state == "synced" then 100 else 99.9 end))
        and all(.height, .headTime, .position, .target, .peers; . == null or count)
        and (.awaitingTarget == null or .awaitingTarget == true)
        and (.background == null or (.background | text(60)))
        and (.issues == null or (.issues | length <= 5 and all(.[]; text(120))))
        and (.details == null or (.details | length <= 8 and all(.[]; (.label | text(40)) and (.value | text(120)))))
        and ((has("progress") and has("position")) | not)
        and (tojson | utf8bytelength <= 2048)
    ' 2>/dev/null
}

# The single request must be local, bounded and carry no credentials in its arguments
check_request() {
    check "$1: one request" "1" "$CALLS"
    check "$1: only local calls" "" "$(grep -v '^http://127\.0\.0\.1:' "$TMP/urls")"
    check "$1: bounded timeout" "" "$(grep -vx 5 "$TMP/timeouts")"
    check "$1: credentials on stdin" 'user = "dappnode:dappnode"' "$(cat "$TMP/config")"
    check "$1: no credentials in the arguments" "" "$(grep -e dappnode -e user "$TMP/args")"
}

# The report must be a single JSON line that respects the contract
check_contract() {
    _lines=$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')
    check "$1: one line" "1" "$_lines"
    check "$1: valid report" "true" "$(report_valid "$OUT")"
    check "$1: nothing on stderr" "" "$ERR"
}

# expect_report <name> <expected report> [expected exit code]
expect_report() {
    run_script
    check "$1: report" "$2" "$OUT"
    check "$1: exit code" "${3:-0}" "$RC"
    check_request "$1"
    check_contract "$1"
}

# expect_nothing <name>: no report, a short message on stderr and a failing exit code
expect_nothing() {
    run_script
    check "$1: no report" "" "$OUT"
    check "$1: fails" "true" "$([ "$RC" -ne 0 ] && echo true)"
    check "$1: says why on stderr" "true" "$([ -n "$ERR" ] && [ "${#ERR}" -lt 200 ] && echo true)"
    check_request "$1"
}

echo "Contract check"
check "rejects an unknown state" "false" "$(report_valid '{"version":1,"state":"waiting"}')"
check "rejects 100% while syncing" "false" "$(report_valid '{"version":1,"state":"syncing","progress":100}')"
check "rejects an unknown field" "false" "$(report_valid '{"version":1,"state":"synced","percent":3}')"
check "rejects a trailing period" "false" "$(report_valid '{"version":1,"state":"starting","phase":"Loading block index."}')"
check "rejects a trailing ellipsis" "false" "$(report_valid '{"version":1,"state":"starting","phase":"Loading block index…"}')"
check "rejects progress with position" "false" "$(report_valid '{"version":1,"state":"syncing","progress":1,"position":2}')"
check "accepts a full report" "true" "$(report_valid '{"version":1,"state":"syncing","phase":"Catching up","height":1,"peers":2,"details":[{"label":"A","value":"b"}]}')"

AT_HEAD='"height":925000,"headTime":'$TIP_TIME',"peers":10'

echo "Bitcoin Core not answering"
reset_node
R_RC=7
expect_report "connection refused" '{"version":1,"state":"starting"}'
R_RC=52
expect_report "empty reply" '{"version":1,"state":"starting"}'
R_RC=28
expect_nothing "timeout"
reset_node
R_HTTP=503
expect_nothing "work queue full"
reset_node
R_BODY="not json"
expect_nothing "reply not JSON"
reset_node
R_BODY='{"result":null,"error":{"code":-32700,"message":"Parse error"},"id":null}'
expect_nothing "reply not a batch"

echo "Credentials rejected"
reset_node
R_HTTP=401
expect_report "HTTP 401" '{"version":1,"state":"error","issues":["Bitcoin Core rejected the RPC credentials"]}' 1

echo "Warming up (RPC error -28)"
reset_node
R_CHAIN="warmup:Loading block index…"
R_NET="warmup:Loading block index…"
R_INDEX="warmup:Loading block index…"
expect_report "loading the block index" '{"version":1,"state":"starting","phase":"Loading block index"}'
R_CHAIN="warmup:Verifying blocks…"
expect_report "verifying blocks" '{"version":1,"state":"starting","phase":"Verifying blocks"}'
R_CHAIN="warmup:Loading P2P addresses..."
expect_report "three dots" '{"version":1,"state":"starting","phase":"Loading P2P addresses"}'
R_CHAIN="warmup:RPC server started"
expect_report "server just started" '{"version":1,"state":"starting","phase":"RPC server started"}'
R_CHAIN='warmup:Loading "<b>index</b>"'
expect_report "unsafe message dropped" '{"version":1,"state":"starting"}'
R_CHAIN="warmup:$(printf 'Loading a very long phase name that goes on and on and on and on forever')"
expect_report "long message dropped" '{"version":1,"state":"starting"}'
R_CHAIN=error
expect_nothing "other getblockchaininfo error"
R_CHAIN=""
expect_nothing "no getblockchaininfo entry"
R_CHAIN='{"blocks":5}'
expect_nothing "getblockchaininfo without time"

echo "Downloading block headers"
reset_node
R_CHAIN=$(chain_info 0 0 "$GENESIS_TIME" 1e-09 true)
R_NET='{"connections":3,"networkactive":true,"warnings":[]}'
expect_report "pre-synchronising headers" \
    '{"version":1,"state":"syncing","phase":"Downloading block headers","height":0,"headTime":'$GENESIS_TIME',"peers":3}'
R_CHAIN=$(chain_info 0 500000 "$GENESIS_TIME" 1e-09 true)
expect_report "headers accepted, no block yet" \
    '{"version":1,"state":"syncing","phase":"Downloading block headers","height":0,"headTime":'$GENESIS_TIME',"target":500000,"peers":3}'

echo "Downloading blocks"
reset_node
R_CHAIN=$(chain_info 400000 925000 1456000000 0.45678 true)
expect_report "measured by verificationprogress" \
    '{"version":1,"state":"syncing","phase":"Downloading blocks","progress":45.7,"height":400000,"headTime":1456000000,"target":925000,"peers":10}'
R_CHAIN=$(chain_info 924990 925000 $((NOW - 7000)) 0.99999 true)
expect_report "never 100 while in initial block download" \
    '{"version":1,"state":"syncing","phase":"Downloading blocks","progress":99.9,"height":924990,"headTime":'$((NOW - 7000))',"target":925000,"peers":10}'
R_CHAIN=$(chain_info 100 100 1231500000 3.1e-06 true)
expect_report "no headers ahead yet" \
    '{"version":1,"state":"syncing","phase":"Downloading blocks","progress":0,"height":100,"headTime":1231500000,"peers":10}'
R_CHAIN=$(chain_info 100 -1 1231500000 0.5 true)
expect_report "no best header" \
    '{"version":1,"state":"syncing","phase":"Downloading blocks","progress":50,"height":100,"headTime":1231500000,"peers":10}'

echo "Synced"
reset_node
expect_report "at the head" '{"version":1,"state":"synced",'"$AT_HEAD"'}'
R_CHAIN=$(chain_info 925000 925001 "$TIP_TIME" 1 false)
expect_report "next block being validated" '{"version":1,"state":"synced","height":925000,"headTime":'$TIP_TIME',"target":925001,"peers":10}'
R_CHAIN=$(chain_info 925000 925006 "$TIP_TIME" 1 false)
expect_report "six headers ahead" '{"version":1,"state":"synced","height":925000,"headTime":'$TIP_TIME',"target":925006,"peers":10}'
R_CHAIN=$(chain_info 925000 925000 $((NOW - 7200)) 1 false)
expect_report "tip exactly at the age limit" '{"version":1,"state":"synced","height":925000,"headTime":'$((NOW - 7200))',"peers":10}'
R_CHAIN=$(chain_info 925000 925000 $((NOW + 3600)) 1 false)
expect_report "tip time ahead of the clock" '{"version":1,"state":"synced","height":925000,"headTime":'$((NOW + 3600))',"peers":10}'
R_NET='{"connections":0,"networkactive":true,"warnings":[]}'
R_CHAIN=$(chain_info 925000 925000 "$TIP_TIME" 1 false)
expect_report "no peers is not an issue" '{"version":1,"state":"synced","height":925000,"headTime":'$TIP_TIME',"peers":0}'
R_NET=error
expect_report "getnetworkinfo failing" '{"version":1,"state":"synced","height":925000,"headTime":'$TIP_TIME'}'
reset_node
R_INDEX=error
expect_report "getindexinfo failing" '{"version":1,"state":"synced",'"$AT_HEAD"'}'
R_INDEX='{}'
expect_report "no index enabled" '{"version":1,"state":"synced",'"$AT_HEAD"'}'

echo "Freshness check out of initial block download"
reset_node
R_CHAIN=$(chain_info 925000 925000 $((NOW - 7201)) 1 false)
expect_report "tip too old, nothing ahead" \
    '{"version":1,"state":"syncing","phase":"Catching up","height":925000,"headTime":'$((NOW - 7201))',"peers":10}'
R_CHAIN=$(chain_info 925000 925007 "$TIP_TIME" 1 false)
expect_report "recent tip but seven headers ahead" \
    '{"version":1,"state":"syncing","phase":"Catching up","height":925000,"headTime":'$TIP_TIME',"position":925000,"target":925007,"peers":10}'
R_CHAIN=$(chain_info 924800 925000 $((NOW - 40000)) 0.9998 false)
expect_report "back after a day offline" \
    '{"version":1,"state":"syncing","phase":"Catching up","height":924800,"headTime":'$((NOW - 40000))',"position":924800,"target":925000,"peers":10}'

echo "Background work"
reset_node
R_INDEX='{"txindex":{"synced":false,"best_block_height":310000}}'
expect_report "building the transaction index" \
    '{"version":1,"state":"synced",'"$AT_HEAD"',"background":"Building transaction index","details":[{"label":"Building transaction index","value":"at block 310000"}]}'
R_INDEX='{"txindex":{"synced":true,"best_block_height":925000},"basic block filter index":{"synced":false,"best_block_height":12}}'
expect_report "building the block filter index" \
    '{"version":1,"state":"synced",'"$AT_HEAD"',"background":"Building block filter index","details":[{"label":"Building block filter index","value":"at block 12"}]}'
R_INDEX='{"txindex":{"synced":false,"best_block_height":310000},"coinstatsindex":{"synced":false,"best_block_height":5}}'
expect_report "building two indexes" \
    '{"version":1,"state":"synced",'"$AT_HEAD"',"background":"Building indexes","details":[{"label":"Building transaction index","value":"at block 310000"},{"label":"Building coin statistics index","value":"at block 5"}]}'
R_CHAIN=$(chain_info 925000 925007 "$TIP_TIME" 1 false)
R_INDEX='{"txospenderindex":{"synced":false,"best_block_height":7}}'
expect_report "background while catching up" \
    '{"version":1,"state":"syncing","phase":"Catching up","height":925000,"headTime":'$TIP_TIME',"position":925000,"target":925007,"peers":10,"background":"Building spent outputs index","details":[{"label":"Building spent outputs index","value":"at block 7"}]}'
reset_node
R_CHAIN=$(chain_info 925000 925000 "$TIP_TIME" 1 false \
    '.backgroundvalidation = {snapshotheight: 910000, blocks: 300000, bestblockhash: "00cd", mediantime: 1400000000, verificationprogress: 0.12345, chainwork: "00ee"}')
expect_report "validating an assumeutxo snapshot" \
    '{"version":1,"state":"synced",'"$AT_HEAD"',"background":"Validating UTXO snapshot","details":[{"label":"Snapshot validated","value":"12.3%"}]}'
R_CHAIN=$(chain_info 925000 925000 "$TIP_TIME" 1 false \
    '.backgroundvalidation = {snapshotheight: 910000, blocks: 909999, verificationprogress: 1}')
R_INDEX='{"txindex":{"synced":false,"best_block_height":0}}'
expect_report "snapshot first, never 100% while validating" \
    '{"version":1,"state":"synced",'"$AT_HEAD"',"background":"Validating UTXO snapshot","details":[{"label":"Snapshot validated","value":"99.9%"},{"label":"Building transaction index","value":"at block 0"}]}'

echo "Issues and details"
reset_node
R_CHAIN=$(chain_info 925000 925000 "$TIP_TIME" 1 false \
    '.warnings = ["This is a pre-release test build - use at your own risk", "Unknown new rules activated\n(versionbit 3)", ""]')
expect_report "warnings as issues" \
    '{"version":1,"state":"synced",'"$AT_HEAD"',"issues":["This is a pre-release test build - use at your own risk","Unknown new rules activated (versionbit 3)"]}'
R_CHAIN=$(chain_info 925000 925000 "$TIP_TIME" 1 false '.warnings = "Disk space is low"')
expect_report "warnings as a string (-deprecatedrpc=warnings)" \
    '{"version":1,"state":"synced",'"$AT_HEAD"',"issues":["Disk space is low"]}'
R_CHAIN=$(chain_info 925000 925000 "$TIP_TIME" 1 false '.warnings = ""')
expect_report "empty warning string" '{"version":1,"state":"synced",'"$AT_HEAD"'}'
R_CHAIN=$(chain_info 925000 925000 "$TIP_TIME" 1 false '.warnings = ["a","b","c","d","e","f"]')
expect_report "at most five issues" '{"version":1,"state":"synced",'"$AT_HEAD"',"issues":["a","b","c","d","e"]}'
reset_node
R_NET='{"connections":0,"networkactive":false,"warnings":[]}'
expect_report "network disabled" \
    '{"version":1,"state":"synced","height":925000,"headTime":'$TIP_TIME',"peers":0,"issues":["Network activity is disabled"]}'
reset_node
R_CHAIN=$(chain_info 925000 925000 "$TIP_TIME" 1 false '.pruned = true | .pruneheight = 800000 | .chain = "testnet4"')
expect_report "pruned testnet4 node" \
    '{"version":1,"state":"synced",'"$AT_HEAD"',"details":[{"label":"Pruned","value":"yes"},{"label":"Network","value":"testnet4"}]}'

echo "Credentials and port"
reset_node
# A double quote and a backslash, which the curl config needs escaped
QUOTE=$(printf '\042')
BACKSLASH=$(printf '\134')
BTC_RPCUSER="al${QUOTE}ice"
BTC_RPCPASSWORD="s3cr${BACKSLASH}et${QUOTE}pw"
BTC_RPCPORT=18443
export BTC_RPCUSER BTC_RPCPASSWORD BTC_RPCPORT
run_script
check "custom: report" '{"version":1,"state":"synced",'"$AT_HEAD"'}' "$OUT"
check "custom: escaped on stdin" 'user = "al\"ice:s3cr\\et\"pw"' "$(cat "$TMP/config")"
check "custom: not in the arguments" "" "$(grep -e ice -e s3cr "$TMP/args")"
check "custom: port" "http://127.0.0.1:18443/" "$(cat "$TMP/urls")"
R_HTTP=401
run_script
check "custom rejected: secret not printed" "" "$(printf '%s%s' "$OUT" "$ERR" | grep -e ice -e s3cr)"
R_RC=28
run_script
check "custom timeout: secret not printed" "" "$(printf '%s%s' "$OUT" "$ERR" | grep -e ice -e s3cr)"
reset_node

echo "Run as a command"
mkdir -p "$TMP/bin"
printf '#!/bin/sh\ncat >/dev/null\nprintf "\\n000"\nexit 7\n' >"$TMP/bin/curl"
chmod +x "$TMP/bin/curl"
OUT=$(PATH="$TMP/bin:$PATH" sh "$SCRIPT" 2>"$TMP/stderr")
RC=$?
check "command: report" '{"version":1,"state":"starting"}' "$OUT"
check "command: exit code" "0" "$RC"
check "command: nothing on stderr" "" "$(cat "$TMP/stderr")"
OUT=$(NODE_STATUS_TOOLS=/nonexistent sh "$SCRIPT" 2>/dev/null)
RC=$?
check "command: missing helpers print nothing" "" "$OUT"
check "command: missing helpers fail" "true" "$([ "$RC" -ne 0 ] && echo true)"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
