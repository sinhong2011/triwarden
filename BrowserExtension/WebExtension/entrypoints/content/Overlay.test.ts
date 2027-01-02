// @vitest-environment jsdom
import { createComponent, render } from 'solid-js/web';
import { expect, it, onTestFinished, vi } from 'vitest';
import type { Reply, Request, Row } from '../../lib/protocol';

vi.mock('wxt/browser', () => ({
  browser: { runtime: { onMessage: { addListener: vi.fn(), removeListener: vi.fn() } } },
}));
const send = vi.fn(async ({ command }: Request): Promise<Reply> => {
  if (command === 'match') return { ok: true, rows: [{ id: '1', name: 'Shop', totpPeriod: 30 }] };
  if (command === 'fill') return { ok: true, username: 'ann', password: 'pw', totp: '123456' };
  return { ok: true };
});
vi.mock('../../lib/send', () => ({ send }));
const { default: Overlay } = await import('./Overlay');
const { browser } = await import('wxt/browser');
HTMLElement.prototype.getBoundingClientRect = () => new DOMRect(0, 200, 300, 40);
Element.prototype.scrollIntoView = () => {};
const tick = () => new Promise((r) => setTimeout(r, 0));

const mount = async (html: string) => {
  send.mockReset();
  document.body.innerHTML = html;
  const host = document.createElement('div');
  document.body.append(host);
  const dispose = render(() => createComponent(Overlay, {}), host);
  await tick();
  return { host, dispose };
};

const keys = async (html: string) => {
  const { host, dispose } = await mount(html);
  const count = host.querySelectorAll('.key').length;
  dispose();
  return count;
};

it('leaves sign-up fields to the generate overlay and still offers vault fill on a login', async () => {
  expect(await keys(`<form><input name=user><input type=password name=pass><button type=submit>Sign up</button></form>`)).toBe(0);
  expect(await keys(`<form><input name=user><input type=password name=pass><button type=submit>Log in</button></form>`)).toBe(2);
});

it('offers no login fill on a card number and masked security code', async () => {
  expect(await keys(`<form><input type=tel autocomplete=cc-number>
    <input type=password autocomplete=cc-csc aria-label="Security code"></form>`)).toBe(0);
});

it.each([false, true])('keeps a login code out of the card security field (OTP field present: %s)', async (hasOtp) => {
  const { host, dispose } = await mount(`
    <form><input type=tel autocomplete=cc-number>
      <input type=tel autocomplete=cc-csc aria-label="Security code" value="123"></form>
    <form><input id=other aria-label="Security code" value="456"></form>
    <form><input name=user><input type=password name=pass>
      ${hasOtp ? '<input autocomplete=one-time-code>' : ''}<button type=submit>Log in</button></form>`);
  try {
    host.querySelector<HTMLButtonElement>('.key')!.click();
    await tick();
    host.querySelector<HTMLElement>('.row')!.click();
    await tick();
    const value = (selector: string) => document.querySelector<HTMLInputElement>(selector)!.value;
    expect(value('[name=user]')).toBe('ann');
    expect(value('[name=pass]')).toBe('pw');
    expect(value('[autocomplete=cc-csc]')).toBe('123');
    expect(value('#other')).toBe('456');
    if (hasOtp) expect(value('[autocomplete=one-time-code]')).toBe('123456');
    expect(send).toHaveBeenCalledWith(expect.objectContaining({ command: 'fill', copyTotp: !hasOtp }));
  } finally {
    dispose();
  }
});

const password: Row = { id: 'password', name: 'Personal', detail: 'alex' };
const dual: Row = { id: 'dual', name: 'Work', detail: 'lee', passkey: true, hasPassword: true };
const passkey: Row = { id: 'passkey', name: 'Passkey only', detail: 'sam', passkey: true, hasPassword: false };
const codeOnly: Row = { id: 'code', name: 'Code only', detail: 'kim', hasPassword: false, totpPeriod: 30 };
const press = (key: string) => document.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true }));
const fills = () => send.mock.calls.map(([r]) => r).filter((r) => r.command === 'fill');

async function mountRows(rows: Row[], otp = false) {
  send.mockClear().mockImplementation(async (request) =>
    request.command === 'match' ? { ok: true, rows, canSearch: true }
      : { ok: true, username: 'lee', password: 'sample', totp: '123456' });
  document.body.innerHTML = otp ? '<input autocomplete="one-time-code">' :
    '<form><input name=user><input type=password name=pass><button type=submit>Log in</button></form>';
  const host = document.createElement('div');
  document.body.append(host);
  const dispose = render(() => createComponent(Overlay, {}), host);
  onTestFinished(dispose);
  await tick();
  const target = document.querySelector<HTMLInputElement>(otp ? 'input' : '[name=pass]')!;
  target.focus();
  const listener = vi.mocked(browser.runtime.onMessage.addListener).mock.calls.at(-1)![0];
  return {
    host, target,
    click: async () => { host.querySelector<HTMLButtonElement>('.key')!.click(); await tick(); },
    trigger: async (row?: string) => { listener({ trigger: 'fill', row }, {}, vi.fn()); await tick(); },
  };
}

it('keeps the app’s ranking, identifies password actions and skips passkey-only logins on arrow keys', async () => {
  const { host, target, click } = await mountRows([password, passkey, dual]);
  await click();
  expect(send).toHaveBeenCalledWith(expect.objectContaining({ command: 'match', includePasskeys: true }));
  const rows = [...host.querySelectorAll('[role=menuitem]')];
  expect(rows.map((row) => row.querySelector('.name')!.textContent)).toEqual(['Personal', 'Work']);
  expect(rows.every((row) => row.textContent?.includes('Fill password'))).toBe(true);
  expect(host.querySelector('.passkey-hint')!.textContent).toContain('macOS AutoFill');
  press('ArrowDown');
  press('Enter');
  await tick();
  expect(fills()).toEqual([{ command: 'fill', query: 'dual', copyTotp: true }]);
  expect(target.value).toBe('sample');
});

it.each([false, undefined])('guides a passkey to macOS without a password action (hasPassword %s)', async (hasPassword) => {
  const { host, target, trigger, click } = await mountRows([{ ...passkey, hasPassword }]);
  await click();
  expect(host.querySelector('.row')).toBeNull();
  expect(host.querySelector('.note')!.textContent).toContain('macOS AutoFill');
  expect(document.activeElement).toBe(target);
  press('Enter');
  await trigger();
  expect(host.querySelector('.note')!.textContent).toContain('macOS AutoFill');
  expect(fills()).toEqual([]);
  expect(target.value).toBe('');
  const search = host.querySelector<HTMLButtonElement>('.search-all')!;
  expect(search.textContent).toContain('Search all your logins');
  search.click();
  expect(document.activeElement).toBe(host.querySelector('.search-field'));
  press('Escape');
  expect(document.activeElement).toBe(target);
  expect(fills()).toEqual([]);
});

it('does not silently pick a password when the shortcut finds a passkey and a password', async () => {
  const { host, trigger } = await mountRows([dual]);
  await trigger();
  expect(fills()).toEqual([]);
  expect(host.querySelector('.row')!.textContent).toContain('Fill password');
  host.querySelector<HTMLElement>('.row')!.click();
  await tick();
  expect(fills()).toMatchObject([{ query: 'dual' }]);
});

it('still fills one ordinary login directly for an older app', async () => {
  const { trigger } = await mountRows([password]);
  await trigger();
  expect(fills()).toMatchObject([{ query: 'password' }]);
});

it('can fill a one-time code from a passkey login without offering a password', async () => {
  const { host, trigger, target } = await mountRows([{ ...passkey, totpPeriod: 30 }], true);
  await trigger();
  expect(fills()).toEqual([{ command: 'fill', query: 'passkey', codes: true, copyTotp: false }]);
  expect(target.value).toBe('123456');
  expect(host.textContent).not.toContain('Fill password');
});

it('matches and fills a code-only login on its own site without going through search', async () => {
  const { host, target, trigger } = await mountRows([codeOnly, password, passkey], true);
  await trigger();
  expect(send).toHaveBeenCalledWith(expect.objectContaining({ command: 'match', codes: true, reveal: true, foreground: true }));
  expect(fills()).toEqual([{ command: 'fill', query: 'code', codes: true, copyTotp: false }]);
  expect(target.value).toBe('123456');
  expect(host.querySelector('.search-field')).toBeNull();
});

it('only navigates accounts with codes in a mixed site menu', async () => {
  const { host, target, click } = await mountRows([codeOnly, password, { ...passkey, totpPeriod: 60 }], true);
  await click();
  expect(host.querySelectorAll('[role=menuitem]')).toHaveLength(2);
  expect(host.querySelector('.passkey-hint')).toBeNull();
  expect(fills()).toEqual([]);
  press('ArrowDown');
  press('Enter');
  await tick();
  expect(fills()).toEqual([{ command: 'fill', query: 'passkey', codes: true, copyTotp: false }]);
  expect(target.value).toBe('123456');
});

it('keeps a code-only result out of a password field', async () => {
  const { host, target, click } = await mountRows([codeOnly]);
  await click();
  expect(send).toHaveBeenCalledWith(expect.objectContaining({ command: 'match', codes: false }));
  expect(host.querySelector('.row')).toBeNull();
  expect(host.querySelector('.search-field')).not.toBeNull();
  expect(fills()).toEqual([]);
  expect(target.value).toBe('');
});

it('preserves provider sign-in alongside passkeys', async () => {
  const { host, click } = await mountRows([passkey, { id: 'sso', name: 'Provider', hasPassword: false, provider: 'google' }]);
  await click();
  const row = host.querySelector<HTMLElement>('.row')!;
  expect(row.textContent).toContain('Sign in with Google');
  expect(row.textContent).not.toContain('Fill password');
  row.click();
  await tick();
  expect(fills()).toEqual([]);
  expect(host.querySelector('.note')!.textContent).toContain('Sign in with Google');
});

it('explains a right-click fill rejected because the item now only has a passkey', async () => {
  const { host, trigger, target } = await mountRows([password]);
  send.mockResolvedValueOnce({ ok: false, code: 'passkey_autofill' });
  await trigger('password');
  expect(host.querySelector('.note')!.textContent).toContain('macOS AutoFill');
  expect(target.value).toBe('');
});

it('round-trips the selected opaque row and reports an expired login without filling a different one', async () => {
  const { click, host, target } = await mountRows([
    { id: 'opaque-a', name: 'Example', detail: 'personal' },
    { id: 'opaque-b', name: 'Example', detail: 'work' },
  ]);
  await click();
  send.mockResolvedValueOnce({ ok: false, code: 'login_unavailable', error: 'Choose another login.' });
  host.querySelectorAll<HTMLElement>('[role=menuitem]')[1]!.click();
  await tick();
  expect(fills()).toMatchObject([{ query: 'opaque-b' }]);
  expect(target.value).toBe('');
  expect(host.querySelector('.note')?.textContent).toContain('Choose another login.');
});
