#!/bin/sh
#
# SIP25519 scenario entry for scheme R25519-SCHNORR-SHA256: shared provisioning
# (../common.sh) with exactly this one scheme configured for the
# B2BUA local realm.
exec sh "$(dirname "$0")/../common.sh" "R25519-SCHNORR-SHA256"
