##
## SIP25519 scenario entry for scheme R25519-SCHNORR-SHA256: caller (UAC) side.
##
## Shared, scheme-parameterized implementation: ../common.py
## (challenge with this exact algorithm, authenticated retry with no
## classic Digest fallback, matching 2xx -- verified fail-closed per
## call leg through the transactions the UA observed).

import os
import importlib.util as _ilu

from lib.test_config import AUTH_CREDS as AUTH_CREDS_orig

SCHEME = 'R25519-SCHNORR-SHA256'

_here = os.path.dirname(os.path.abspath(__file__))
_spec = _ilu.spec_from_file_location(
    'voiptests_sip25519_common',
    os.path.join(_here, os.pardir, 'common.py'))
_common = _ilu.module_from_spec(_spec)
_spec.loader.exec_module(_common)

AUTH_CREDS = _common.make_auth_creds(AUTH_CREDS_orig, SCHEME)
VERIFY = _common.make_verify(SCHEME)
