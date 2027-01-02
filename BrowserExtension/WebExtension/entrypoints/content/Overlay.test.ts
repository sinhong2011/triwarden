// @vitest-environment jsdom
import { createComponent, render } from 'solid-js/web';
import { expect, it, vi } from 'vitest';
import type { Reply, Request } from '../../lib/protocol';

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
HTMLElement.prototype.getBoundingClientRect = () => new DOMRect(0, 200, 300, 40);
const tick = () => new Promise((r) => setTimeout(r, 0));

const mount = async (html: string) => {
  send.mockClear();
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
