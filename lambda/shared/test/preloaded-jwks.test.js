import { describe, it, expect, vi } from 'vitest';
import { parsePublishedJwks, preloadVerifier } from '../preloaded-jwks.js';

const KEY = { kid: 'k1', kty: 'RSA', alg: 'RS256', use: 'sig', n: 'abc', e: 'AQAB' };

describe('parsePublishedJwks', () => {
  it('treats a missing value or the empty placeholder as not published', () => {
    expect(parsePublishedJwks(undefined)).toBeNull();
    expect(parsePublishedJwks('')).toBeNull();
    expect(parsePublishedJwks('{"keys":[]}')).toBeNull();
  });

  it('returns a published JWKS', () => {
    expect(parsePublishedJwks(JSON.stringify({ keys: [KEY] }))).toEqual({ keys: [KEY] });
  });

  it('rejects malformed values instead of trusting them', () => {
    expect(() => parsePublishedJwks('not json')).toThrow('not valid JSON');
    expect(() => parsePublishedJwks('{}')).toThrow('no keys array');
    expect(() => parsePublishedJwks(JSON.stringify({ keys: [{ kid: 'k1' }] }))).toThrow(
      'without kid, kty, n or e',
    );
  });
});

describe('preloadVerifier', () => {
  it('caches a published JWKS in the verifier', () => {
    const verifier = { cacheJwks: vi.fn() };
    expect(preloadVerifier(verifier, JSON.stringify({ keys: [KEY] }))).toBe(true);
    expect(verifier.cacheJwks).toHaveBeenCalledWith({ keys: [KEY] });
  });

  it('leaves the verifier alone when nothing is published', () => {
    const verifier = { cacheJwks: vi.fn() };
    expect(preloadVerifier(verifier, '{"keys":[]}')).toBe(false);
    expect(verifier.cacheJwks).not.toHaveBeenCalled();
  });
});
