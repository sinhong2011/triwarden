import { describe, expect, it, vi } from 'vitest';
import { cardError, cardRequest } from './card-requests';
import type { Request } from './protocol';

vi.mock('wxt/browser', () => ({ browser: {} }));
const checkout = 'bc1f5444-55ce-44ef-a2bc-70da3d855116';
const page = 'https://shop.example:8443/pay?order=123#step';
const request: Request = { command: 'fillCard', checkout, query: 'opaque-id' };

describe('payment bridge', () => {
  it('uses only the actual sender origin, tab and approved request fields', () => {
    const forged = { ...request, url: 'https://somewhere-else.test', anySite: true, field: 'cvv', reveal: true, browser: 'other' };
    expect(cardRequest(forged, 8, 0, page)).toEqual({
      command: 'fillCard', url: 'https://shop.example:8443', query: request.query, checkout: '8:' + checkout,
    });
    expect(cardRequest(request, 9, 0, page)?.checkout).not.toBe(cardRequest(request, 8, 0, page)?.checkout);
  });

  it('never uses an iframe, an indeterminate frame, or an insecure origin', () => {
    for (const frame of [undefined, 1, 42]) expect(cardRequest(request, 10, frame, page)).toBeNull();
    for (const url of [undefined, '', 'http://shop.example', 'about:blank', 'data:text/plain,https://shop.example']) {
      expect(cardRequest(request, 10, 0, url)).toBeNull();
    }
  });

  it('limits clipboard requests to payment fields and requires a selection and checkout', () => {
    const copy = { ...request, command: 'copyCard' } as const;
    for (const field of ['number', 'expiry', 'cvv']) {
      expect(cardRequest({ ...copy, field }, 10, 0, page)).toMatchObject({ command: 'copyCard', field });
    }
    for (const field of ['password', 'totp', 'code', undefined]) {
      expect(cardRequest({ ...copy, field }, 10, 0, page)).toBeNull();
    }
    expect(cardRequest({ ...request, query: undefined }, 10, 0, page)).toBeNull();
    expect(cardRequest({ ...request, checkout: undefined }, 10, 0, page)).toBeNull();
    expect(cardRequest({ ...request, checkout: '9:' + checkout }, 10, 0, page)).toBeNull();
  });

  it('keeps context menus silent and explains old app versions', () => {
    expect(cardRequest({ command: 'cards', checkout, silent: true }, 9, 0, page)).toMatchObject({
      silent: true, foreground: false,
    });
    expect(cardError({ ok: false, error: 'Unsupported request.' })).toMatch(/Update Triwarden/);
  });
});
