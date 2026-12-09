// Token verification without internet access.
//
// aws-jwt-verify downloads the user pool's JWKS from
// https://cognito-idp.<region>.amazonaws.com/<pool>/.well-known/jwks.json on
// the first verify(). In the private network profile there is no route to that
// URL, and the Cognito interface endpoint is documented for API operations
// only. The deployer publishes the JWKS to an SSM parameter instead
// (scripts/private-network-publish-jwks.sh), and the verifiers load it with
// cacheJwks() before they verify. A key that is not in the cache still makes
// aws-jwt-verify try the URL, which fails closed.

/**
 * Parse a published JWKS document. Returns null for an empty or placeholder
 * value (`{"keys":[]}`), which means the deployer has not published it yet.
 * @param {string | undefined | null} text
 * @returns {{ keys: object[] } | null}
 */
export function parsePublishedJwks(text) {
  if (!text) return null;
  let jwks;
  try {
    jwks = JSON.parse(text);
  } catch {
    throw new Error('Published JWKS is not valid JSON');
  }
  if (!jwks || !Array.isArray(jwks.keys)) throw new Error('Published JWKS has no keys array');
  if (jwks.keys.length === 0) return null;
  for (const key of jwks.keys) {
    if (!key?.kid || !key?.kty || !key?.n || !key?.e) {
      throw new Error('Published JWKS contains a key without kid, kty, n or e');
    }
  }
  return jwks;
}

/**
 * Preload a verifier from a published JWKS. Returns true when keys were
 * cached, false when nothing has been published yet.
 * @param {{ cacheJwks: (jwks: object) => void }} verifier
 * @param {string | undefined | null} text
 */
export function preloadVerifier(verifier, text) {
  const jwks = parsePublishedJwks(text);
  if (!jwks) return false;
  verifier.cacheJwks(jwks);
  return true;
}
