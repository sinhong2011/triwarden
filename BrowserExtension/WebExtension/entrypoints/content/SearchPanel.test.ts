// @vitest-environment jsdom
import { createComponent, render } from 'solid-js/web';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { Reply, Request } from '../../lib/protocol';

vi.mock('wxt/browser', () => ({
  browser: { runtime: { onMessage: { addListener: vi.fn(), removeListener: vi.fn() } } },
}));
let canSearch = true;
let searchReply: Reply;
const send = vi.fn(async (r: Request): Promise<Reply> => {
  if (r.command === 'match') return { ok: true, rows: [], canSearch };
  if (r.command === 'search') return searchReply;
  if (r.command === 'fill') return { ok: true, username: 'ann', password: 'pw' };
  return { ok: true };
});
vi.mock('../../lib/send', () => ({ send }));
const { default: Overlay } = await import('./Overlay');
HTMLElement.prototype.getBoundingClientRect = () => new DOMRect(0, 300, 300, 40);
Element.prototype.scrollIntoView = () => {};

const wait = (ms = 0) => new Promise((r) => setTimeout(r, ms));
let host: HTMLElement;
let dispose: () => void;
const $ = <T extends HTMLElement>(css: string) => host.querySelector<T>(css);
const sent = (command: string) => send.mock.calls.map(([r]) => r).filter((r) => r.command === command);

beforeEach(async () => {
  send.mockClear();
  canSearch = true;
  searchReply = { ok: true, rows: [{ id: '1', name: 'Shop', detail: 'ann' }, { id: '2', name: 'Shopping', detail: 'bob' }] };
  document.body.innerHTML = '<form><input name=user><input type=password name=pass><button type=submit>Log in</button></form>';
  host = document.createElement('div');
  document.body.append(host);
  dispose = render(() => createComponent(Overlay, {}), host);
  await wait();
});
afterEach(() => {
  dispose();
  vi.useRealTimers();
});

function type(field: HTMLInputElement, text: string) {
  field.value = text;
  field.dispatchEvent(new InputEvent('input', { bubbles: true }));
}

async function search(text: string) {
  $('.key')!.click();
  await wait();
  const field = $<HTMLInputElement>('.search-field')!;
  type(field, text);
  await wait(220);
  return field;
}
const press = (el: HTMLElement, key: string, init = {}) =>
  el.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true, ...init }));

it('searches when the site has no login, asks, then fills and remembers the site', async () => {
  const field = await search(' shop ');
  expect(sent('search')).toEqual([{ command: 'search', query: 'shop', codes: false }]);
  press(field, 'ArrowDown');
  press(field, 'Enter');
  expect($('.search-question')!.textContent).toContain('Shopping');
  expect(sent('fill')).toEqual([]);
  $('.save-go')!.click();
  await wait();
  expect(sent('fill')).toMatchObject([{ query: '2', anySite: true, remember: true }]);
  expect(sent('remember')).toEqual([{ command: 'remember', query: '2' }]);
  expect(document.querySelector<HTMLInputElement>('[name=pass]')!.value).toBe('pw');
});

it('fills once without remembering', async () => {
  await search('shop');
  $('.row')!.click();
  $('.save-later')!.click();
  await wait();
  expect(sent('fill')).toMatchObject([{ query: '1', anySite: true, remember: false }]);
  expect(sent('remember')).toEqual([]);
});

it('drops displayed rows and keyboard selection immediately, including during the debounce', async () => {
  const field = await search('shop');
  press(field, 'ArrowDown');
  const old = $('.row')!;
  expect(field.getAttribute('aria-activedescendant')).toBe('search-1');
  vi.useFakeTimers();
  searchReply = { ok: true, rows: [{ id: 'new', name: 'Other' }] };
  type(field, 'other');
  expect($('.row')).toBeNull();
  expect(field.hasAttribute('aria-activedescendant')).toBe(false);
  expect(field.getAttribute('aria-expanded')).toBe('false');
  press(field, 'Enter');
  old.click();
  expect($('.search-question')).toBeNull();
  expect(sent('fill')).toEqual([]);
  await vi.advanceTimersByTimeAsync(180);
  expect(field.getAttribute('aria-activedescendant')).toBe('search-0');
  press(field, 'Enter');
  expect($('.search-question')!.textContent).toContain('Other');
});

it.each([true, false])('only allows Return on the latest reply (old query answers first: %s)', async (oldFirst) => {
  const field = await search('shop');
  vi.useFakeTimers();
  let a!: (reply: Reply) => void;
  let b!: (reply: Reply) => void;
  send.mockImplementationOnce(() => new Promise((done) => { a = done; }))
      .mockImplementationOnce(() => new Promise((done) => { b = done; }));
  type(field, 'alpha');
  await vi.advanceTimersByTimeAsync(180);
  type(field, 'beta');
  await vi.advanceTimersByTimeAsync(180);
  const alpha = { ok: true, rows: [{ id: 'a', name: 'Alpha' }] };
  const beta = { ok: true, rows: [{ id: 'b', name: 'Beta' }] };
  if (oldFirst) a(alpha);
  await vi.advanceTimersByTimeAsync(0);
  press(field, 'Enter');
  expect($('.row')).toBeNull();
  expect($('.search-question')).toBeNull();
  b(beta);
  await vi.advanceTimersByTimeAsync(0);
  if (!oldFirst) a(alpha);
  await vi.advanceTimersByTimeAsync(0);
  press(field, 'Enter');
  expect($('.search-question')!.textContent).toContain('Beta');
  $('.save-later')!.click();
  expect(sent('fill')).toMatchObject([{ query: 'b' }]);
});

it('clearing the field invalidates an outstanding error', async () => {
  const field = await search('shop');
  vi.useFakeTimers();
  let answer!: (reply: Reply) => void;
  send.mockImplementationOnce(() => new Promise((done) => { answer = done; }));
  type(field, 'old');
  await vi.advanceTimersByTimeAsync(180);
  type(field, '   ');
  answer({ ok: false, code: 'vault_locked' });
  await vi.advanceTimersByTimeAsync(200);
  press(field, 'Enter');
  expect($('.search-field')).toBe(field);
  expect($('.row')).toBeNull();
  expect($('.search-question')).toBeNull();
  expect(sent('search').map((r) => r.query)).toEqual(['shop', 'old']);
});

it('only offers a password when a passkey search result can fill one', async () => {
  searchReply = { ok: true, rows: [
    { id: 'one', name: 'Shop', passkey: true, hasPassword: false },
    { id: 'legacy', name: 'Shop', passkey: true },
    { id: 'both', name: 'Shop', passkey: true, hasPassword: true },
  ] };
  const field = await search('shop');
  expect(host.querySelectorAll('.row')).toHaveLength(1);
  expect($('.row')!.textContent).toContain('Fill password');
  press(field, 'Enter');
  $('.save-later')!.click();
  await wait();
  expect(sent('fill')).toMatchObject([{ query: 'both', anySite: true, remember: false }]);
  expect(sent('remember')).toEqual([]);
});

it('goes back to the results', async () => {
  await search('shop');
  $('.row')!.click();
  $('.search-back')!.click();
  expect(host.querySelectorAll('.row')).toHaveLength(2);
  expect($<HTMLInputElement>('.search-field')!.value).toBe('shop');
});

it('leaves Enter to the input method, and typing away from the page', async () => {
  const heard = vi.fn();
  document.addEventListener('keydown', heard);
  const field = await search('shop');
  press(field, 'Enter', { isComposing: true });
  expect($('.search-question')).toBeNull();
  press(field, 's');
  document.removeEventListener('keydown', heard);
  expect(heard).not.toHaveBeenCalled();
});

it('says why when the vault locked meanwhile', async () => {
  searchReply = { ok: false, error: 'locked', code: 'vault_locked' };
  await search('shop');
  expect($('.note-action')).not.toBeNull();
});

it('only says so when the app is too old to search', async () => {
  canSearch = false;
  $('.key')!.click();
  await wait();
  expect($('.search-field')).toBeNull();
  expect($('.note')!.textContent).toBe('No logins for this site.');
});
