##
## SIP25519 (RFC8760-style 401 challenge/retry) scenario -- shared,
## scheme-parameterized implementation.
##
## The B2BUA (MM branch SIP25519) runs a 'local' SIP25519
## realm per test case.  Each case configures EXACTLY ONE algorithm
## for the realm (scenarios/b2bua/sip25519/<scheme>/), so the B2BUA
## challenges with that one algorithm and the case actually exercises
## it (no multi-algorithm advertisement, no "preferred" selection).
##
## Supported schemes (one directory / matrix cell each):
##   X25519-HKDF-SHA256    (sippy.Security.Sip25519.x25519_algs)
##   X25519-HMAC-SHA256    (sippy.Security.Sip25519.x25519_hmac_algs)
##   R25519-SCHNORR-SHA256 (sippy.Security.Sip25519.ristretto_schnorr;
##                          requires eddsa with Ristretto255 Schnorr
##                          support -- the B2BUA SSUT image pins eddsa
##                          v1.0.0, which provides it)
##
## The B2BUA challenges the first INVITE with WWW-Authenticate
## (algorithm=<scheme>), verifies the authenticated retry locally and
## only then routes the call.  Alice answers the challenge with her
## SIP25519 client key, pinned to the B2BUA public key (server-pubkey
## trust check before any secret operation).
##
## Classic Digest credentials are deliberately absent (username=None
## disables the classic one-retry path), so the challenge is answered
## exclusively with SIP25519: there is no classic Digest fallback to
## MD5/SHA-256/SHA-512.
##
## Key material (sip25519_keys/, b2bua.cfg) is provisioned by the
## scenario's setup.sh (via the B2BUA's offline key management CLI)
## before the MM starts.
##
## Verification (VERIFY) fails closed, per call leg, and correlates
## the events through the transactions the UA actually observed:
##   - the caller UA carries the scenario adapter (no adapter = error),
##   - exactly one 401 challenge was observed on the leg, carrying the
##     case's scheme (not another sip25519 algorithm),
##   - exactly one authenticated SIP25519 retry was built as the
##     answer, on the next CSeq of the same Call-ID,
##   - a single matching 2xx was observed on that retry transaction
##     (the challenged CSeq must never complete),
##   - the retry Authorization carries exactly the case's algorithm
##     and a digest response, and no classic Digest algorithm.
##
## Explicit checks only: no `assert` statements, so `python -O`
## cannot optimize the scenario invariants away.
##
## Scope/limitation (B2BUA is not modified): the test runs SIP over
## UDP loopback.  With the UA's default (MyTransport-marker) transport
## the request line omits the default port while the UAC digest URI
## (str(rTarget)) carries it, so the B2BUA's local verification sees a
## different request URI and re-challenges.  _normalize_wire_uri()
## therefore forces an explicit 'udp' transport on the caller UA so
## both renderings agree.  This only affects the default-port UDP
## case; the B2BUA behavior is left untouched.

import os
import re

from sippy.Security.Sip25519 import trust
from sippy.Security.Sip25519 import x25519_algs
from sippy.Security.Sip25519 import x25519_hmac_algs
from sippy.Security.Sip25519 import config as sip25519_config
from sippy.Security.Sip25519 import keyfile
from sippy.Security.Sip25519.auth_flow import Sip25519UACAdapter
from sippy.Security.Sip25519.digest_ext import b64url_decode_canonical

SCHEMES = (x25519_algs.ALGORITHM,
           x25519_hmac_algs.ALGORITHM,
           sip25519_config.R25519_ALGO)
KEYDIR = 'sip25519_keys'
PEER = '127.0.0.1'
CLASSIC_ALGOS = ('MD5', 'MD5-Sess', 'MD5-Sess-IP', 'SHA-256',
                 'SHA-256-Sess', 'SHA-256-Sess-IP', 'SHA-512',
                 'SHA-512-Sess', 'SHA-512-Sess-IP')


class ScenarioVerificationError(Exception):
    """A SIP25519 scenario invariant was violated."""


def _check(cond, msg):
    if not cond:
        raise ScenarioVerificationError(msg)


def _registry_for(scheme):
    """The frozen strategy registry for the case's scheme.

    The R25519 strategy lives in the eddsa-Schnorr-dependent module and
    is imported only for R25519 cases (an X25519-* case must not pull
    it in on a runtime without that support)."""
    if scheme == x25519_algs.ALGORITHM:
        return x25519_algs.make_registry()
    if scheme == x25519_hmac_algs.ALGORITHM:
        return x25519_hmac_algs.make_hmac_registry()
    if scheme == sip25519_config.R25519_ALGO:
        from sippy.Security.Sip25519 import ristretto_schnorr
        return ristretto_schnorr.make_r25519_registry()
    raise ScenarioVerificationError('unsupported SIP25519 scheme %r' % scheme)


def _load_peer_pins(path):
    pins = trust.PeerPins()
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line == '' or line.startswith('#'):
                continue
            fields = dict(part.split('=', 1) for part in line.split())
            pins.add_pin(fields['peer'], b64url_decode_canonical(fields['pubkey']))
    return pins


class _RecordingAdapter(Sip25519UACAdapter):
    """Records every authenticated retry it builds and the responses
    the UA observed (see _observe_responses)."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.challenges = []
        self.observed_responses = []

    def build(self, challenge, method, request_uri, body_octets=b'',
              nc=None, client_challenge=None, server_response=None,
              qop_list=None):
        hdr = super().build(challenge, method, request_uri,
                            body_octets=body_octets, nc=nc,
                            client_challenge=client_challenge,
                            server_response=server_response,
                            qop_list=qop_list)
        self.challenges.append({
            'algorithm': str(challenge.algorithm),
            'realm': challenge.realm,
            'qop': challenge.qop,
            'method': method,
            'request_uri': request_uri,
            'header': str(hdr),
        })
        return hdr


def _new_adapter(scheme):
    secret, _key_type = keyfile.load_private_file(
        os.path.join(KEYDIR, 'client.key'), None,
        role='sip25519 scenario clientkey')
    _check(len(secret) == 32, 'client key must be 32 octets (got %d)' % len(secret))
    pins = _load_peer_pins(os.path.join(KEYDIR, 'pins.key'))
    return _RecordingAdapter(_registry_for(scheme), pins, secret, PEER)


def _normalize_wire_uri(ua):
    """Make the UA's request-URI rendering deterministic.

    With the default (MyTransport-marker) transport the RURI is
    rendered WITHOUT the default port on the wire (localStr with the
    local socket address), while the UAC sip25519 digest URI uses
    str(rTarget) which DOES carry the port.  The B2BUA verifies the
    digest against the exact wire request line, so the two renderings
    must agree.  An explicit 'udp' transport makes both renderings
    carry the port (loopback test runs over UDP; see module header for
    the scope/limitation)."""
    nh_address, transport = ua.rAddr0
    if transport != 'udp':
        ua.rAddr0 = (nh_address, 'udp')
        ua.rAddr = ua.rAddr0


def _observe_responses(ua, adapter):
    """Record the responses the UA actually receives (observed
    transactions), in arrival order: (status code, CSeq, Call-ID)."""
    orig = ua.recvResponse

    def observed(resp, *args, **kwargs):
        try:
            code = int(resp.getSCode()[0])
            cseq = resp.getHFBody('cseq').getCSeqNum()
            callid = str(resp.getHFBody('call-id'))
        except Exception:
            code, cseq, callid = None, None, None
        adapter.observed_responses.append((code, cseq, callid))
        return orig(resp, *args, **kwargs)

    ua.recvResponse = observed


def make_auth_creds(AUTH_CREDS_orig, scheme):
    """The scenario caller (UAC) creds class for one scheme case."""
    _check(scheme in SCHEMES, 'unknown SIP25519 scheme %r' % scheme)

    class AUTH_CREDS(AUTH_CREDS_orig):
        # username=None disables the classic Digest retry path; the UA
        # answers 401/407 exclusively through the sip25519 adapter.
        enalgs = (None,)

        def __init__(self):
            AUTH_CREDS_orig.__init__(self, None, None)
            self.sip25519_adapter = None

        def sip25519_uac(self, ua):
            if self.sip25519_adapter is None:
                _normalize_wire_uri(ua)
                self.sip25519_adapter = _new_adapter(scheme)
                _observe_responses(ua, self.sip25519_adapter)
            return self.sip25519_adapter

    return AUTH_CREDS


def make_verify(scheme):
    """The scenario VERIFY hook for one scheme case."""
    _check(scheme in SCHEMES, 'unknown SIP25519 scheme %r' % scheme)

    def VERIFY(test, ua):
        tccfg = test.tccfg
        creds = tccfg.uac_creds if tccfg != None else None
        if creds == None or getattr(creds, 'sip25519_uac', None) == None:
            # This test case is not part of the SIP25519 scenario.
            return
        adapter = getattr(creds, 'sip25519_adapter', None)
        if adapter == None:
            # Not the caller leg of the scenario: the callee UA never
            # gets the adapter (the callee's creds instance never ran
            # the factory).  Nothing to verify here.
            return
        # Fail closed: the caller leg's UA must actually carry the
        # scenario adapter.  build_ua attaches it before any traffic;
        # if the MM UA lacks setSip25519() build_ua already raises, so
        # reaching here without the adapter means the hook did not run.
        if getattr(ua, 'sip25519_uac', None) is not adapter:
            raise ScenarioVerificationError(
                'caller UA does not carry the scenario sip25519 adapter '
                '(missing MM UA support or the build_ua hook did not run)')

        resps = adapter.observed_responses
        codes = [r[0] for r in resps]

        # 1. Exactly one observed 401 challenge on the leg.
        _check(codes.count(401) == 1,
               'expected exactly one observed 401 challenge on the leg, '
               'observed %r' % (resps,))
        ch_idx = codes.index(401)
        ch_code, ch_cseq, ch_callid = resps[ch_idx]
        _check(ch_callid == str(ua.cId),
               '401 Call-ID %r does not match the leg Call-ID %r' % (
                   ch_callid, str(ua.cId)))

        # 2. Exactly one authenticated SIP25519 retry per leg.
        _check(len(adapter.challenges) == 1,
               'expected exactly one authenticated SIP25519 retry, got %d'
               % len(adapter.challenges))
        retry = adapter.challenges[0]
        _check(retry['method'] == 'INVITE',
               'unexpected retry method %r' % (retry['method'],))

        # 3. Successful response: a single 2xx observed on the retry
        #    transaction -- the CSeq after the challenged one, same
        #    Call-ID -- arriving after the 401.
        retry_cseq = ch_cseq + 1
        matching = [i for i, r in enumerate(resps)
                    if r[0] != None and 200 <= r[0] < 300
                    and r[1] == retry_cseq and r[2] == ch_callid]
        _check(len(matching) == 1,
               'no single 2xx observed on the retry transaction (cseq %d, '
               'call-id %r); observed %r' % (retry_cseq, ch_callid, resps))
        _check(matching[0] > ch_idx,
               'retry 2xx observed before the 401? observed %r' % (resps,))
        # ...and the challenged (unauthenticated) transaction must never
        # have completed.
        orig_completed = [i for i, r in enumerate(resps)
                          if r[0] != None and 200 <= r[0] < 300
                          and r[1] == ch_cseq and r[2] == ch_callid]
        _check(not orig_completed,
               'the challenged transaction completed without '
               'authentication? observed %r' % (resps,))
        _check(test.connect_done,
               'call did not complete end to end: %s' % test.failed_msg())

        # 4. The case's scheme was actually exercised: the challenge
        #    carried exactly the configured algorithm (the realm runs
        #    one algorithm, so there is no "preferred" selection) and
        #    the authenticated retry answers with the same algorithm
        #    and a digest response -- never a classic Digest one,
        #    never another sip25519 algorithm.
        _check(retry['algorithm'] == scheme,
               'challenge algorithm %r != the case scheme %r' % (
                   retry['algorithm'], scheme))
        hdr = retry['header']
        algos_found = re.findall(r'algorithm=([A-Za-z0-9-]+)', hdr)
        _check(algos_found == [scheme],
               'retry Authorization must carry exactly algorithm=%s, '
               'found %r in: %s' % (scheme, algos_found, hdr))
        _check('response=' in hdr,
               'no digest response in the authenticated retry: %s' % hdr)
        for classic in CLASSIC_ALGOS:
            _check(classic not in algos_found,
                   'classic Digest fallback detected: %s' % hdr)

    return VERIFY
