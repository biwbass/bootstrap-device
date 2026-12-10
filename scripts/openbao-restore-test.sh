#!/bin/bash
# Rehearse an OpenBao restore without touching the real server.
#
#   scripts/openbao-restore-test.sh <snapshot.snap>
#
# Starts a throwaway OpenBao on this machine (localhost only), restores the
# snapshot into it, and checks that the seal key unlocks the data. Given the
# recovery keys, it also lists what came back. Secret values are never printed.
# Everything is deleted on exit.
#
# The restored data insists on writing its audit log where the real server does,
# so this creates that folder for the run (asking for your sudo password) and
# removes it afterwards.
set -euo pipefail
umask 077

# Must match openbao_seal_key_id in inventory/group_vars/vm_host.yml.
KEY_ID="${KEY_ID:-20261209-1}"
PORT="${PORT:-18200}"
# Must match the audit device in playbooks/templates/openbao.hcl.j2.
AUDIT_LOG="${AUDIT_LOG:-/opt/openbao/logs/audit.log}"

die() { echo "ERROR: $*" >&2; exit 1; }
ok() { echo "OK: $*"; }

[ $# = 1 ] || die "usage: $0 <snapshot.snap>"
snap=$1
[ -r "$snap" ] || die "cannot read $snap"
command -v bao >/dev/null || die "bao is not installed (brew install openbao)"
command -v jq >/dev/null || die "jq is not installed (brew install jq)"
contents=$(tar -tzf "$snap") || die "$snap is not a readable snapshot"
grep -q 'state\.bin' <<<"$contents" || die "$snap has no state.bin"
audit_dir=$(dirname "$AUDIT_LOG")
[ ! -e "$audit_dir" ] ||
  die "$audit_dir already exists. Run this somewhere other than the real server."

work=$(mktemp -d)
pid=
made=() # folders created for the audit log, deepest first
cleanup() {
  if [ -n "$pid" ]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  rm -rf "$work"
  if [ ${#made[@]} -gt 0 ]; then
    rm -f "$AUDIT_LOG"
    local d
    for d in "${made[@]}"; do
      rmdir "$d" 2>/dev/null || sudo rmdir "$d" || echo "Could not remove $d" >&2
    done
  fi
  echo "Throwaway server stopped and its files deleted."
}
trap cleanup EXIT
trap 'exit 130' INT TERM

read -rsp "Seal key (base64, from your password manager; input is hidden): " key
echo
printf '%s' "$key" | base64 -d >"$work/seal.key" 2>/dev/null || die "that is not base64"
unset key
[ "$(wc -c <"$work/seal.key")" -eq 32 ] || die "the seal key should decode to 32 bytes"

missing=()
d=$audit_dir
while [ ! -e "$d" ]; do
  missing=("$d" ${missing[@]+"${missing[@]}"}) # shallowest first
  d=$(dirname "$d")
done
for d in "${missing[@]}"; do
  if ! mkdir "$d" 2>/dev/null; then
    echo "Creating $d for this test (sudo)."
    sudo install -d -o "$(id -u)" -m 0755 "$d" || die "could not create $d"
  fi
  made=("$d" ${made[@]+"${made[@]}"})
done

mkdir "$work/data" "$work/home"
# No audit device here: a restored snapshot refuses to start if one is declared
# with a different log path from the real server's.
cat >"$work/openbao.hcl" <<EOF
api_addr     = "http://localhost:$PORT"
cluster_addr = "https://localhost:$((PORT + 1))"

storage "raft" {
  path    = "$work/data"
  node_id = "restore-test"
}

listener "tcp" {
  address         = "localhost:$PORT"
  cluster_address = "localhost:$((PORT + 1))"
  tls_disable     = true
  # Lets the recovery keys make a root token on this throwaway copy.
  disable_unauthed_generate_root_endpoints = false
}

seal "static" {
  current_key_id = "$KEY_ID"
  current_key    = "file://$work/seal.key"
}
EOF

# Keep the CLI away from your real login and server.
export HOME="$work/home" BAO_ADDR="http://localhost:$PORT"
unset BAO_TOKEN VAULT_TOKEN VAULT_ADDR BAO_NAMESPACE VAULT_NAMESPACE

if bao status >/dev/null 2>&1 || [ $? = 2 ]; then
  die "something is already listening on port $PORT; set PORT to another one"
fi

bao server -config="$work/openbao.hcl" >"$work/server.log" 2>&1 &
pid=$!

status() { bao status -format=json 2>/dev/null || true; }
wait_for() { # <jq filter> <what>
  for _ in $(seq 1 30); do
    kill -0 "$pid" 2>/dev/null || break
    status | jq -e "$1" >/dev/null 2>&1 && return 0
    sleep 1
  done
  tail -n 15 "$work/server.log" >&2
  die "$2"
}

wait_for 'has("initialized")' "the throwaway server did not start"
init=$(bao operator init -format=json) || die "could not initialize the throwaway server"
token=$(jq -r .root_token <<<"$init")
unset init
wait_for '.sealed == false' "the throwaway server did not unseal"
# A fresh node needs a moment to become leader before it accepts a restore.
for _ in $(seq 1 30); do
  BAO_TOKEN=$token bao operator raft list-peers >/dev/null 2>&1 && break
  sleep 1
done
ok "throwaway server is up"

BAO_TOKEN=$token bao operator raft snapshot restore -force "$snap" ||
  die "restore failed"
unset token

# Restart, so the data has to be unlocked from scratch with your seal key.
kill "$pid"
wait "$pid" 2>/dev/null || true
# The snapshot remembers the real server as the only cluster member, so this
# node would wait for it forever. peers.json makes this node the cluster.
printf '[{"id":"restore-test","address":"localhost:%s","non_voter":false}]\n' \
  "$((PORT + 1))" >"$work/data/raft/peers.json"
bao server -config="$work/openbao.hcl" >"$work/server.log" 2>&1 &
pid=$!
wait_for '.initialized and .sealed == false' \
  "restored data did not unlock: the seal key does not match this snapshot"
ok "snapshot restored, and your seal key unlocks it"
# Unsealed is not yet ready: health only succeeds once the node is active.
for _ in $(seq 1 60); do
  curl -sf -o /dev/null "$BAO_ADDR/v1/sys/health" && break
  sleep 1
done
if ! curl -sf -o /dev/null "$BAO_ADDR/v1/sys/health"; then
  grep '\[ERROR\]' "$work/server.log" | tail -n 5 >&2 || true
  die "the restored server never became active"
fi

echo
echo "To list what came back, enter your recovery keys one at a time."
echo "Press Enter on an empty line to skip."
read -rsp "Recovery key: " rkey
echo
[ -n "$rkey" ] || exit 0

# `bao operator generate-root` wants a token already, so use the endpoints that
# take recovery keys alone. Keys go over stdin to stay out of `ps`.
gen=$(curl -sf -X PUT -d '{}' "$BAO_ADDR/v1/sys/generate-root/attempt") ||
  die "could not start root token generation"
nonce=$(jq -r .nonce <<<"$gen")
otp=$(jq -r .otp <<<"$gen")
while :; do
  gen=$(printf '%s' "$rkey" |
    jq -Rsc --arg nonce "$nonce" '{key: ., nonce: $nonce}' |
    curl -sf -X PUT --data-binary @- "$BAO_ADDR/v1/sys/generate-root/update") ||
    die "that recovery key was not accepted"
  [ "$(jq -r .complete <<<"$gen")" = true ] && break
  read -rsp "Recovery key ($(jq -r '"\(.progress) of \(.required) entered"' <<<"$gen")): " rkey
  echo
  [ -n "$rkey" ] || exit 0
done
unset rkey
# The token comes back XORed with the one-time password. (`-decode` would need
# a token to run.)
BAO_TOKEN=$(ENC=$(jq -r .encoded_token <<<"$gen") OTP=$otp perl -MMIME::Base64 -e '
  my $t = $ENV{ENC};
  $t .= "=" while length($t) % 4;
  print decode_base64($t) ^ $ENV{OTP};
') || die "the recovery keys did not produce a token"
export BAO_TOKEN
ok "recovery keys work"

echo
echo "Login methods: $(bao auth list -format=json | jq -r 'keys | join(" ")')"
echo "Policies:      $(bao policy list -format=json | jq -r 'join(" ")')"
echo "Secrets (names only):"
list() { # <prefix>
  local entry
  bao kv list -format=json -mount=secret "${1:-/}" 2>/dev/null | jq -r '.[]?' |
    while IFS= read -r entry; do
      case $entry in
        */) list "$1$entry" ;;
        *) echo "  secret/$1$entry" ;;
      esac
    done
}
list ""
