#!/usr/bin/env bash
# setup-vault-for-mongodb.sh
#
# Prepares a Vault (HashiCorp Vault Enterprise or OpenBao) for the MongoDB VM chart:
#   1. PKI engine + role the VMs issue their TLS certificates from      (mdb-enc-01)
#   2. Issue-only policy and two AppRoles (bootstrap = single-use, renewal = persistent)
#   3. KV v1 secret  secret/mongodb/keymetadata  with created_date       (mdb-enc-03)
#   4. Optionally mints the per-VM secret-ids and prints them to the terminal ONLY
#
# Everything is created in the namespace you point VAULT_NAMESPACE at. The in-guest fetch script
# sends no X-Vault-Namespace header, so the PKI mount and AppRole auth MUST be in the ROOT namespace
# unless you front it differently. Default is root.
#
# Secrets handling:
#   - The admin token is read from a hidden prompt (or $VAULT_TOKEN if already exported).
#   - Nothing secret is written to disk. Secret-ids go to stdout only, with --mint.
#   - The script never prints the admin token.
#
# Usage:
#   VAULT_ADDR=https://vaultent-vault-ent.apps.<cluster-domain> \
#   VAULT_CACERT=/path/to/vault-ca.pem \
#   ./setup-vault-for-mongodb.sh --tenant-ns platform [--vms 3] [--mint] [--dry-run]
#
# Options:
#   --tenant-ns <ns>   Namespace the VMs run in (certificate SANs allowed under <ns>.svc.cluster.local)
#   --pki-mount <m>    PKI mount path            (default pki_int; matches chart vault.pkiMount)
#   --pki-role <r>     PKI role name             (default mongodb-server; matches chart vault.pkiRole)
#   --vms <n>          Number of VMs             (default 3)
#   --mint             Also mint wrapped bootstrap secret-ids and renewal secret-ids (prints them)
#   --wrap-ttl <t>     Wrap TTL of bootstrap ids (default 2h; must outlast commit -> sync -> first boot)
#   --dry-run          Print what would run; change nothing
#   -h, --help
#
# Requirements: vault or bao CLI, jq. An admin-capable token (not stored).
set -euo pipefail

TENANT_NS=""
PKI_MOUNT="pki_int"
PKI_ROLE="mongodb-server"
VMS=3
MINT=0
WRAP_TTL="2h"
DRY=0
BOOT_ROLE="mongodb-bootstrap"
RENEW_ROLE="mongodb-renewal"
POLICY="mongodb-issue"

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --tenant-ns) TENANT_NS="$2"; shift 2 ;;
    --pki-mount) PKI_MOUNT="$2"; shift 2 ;;
    --pki-role)  PKI_ROLE="$2"; shift 2 ;;
    --vms)       VMS="$2"; shift 2 ;;
    --mint)      MINT=1; shift ;;
    --wrap-ttl)  WRAP_TTL="$2"; shift 2 ;;
    --dry-run)   DRY=1; shift ;;
    -h|--help)   usage 0 ;;
    *) echo "Unknown argument: $1" >&2; usage 2 ;;
  esac
done

[ -n "$TENANT_NS" ] || { echo "ERROR: --tenant-ns is required" >&2; exit 2; }
[ -n "${VAULT_ADDR:-}" ] || { echo "ERROR: export VAULT_ADDR (https://...)" >&2; exit 2; }
case "$VAULT_ADDR" in https://*) ;; *) echo "ERROR: VAULT_ADDR must be https://" >&2; exit 2 ;; esac
printf '%s' "$TENANT_NS" | grep -Eq '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$' || { echo "ERROR: invalid namespace" >&2; exit 2; }

if command -v vault >/dev/null 2>&1; then V=vault; elif command -v bao >/dev/null 2>&1; then V=bao
else echo "ERROR: neither vault nor bao CLI found" >&2; exit 2; fi
command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required" >&2; exit 2; }

step() { echo; echo "==> $*"; }
run() { if [ "$DRY" = 1 ]; then echo "  [dry-run] $V $*"; else "$V" "$@"; fi; }

# --- token: never echoed, never stored --------------------------------------------------------
if [ -z "${VAULT_TOKEN:-}" ] && [ "$DRY" = 0 ]; then
  printf 'Vault admin token (input hidden): ' >&2
  read -r -s VAULT_TOKEN; echo >&2
  export VAULT_TOKEN
fi
[ "$DRY" = 1 ] || [ -n "${VAULT_TOKEN:-}" ] || { echo "ERROR: no token" >&2; exit 2; }
unset VAULT_NAMESPACE 2>/dev/null || true   # root namespace, see header

step "0. Preflight"
if [ "$DRY" = 0 ]; then
  "$V" status -format=json | jq -e '.initialized and (.sealed|not)' >/dev/null \
    || { echo "ERROR: Vault is not initialised/unsealed" >&2; exit 1; }
  echo "  Vault reachable, unsealed. Version: $("$V" status -format=json | jq -r '.version')"
  "$V" token lookup -format=json >/dev/null || { echo "ERROR: token invalid" >&2; exit 1; }
  echo "  Token valid (policies: $("$V" token lookup -format=json | jq -r '.data.policies|join(",")'))"
  echo "  Existing secret/ mount type: $("$V" secrets list -format=json | jq -r '."secret/".type + " v" + (."secret/".options.version // "1")' 2>/dev/null || echo 'none')"
fi

# --- 1. PKI --------------------------------------------------------------------------------------
step "1. PKI engine at ${PKI_MOUNT}/"
if [ "$DRY" = 0 ] && "$V" secrets list -format=json | jq -e --arg m "${PKI_MOUNT}/" 'has($m)' >/dev/null; then
  echo "  already mounted (skipped)"
else
  run secrets enable -path="$PKI_MOUNT" pki
  run secrets tune -max-lease-ttl=8760h "$PKI_MOUNT"
  cat <<EOF
  NOTE: ${PKI_MOUNT}/ has no issuing CA yet. Do ONE of (not automated, it depends on your PKI design):
    - generate an internal root:   $V write ${PKI_MOUNT}/root/generate/internal common_name="mongodb-vault-ca" ttl=87600h
    - or import your intermediate: $V write ${PKI_MOUNT}/intermediate/set-signed certificate=@signed.pem
  The role below fails to issue until a CA exists.
EOF
fi

step "1b. PKI role ${PKI_ROLE}"
# Member CN is <vm>.<headless svc>.<ns>.svc.cluster.local style FQDN; SANs include localhost/127.0.0.1.
run write "${PKI_MOUNT}/roles/${PKI_ROLE}" \
  allowed_domains="${TENANT_NS}.svc.cluster.local,${TENANT_NS}.svc,localhost" \
  allow_subdomains=true allow_bare_domains=true allow_localhost=true allow_ip_sans=true \
  allow_any_name=false enforce_hostnames=false \
  key_type=rsa key_bits=2048 server_flag=true client_flag=true \
  max_ttl=720h ttl=720h

# --- 2. Policy + AppRoles -------------------------------------------------------------------------
step "2. Policy ${POLICY} (issue only)"
if [ "$DRY" = 1 ]; then
  echo "  [dry-run] $V policy write $POLICY - <<< path \"${PKI_MOUNT}/issue/${PKI_ROLE}\" { capabilities = [\"create\",\"update\"] }"
else
  "$V" policy write "$POLICY" - <<EOF
path "${PKI_MOUNT}/issue/${PKI_ROLE}" { capabilities = ["create","update"] }
EOF
fi

step "2b. AppRole auth + roles"
if [ "$DRY" = 0 ] && "$V" auth list -format=json | jq -e 'has("approle/")' >/dev/null; then
  echo "  approle auth already enabled (skipped)"
else
  run auth enable approle
fi
# Bootstrap: secret-ids are single-use (delivered wrapped, consumed at first boot)
run write "auth/approle/role/${BOOT_ROLE}" token_policies="$POLICY" \
  secret_id_num_uses=1 secret_id_ttl=2h token_ttl=10m token_max_ttl=30m
# Renewal: persistent secret-ids for the daily renewal timer
run write "auth/approle/role/${RENEW_ROLE}" token_policies="$POLICY" \
  secret_id_num_uses=0 secret_id_ttl=0 token_ttl=10m token_max_ttl=30m

# --- 3. Key metadata (mdb-enc-03) ----------------------------------------------------------------
step "3. KV v1 at secret/ for mdb-enc-03 (secret/mongodb/keymetadata)"
if [ "$DRY" = 0 ]; then
  MT=$("$V" secrets list -format=json | jq -r '."secret/".type // empty')
  MV=$("$V" secrets list -format=json | jq -r '."secret/".options.version // "1"')
  if [ -z "$MT" ]; then
    run secrets enable -path=secret -version=1 kv
  elif [ "$MT" = "kv" ] && [ "$MV" = "2" ]; then
    echo "  WARNING: secret/ is KV v2. The chart's check reads /v1/secret/mongodb/keymetadata and expects"
    echo "           'created_date' directly under .data; KV v2 nests it under .data.data, so mdb_enc_03"
    echo "           would still FAIL. Not changing an existing mount. Options: mount a separate KV v1, or"
    echo "           change vm_checks.sh to read .data.data. Skipping the write."
    SKIP_KV=1
  else
    echo "  secret/ exists (type=$MT v$MV)"
  fi
fi
if [ "${SKIP_KV:-0}" != 1 ]; then
  run kv put secret/mongodb/keymetadata created_date="$(date -u +%F)" description="MongoDB encryption key metadata"
  run policy write mongodb-keymeta-read - <<EOF 2>/dev/null || true
path "secret/mongodb/keymetadata" { capabilities = ["read"] }
EOF
fi

# --- 4. Role IDs (not secret) and optional secret-id minting --------------------------------------
step "4. Role IDs (not secret). These go into the deployment as vault.roleId / vault.renewalRoleId"
if [ "$DRY" = 0 ]; then
  echo "  vault.roleId        = $("$V" read -field=role_id "auth/approle/role/${BOOT_ROLE}/role-id")"
  echo "  vault.renewalRoleId = $("$V" read -field=role_id "auth/approle/role/${RENEW_ROLE}/role-id")"
fi

if [ "$MINT" = 1 ]; then
  step "5. Minting ${VMS} bootstrap (wrapped, ttl ${WRAP_TTL}) and ${VMS} renewal secret-ids"
  echo "  Printed ONCE below. Copy them straight into the deployment form; do not save to a file or chat."
  if [ "$DRY" = 1 ]; then
    echo "  [dry-run] would mint $VMS wrapped + $VMS renewal secret-ids"
  else
    echo "  vault.wrappedSecretIds (member order):"
    for i in $(seq 1 "$VMS"); do
      "$V" write -wrap-ttl="$WRAP_TTL" -f -field=wrapping_token "auth/approle/role/${BOOT_ROLE}/secret-id" | sed 's/^/    /'
    done
    echo "  vault.renewalSecretIds (member order):"
    for i in $(seq 1 "$VMS"); do
      "$V" write -f -field=secret_id "auth/approle/role/${RENEW_ROLE}/secret-id" | sed 's/^/    /'
    done
  fi
else
  step "5. Secret-ids not minted (re-run with --mint right before deploying; wrapped ids expire in ${WRAP_TTL})"
fi

step "Done"
cat <<EOF
Remaining by hand:
  - Make sure ${PKI_MOUNT}/ has an issuing CA (see step 1 note).
  - Test issuance (shows the role works; discards the result):
      $V write -format=json ${PKI_MOUNT}/issue/${PKI_ROLE} common_name="test.${TENANT_NS}.svc.cluster.local" ttl=1h | jq -r .data.serial_number
  - vault.caCert in the deployment = the CA that signed the Vault LISTENER certificate (not the PKI CA above).
  - mdb_enc_03 also needs /etc/mongodb-vault-token in each VM; nothing in the chart writes it.
EOF
