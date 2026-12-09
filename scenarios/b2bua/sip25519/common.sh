#!/bin/sh
#
# Shared provisioning for the SIP25519 scenario (one scheme per run).
#
# Called by scenarios/b2bua/sip25519/<scheme>/setup.sh as:
#   sh scenarios/b2bua/sip25519/common.sh <SCHEME>
#
# Provisions, in the BUILDDIR, using the B2BUA's offline key management
# CLI (sippy.Security.Sip25519.cli):
#   sip25519_keys/server.key  B2BUA realm server secret (0600, typed v1)
#   sip25519_keys/client.key  caller (alice) client secret (0600, typed v1)
#   sip25519_keys/trust.key   B2BUA client trust keyfile (0600)
#   sip25519_keys/pins.key    caller peer-pin keyfile for the B2BUA (0600)
#   b2bua.cfg                 [sip25519] 'local' realm over 127.0.0.1 and
#                             [::1] with EXACTLY ONE algorithm (<SCHEME>):
#                             one scheme per case, so the B2BUA challenges
#                             with that algorithm and the case exercises
#                             it (no multi-algorithm advertisement).
#
# Key families: X25519-* schemes use the x25519 key type (any 32 octets);
# R25519-SCHNORR-SHA256 uses the ristretto255 key type (canonical nonzero
# scalar; the CLI generates and validates it).  Everything is generated
# locally from the OS CSPRNG; no network access.  The MM's sippy tree
# (MM_ROOT) provides the sippy.Security.Sip25519 APIs.

set -e

SCHEME="${1:-}"
case "${SCHEME}" in
X25519-HKDF-SHA256|X25519-HMAC-SHA256)
  KEYTYPE="x25519"
  ;;
R25519-SCHNORR-SHA256)
  KEYTYPE="ristretto255"
  ;;
*)
  echo "unsupported SIP25519 scheme: ${SCHEME}" >&2
  exit 1
  ;;
esac

KEYDIR="sip25519_keys"
rm -rf "${KEYDIR}"
mkdir -p "${KEYDIR}"

# The B2BUA key management CLI (offline provisioning; typed v1 keyfiles).
sip25519_key() {
  PYTHONPATH="${MM_ROOT}${PYTHONPATH:+:${PYTHONPATH}}" \
    ${PYTHON_CMD} -c 'import sys; from sippy.Security.Sip25519 import cli; \
sys.exit(cli.main(sys.argv[1:]))' "$@"
}

sip25519_key generate --type "${KEYTYPE}" --out "${KEYDIR}/server.key"
sip25519_key generate --type "${KEYTYPE}" --out "${KEYDIR}/client.key"

SERVER_PUB="$(sip25519_key public --private "${KEYDIR}/server.key" --type "${KEYTYPE}")"
CLIENT_PUB="$(sip25519_key public --private "${KEYDIR}/client.key" --type "${KEYTYPE}")"

sip25519_key trust-entry --algo "${SCHEME}" --pubkey="${CLIENT_PUB}" --identity alice \
  > "${KEYDIR}/trust.key"
sip25519_key peer-pin --algo "${SCHEME}" --pubkey="${SERVER_PUB}" --peer 127.0.0.1 \
  > "${KEYDIR}/pins.key"
chmod 600 "${KEYDIR}/trust.key" "${KEYDIR}/pins.key"

{
  echo "[general]"
  # No RADIUS server is reachable in the loopback test: the local
  # realm never contacts RADIUS, keep a single helper worker.
  echo "max_radiusclients = 1"
  echo ""
  echo "[sip25519]"
  echo "mode = local"
  echo "realm = 127.0.0.1, [::1]"
  echo "algos = ${SCHEME}"
  echo "keyfile = $(cd "${KEYDIR}" && pwd)/trust.key"
  echo "serverkey = $(cd "${KEYDIR}" && pwd)/server.key"
} > b2bua.cfg

echo "SIP25519 scenario (${SCHEME}): ${KEYDIR}/{server,client,trust,pins}.key and b2bua.cfg written (realm: 127.0.0.1, [::1])"
