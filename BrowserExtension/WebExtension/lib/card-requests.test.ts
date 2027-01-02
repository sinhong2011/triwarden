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

  it('binds fill, receipt and CVV to the same validated extra origins', () => {
    const cardOrigins = ['https://pay.example:9443', 'https://pay.example:9443'];
    for (const command of ['fillCard', 'cardUsed', 'fillCardCode', 'copyCard'] as const) {
      const scoped = { ...request, command, field: 'cvv', cardOrigins };
      expect(cardRequest(scoped, 9, 0, page)).toMatchObject({ cardOrigins: [cardOrigins[0]] });
      for (const invalid of ['http://pay.example', 'https://shop.example:8443', 'https://pay.example/x', 'https://user@pay.example', '']) {
        expect(cardRequest({ ...scoped, cardOrigins: [invalid] }, 9, 0, page)).toBeNull();
      }
    }
  });

  it('does not report the last used card from a private window', () => {
    expect(cardRequest({ ...request, command: 'cardUsed' }, 9, 0, page, true)).toBeNull();
    expect(cardRequest(request, 9, 0, page, true)).toMatchObject({ command: 'fillCard' });
  });

  it('keeps context menus silent and explains old app versions', () => {
    expect(cardRequest({ command: 'cards', checkout, silent: true }, 9, 0, page)).toMatchObject({
      silent: true, foreground: false,
    });
    expect(cardError({ ok: false, error: 'Unsupported request.' })).toMatch(/Update Triwarden/);
  });
});
