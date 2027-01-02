// @vitest-environment jsdom
// @vitest-environment-options { "url": "https://shop.example/checkout" }
import { createComponent, render } from 'solid-js/web';
import { webcrypto } from 'node:crypto';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { CardMenu, CardPick } from '../../lib/card-requests';
import type { Reply, Request } from '../../lib/protocol';

type Listener = (msg: unknown, sender: unknown, respond: (reply: CardMenu) => void) => boolean;
const addListener = vi.fn<(listener: Listener) => void>();
vi.mock('wxt/browser', () => ({
  browser: { runtime: { onMessage: { addListener, removeListener: vi.fn() }, sendMessage: vi.fn(async () => {}) } },
}));

const cards = ['a', 'b'].map((id) => ({ id, brand: 'Visa', last4: '1111', hasCode: true, hasExpiry: true, expired: false }));
const card = { number: '4111111111111111', expMonth: '8', expYear: '2031' };
const approve = vi.fn(async (): Promise<Reply> => ({ ok: true, card }));
const send = vi.fn(async ({ command }: Request): Promise<Reply> => {
  if (command === 'cards') return { ok: true, cards };
  if (command === 'fillCard') return approve();
  if (command === 'copyCard' || command === 'cardUsed') return { ok: true };
  throw new Error('Unexpected command ' + command);
});
vi.mock('../../lib/send', () => ({ send }));
const { default: CardOverlay } = await import('./CardOverlay');

HTMLElement.prototype.getBoundingClientRect = () => new DOMRect(0, 200, 300, 40);
const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
const input = (role: string) => document.querySelector<HTMLInputElement>('[autocomplete=cc-' + role + ']')!;
let host: HTMLElement;
let dispose: () => void;
let receive: Listener;
beforeEach(async () => {
  vi.stubGlobal('crypto', webcrypto);
  vi.clearAllMocks();
  document.body.innerHTML = `<form><input autocomplete=cc-number><input autocomplete=cc-exp>
    <input autocomplete=cc-csc value=987><button>Pay</button></form>`;
  host = document.createElement('div');
  document.body.append(host);
  dispose = render(() => createComponent(CardOverlay, {}), host);
  await tick();
  receive = addListener.mock.calls[0]![0];
});
afterEach(() => {
  vi.unstubAllGlobals();
  dispose();
  document.body.innerHTML = '';
});

async function menuPage() {
  const menu = await new Promise<CardMenu>((resolve) => {
    expect(receive({ ask: 'cardMenu' }, {}, resolve)).toBe(true);
  });
  expect(menu.cards).toEqual(cards);
  return menu.page;
}
async function pick(page: string, action: CardPick['action'], id = 'a') {
  receive({ trigger: 'card', page, action, id } satisfies CardPick, {}, () => {});
  await tick();
}
const actions = () => send.mock.calls.map(([r]) => r).filter((r) => r.command !== 'cards' && r.command !== 'cardUsed');

it('fills only the card, then shares approval with one explicit security code copy', async () => {
  input('number').focus();
  host.querySelector<HTMLButtonElement>('.key')!.click(); // Scripted clicks are untrusted.
  expect(send).not.toHaveBeenCalled();
  const page = await menuPage();
  expect(send).toHaveBeenCalledWith({ command: 'cards', silent: true, checkout: page });
  expect(input('number').value).toBe('');
  const submit = vi.fn((event: Event) => event.preventDefault());
  document.querySelector('form')!.addEventListener('submit', submit);
  await pick(page, 'fill');
  expect(input('number').value).toBe(card.number);
  expect(input('exp').value).toBe('08/31');
  expect(input('csc').value).toBe('987');
  expect(submit).not.toHaveBeenCalled();
  expect(host.textContent).toContain('Visa •••• 1111');
  expect(host.textContent).not.toContain(card.number);
  const dialog = host.querySelector<HTMLElement>('[role=dialog]')!;
  expect(document.activeElement).toBe(dialog);
  dialog.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowDown', bubbles: true }));
  expect(document.activeElement).toBe(dialog.querySelector('button.row'));
  for (const button of host.querySelectorAll<HTMLButtonElement>('button.row')) button.click();
  expect(actions()).toEqual([{ command: 'fillCard', query: 'a', checkout: expect.any(String) }]);
  const checkout = actions()[0]!.checkout;
  expect(send).toHaveBeenCalledWith({ command: 'cardUsed', checkout, query: 'a' });
  await pick(page, 'cvv');
  await vi.waitFor(() => expect(actions()).toHaveLength(2));
  expect(actions()[1]).toEqual({ command: 'copyCard', query: 'a', field: 'cvv', checkout });
  expect(input('csc').value).toBe('987');
  await pick(page, 'cvv');
  expect(actions()[2]!.checkout).not.toBe(checkout);
});

it('does not reuse approval for another card, even with identical last digits', async () => {
  const page = await menuPage();
  await pick(page, 'fill');
  await pick(page, 'cvv', 'b');
  expect(actions()[1]!.query).toBe('b');
  expect(actions()[1]!.checkout).not.toBe(actions()[0]!.checkout);
});

it('requires fresh approval if the card number was edited', async () => {
  const page = await menuPage();
  await pick(page, 'fill');
  input('number').value = '4000000000001111';
  input('number').dispatchEvent(new Event('input', { bubbles: true }));
  await pick(page, 'cvv');
  expect(actions()[1]!.checkout).not.toBe(actions()[0]!.checkout);
});

it('does not reuse approval when a script silently substitutes a different number with the same suffix', async () => {
  const page = await menuPage();
  await pick(page, 'fill');
  input('number').value = '4000000000001111';
  await pick(page, 'cvv');
  await vi.waitFor(() => expect(actions()).toHaveLength(2));
  expect(actions()[1]!.checkout).not.toBe(actions()[0]!.checkout);
});

it('rejects a stale menu after navigation', async () => {
  const page = await menuPage();
  window.dispatchEvent(new PopStateEvent('popstate'));
  expect(await menuPage()).not.toBe(page);
  send.mockClear();
  await pick(page, 'fill');
  expect(send).not.toHaveBeenCalled();
});

it('requires an app that can name the payment provider before requesting a cross-origin fill', async () => {
  document.body.querySelector('form')!.innerHTML =
    '<iframe src="https://pay.example/number"></iframe>';
  receive({ cardSource: { key: 'document', index: 0, frameId: 8, origin: 'https://pay.example', roles: ['number'] } },
    {}, () => {});
  const page = await menuPage();
  receive({ trigger: 'card', page, action: 'fill', id: 'a', frame: 8 }, {}, () => {});
  await tick();
  expect(host.textContent).toContain('Update Triwarden');
  expect(actions()).toEqual([]);
});

it('leaves the payment form untouched after cancellation', async () => {
  approve.mockResolvedValueOnce({ ok: false, code: 'card_denied' });
  await pick(await menuPage(), 'fill');
  expect(host.textContent).toContain('Request canceled.');
  expect(send).not.toHaveBeenCalledWith(expect.objectContaining({ command: 'cardUsed' }));
  expect(input('number').value).toBe('');
  expect(input('exp').value).toBe('');
  expect(input('csc').value).toBe('987');
});

it('ignores a late approval after the number field is replaced', async () => {
  const approval = Promise.withResolvers<Reply>();
  approve.mockReturnValueOnce(approval.promise);
  await pick(await menuPage(), 'fill');
  expect(approve).toHaveBeenCalledOnce();
  const original = input('number');
  original.replaceWith(original.cloneNode());
  approval.resolve({ ok: true, card });
  await tick();
  expect(original.value).toBe('');
  expect(send).not.toHaveBeenCalledWith(expect.objectContaining({ command: 'cardUsed' }));
  expect(input('number').value).toBe('');
  expect(input('exp').value).toBe('');
  expect(input('csc').value).toBe('987');
});
