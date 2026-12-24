#!/usr/bin/env bash
#
# Read a deployed OutboundSwapper and compare its wiring with Config.sol.
#
#   ./script/inspect-swapper.sh 0xSWAPPER --chain injective-testnet
#   ./script/inspect-swapper.sh 0xSWAPPER --chain injective --token 0xERC20 --json
#
# Read-only: no key, no broadcast. There is no --env: the swapper has no operator, so prod and dev are wired alike.
#
# A swap leaves nothing behind, so any balance here arrived outside the two entry points (e.g. an IBC transfer
# without the hook memo) and has to be returned with refund(token, to, amount).
set -euo pipefail

# This file lives in script/, but Config.sol is read relative to the foundry root.
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# <name> <rpc> <expected chain id> <config suffix>, same table as inspect.sh.
CHAINS=(
  "injective-testnet  https://rpc-evm-injective.testnet.cosmoslabs.kr      1439  INJECTIVE_TESTNET"
  "injective          https://rpc-evm-injective.mainnet.cosmoslabs.kr      1776  INJECTIVE"
)

TARGET=""; CHAIN=""; RPC_OVERRIDE=""; JSON=0; TOKENS=()

usage() {
  cat <<EOF
Usage: script/inspect-swapper.sh <swapper-address> --chain <name> [--token <erc20>]... [--rpc-url <url>] [--json]

  --chain     one of the names below
  --token     also show the balance of this ERC20 (repeatable); INJ and USDC are always shown
  --rpc-url   use this RPC instead of the table's (still checked against the chain id)
  --json      emit one JSON object instead of the human-readable block

Chains:
$(for e in "${CHAINS[@]}"; do set -- $e; printf "  %-18s %-52s chainid %s\n" "$1" "$2" "$3"; done)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --chain)   CHAIN="${2:-}"; shift 2 ;;
    --token)   TOKENS+=("${2:-}"); shift 2 ;;
    --rpc-url) RPC_OVERRIDE="${2:-}"; shift 2 ;;
    --json)    JSON=1; shift ;;
    -h|--help) usage; exit 0 ;;
    0x*)       TARGET="$1"; shift ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

[[ -n "$TARGET" ]] || { echo "error: swapper address is required" >&2; usage >&2; exit 1; }
[[ -n "$CHAIN"  ]] || { echo "error: --chain is required" >&2; usage >&2; exit 1; }

RPC=""; WANT_ID=""; SUFFIX=""
for e in "${CHAINS[@]}"; do
  set -- $e
  if [[ "$1" == "$CHAIN" ]]; then RPC="$2"; WANT_ID="$3"; SUFFIX="$4"; fi
done
[[ -n "$RPC" ]] || { echo "error: unknown chain '$CHAIN'" >&2; usage >&2; exit 1; }
[[ -n "$RPC_OVERRIDE" ]] && RPC="$RPC_OVERRIDE"

TARGET="$(cast to-check-sum-address "$TARGET")" || { echo "error: '$TARGET' is not an address" >&2; exit 1; }
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

GOT_ID="$(cast chain-id --rpc-url "$RPC")" || { echo "error: RPC unreachable" >&2; exit 1; }
[[ "$GOT_ID" == "$WANT_ID" ]] || {
  echo "error: chain id mismatch - RPC reports $GOT_ID, expected $WANT_ID for '$CHAIN'" >&2; exit 1; }
[[ "$(cast code "$TARGET" --rpc-url "$RPC")" != "0x" ]] || {
  echo "error: no code at $TARGET on $CHAIN" >&2; exit 1; }

# cast appends a "[1e18]" hint to large integers; keep the number only.
call() { local o; o="$(cast call "$1" "$2" "${@:3}" --rpc-url "$RPC" 2>/dev/null)" && printf '%s' "${o%% *}" || printf 'n/a'; }

[[ "$(lower "$(call "$TARGET" 'IBC_HOOK_CALLER()(address)')")" == "0x0000000000000000000000000000000000000069" ]] || {
  echo "error: $TARGET is not an OutboundSwapper" >&2; exit 1; }

OWNER="$(call "$TARGET" 'owner()(address)')"
PENDING="$(call "$TARGET" 'pendingOwner()(address)')"
[[ "$PENDING" == "0x0000000000000000000000000000000000000000" ]] && PENDING="none"
VERSION="$(call "$TARGET" 'version()(uint256)')"
USDC="$(call "$TARGET" 'usdc()(address)')"
PAYMENT="$(call "$TARGET" 'paymentContract()(address)')"

config_addr() {
  grep -oE "^address constant $1_$SUFFIX = 0x[0-9a-fA-F]{40}" script/Config.sol | grep -oE '0x[0-9a-fA-F]{40}' || true
}
verdict() {
  if [[ -z "$2" ]]; then printf 'DRIFT (no Config value)'
  elif [[ "$(lower "$1")" == "$(lower "$2")" ]]; then printf 'ok'
  else printf 'DRIFT (Config says %s)' "$2"
  fi
}
V_USDC="$(verdict "$USDC" "$(config_addr USDC)")"
V_PAYMENT="$(verdict "$PAYMENT" "$(config_addr PAYMENT_CONTRACT)")"

# <label> <token> <balance in the smallest unit>
BALANCES=("INJ 0x0000000000000000000000000000000000000000 $(cast balance "$TARGET" --rpc-url "$RPC")")
BALANCES+=("USDC $USDC $(call "$USDC" 'balanceOf(address)(uint256)' "$TARGET")")
for t in ${TOKENS[@]+"${TOKENS[@]}"}; do
  BALANCES+=("ERC20 $t $(call "$t" 'balanceOf(address)(uint256)' "$TARGET")")
done

if [[ $JSON -eq 1 ]]; then
  B=""
  for e in "${BALANCES[@]}"; do set -- $e; B="$B${B:+, }{\"token\": \"$2\", \"balance\": \"$3\"}"; done
  cat <<EOF
{
  "chain": "$CHAIN",
  "chainId": $GOT_ID,
  "address": "$TARGET",
  "version": "$VERSION",
  "owner": "$OWNER",
  "pendingOwner": "$PENDING",
  "usdc": "$USDC",
  "paymentContract": "$PAYMENT",
  "configMatch": { "usdc": "$V_USDC", "paymentContract": "$V_PAYMENT" },
  "balances": [$B]
}
EOF
else
  echo "=========================================================="
  echo " $CHAIN (chain id $GOT_ID, verified) - OutboundSwapper"
  echo "=========================================================="
  printf "   address         = %s\n" "$TARGET"
  printf "   version         = %s\n" "$VERSION"
  printf "   owner           = %s\n" "$OWNER"
  printf "   pendingOwner    = %s\n" "$PENDING"
  printf "   usdc            = %-42s %s\n" "$USDC" "$V_USDC"
  printf "   paymentContract = %-42s %s\n" "$PAYMENT" "$V_PAYMENT"
  echo "----------------------------------------------------------"
  echo " balances (smallest unit)"
  for e in "${BALANCES[@]}"; do
    set -- $e
    if [[ "$3" == 0 || "$3" == "n/a" ]]; then NOTE=""
    else NOTE="   <- refund"; fi
    printf "   %-5s %s = %s%s\n" "$1" "$2" "$3" "$NOTE"
  done
  echo "=========================================================="
fi

case "$V_USDC$V_PAYMENT" in
  *DRIFT*) echo "error: the live wiring does not match Config.sol for $CHAIN" >&2; exit 1 ;;
esac
