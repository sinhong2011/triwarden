import { afterAll, beforeAll, expect, it, vi } from 'vitest';
import type { CardMenu } from './card-requests';
import type { Row } from './protocol';

type Entry = { id: string; title: string; enabled?: boolean };
const create = vi.fn<(entry: Entry) => void>();
let installed: () => void;
let checkout: CardMenu | undefined;
const sendNativeMessage = vi.fn();
const event = { addListener: vi.fn() };
vi.mock('wxt/browser', () => ({
  browser: {
    runtime: { sendNativeMessage, onInstalled: { addListener: (callback: () => void) => { installed = callback; } }, onStartup: event, onMessage: event },
    contextMenus: { create, removeAll: vi.fn(), onClicked: event },
    commands: { onCommand: event },
    tabs: {
      query: async () => [{ id: 1 }],
      sendMessage: async (_tab: number, message: { ask: string }) => message.ask === 'cardMenu' ? checkout : 'https://example.org/',
      onRemoved: event, onActivated: event, onUpdated: event,
    },
  },
}));

beforeAll(async () => {
  vi.useFakeTimers();
  let initialize!: () => void;
  vi.stubGlobal('defineBackground', (start: () => void) => { initialize = start; });
  await import('../entrypoints/background');
  initialize();
});

afterAll(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

async function menu(rows: Row[], cards?: CardMenu) {
  checkout = cards;
  create.mockClear();
  sendNativeMessage.mockResolvedValueOnce({ ok: true, rows });
  installed();
  await vi.advanceTimersByTimeAsync(250);
  return create.mock.calls.map(([entry]) => entry);
}

it('keeps passwordless passkeys out of password actions but allows copying a username or code', async () => {
  const items = await menu([
    { id: 'one', name: 'One', passkey: true, hasPassword: false, detail: 'lee', totpPeriod: 30 },
    { id: 'old', name: 'Old', passkey: true },
    { id: 'both', name: 'Both', passkey: true, hasPassword: true },
    { id: 'normal', name: 'Normal' },
  ]);
  expect(sendNativeMessage).toHaveBeenCalledWith(expect.any(String), {
    command: 'match', url: 'https://example.org/', silent: true, includePasskeys: true, includeCodeOnly: true,
  });
  expect(items.find((item) => item.id === 'fill')?.title).toBe('Fill password');
  expect(items.map((item) => item.id).filter((id) => id.startsWith('fill:') || id.startsWith('password:')))
    .toEqual(['fill:both', 'fill:normal', 'password:both', 'password:normal']);
  expect(items.map((item) => item.id)).toEqual(expect.arrayContaining(['totp:one', 'username:one']));
});

it('lets a code-only row copy its code without a password action or a digit reveal', async () => {
  const items = await menu([{ id: 'code', name: 'Only code', totpPeriod: 30, hasPassword: false }]);
  expect(items.map((item) => item.id)).toEqual(['root', 'totp', 'totp:code']);
  const request = sendNativeMessage.mock.calls.at(-1)![1];
  expect(request).toMatchObject({ includeCodeOnly: true, silent: true });
  expect(request.reveal).toBeUndefined();
  expect(request.codes).toBeUndefined();
});

it('only explains how to pick a passkey when the site has nothing to fill or copy', async () => {
  const items = await menu([{ id: 'one', name: 'One', passkey: true, hasPassword: false }]);
  expect(items.map((item) => item.id)).toEqual(['root', 'root:none']);
  expect(items[1]).toMatchObject({ enabled: false, title: expect.stringContaining('macOS AutoFill') });
});

it('keeps checkout actions available alongside a passkey without adding a password action', async () => {
  const items = await menu([{ id: 'key', name: 'Work', passkey: true, hasPassword: false }], {
    page: 'checkout',
    cards: [{ id: 'one', brand: 'Visa', last4: '0001', expired: false, hasCode: true, hasExpiry: false }],
  });
  const ids = items.map((item) => item.id);
  expect(ids).toContain('card:checkout:fill:one');
  expect(ids).toContain('card:checkout:cvv:one');
  expect(ids).not.toContain('card:checkout:expiry:one');
  expect(ids).not.toContain('fill');
  expect(ids).not.toContain('password');
  expect(items.find((item) => item.id === 'root:none')?.title).toContain('macOS AutoFill');
});
