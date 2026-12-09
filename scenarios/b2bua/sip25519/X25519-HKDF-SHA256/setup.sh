#!/bin/sh
#
# SIP25519 scenario entry for scheme X25519-HKDF-SHA256: shared provisioning
# (../common.sh) with exactly this one scheme configured for the
# B2BUA local realm.
exec sh "$(dirname "$0")/../common.sh" "X25519-HKDF-SHA256"
