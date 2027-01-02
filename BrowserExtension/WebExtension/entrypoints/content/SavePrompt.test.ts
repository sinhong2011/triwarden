// @vitest-environment jsdom
import { createComponent, render } from 'solid-js/web';
import { beforeEach, expect, it, onTestFinished, vi } from 'vitest';
import type { Reply, Row } from '../../lib/protocol';

// The background says a login waits in this tab, typed on example.com (an iframe or the page before a redirect).
vi.mock('wxt/browser', () => ({
  browser: {
    runtime: {
      sendMessage: vi.fn(async () => 'https://accounts.example.com/signup'),
      onMessage: { addListener: vi.fn(), removeListener: vi.fn() },
    },
  },
}));
let waiting: Row[];
let failNext = false;
let canChooseFolder = false;
let accounts: Row[] | undefined;
vi.mock('../../lib/send', () => ({
  send: vi.fn(async (req: { query?: string; field?: string; account?: string }) => {
    if (!req.query) return { ok: true, rows: waiting, accounts, canChooseFolder };
    if (req.field === 'folders') {
      return { ok: true, rows: req.account === 'a2'
        ? [{ id: 'home', name: 'Personal' }]
        : [{ id: 'work', name: 'Work/Servers' }] };
    }
    if (failNext) {
      failNext = false;
      return { ok: false, error: "Couldn't save it. It's still waiting in Triwarden." };
    }
    waiting = waiting.filter((r) => r.id !== req.query);
    return { ok: true, value: 'done' };
  }),
}));
const { default: SavePrompt } = await import('./SavePrompt');
const { send } = await import('../../lib/send');
const { browser } = await import('wxt/browser');
const tick = () => new Promise((r) => setTimeout(r, 0));

async function showCard() {
  const host = document.createElement('div');
  document.body.append(host);
  const dispose = render(() => createComponent(SavePrompt, {}), host);
  onTestFinished(() => {
    dispose();
    host.remove();
  });
  await tick();
  return {
    host,
    dispose,
    button: (selector: string) => host.querySelector<HTMLButtonElement>(selector)!,
    options: () => host.querySelectorAll<HTMLElement>('[role="menuitemradio"]'),
  };
}

beforeEach(() => {
  canChooseFolder = false;
  failNext = false;
  accounts = undefined;
  vi.clearAllMocks();
});

const matchingLogins: Row[] = [
  { id: 'opaque-a', name: 'Example', detail: 'me@example.com · bitwarden.com · alex' },
  { id: 'opaque-b', name: 'Example', detail: 'me@example.com · vault.example · alex' },
];

it.each(['', 'Existing login'])('retires a confirmed save awaiting sync without offering another write (%s)', async (name) => {
  waiting = [{ id: 'committed', name, accountID: 'a1' }];
  const { host, button } = await showCard();
  vi.mocked(send).mockResolvedValueOnce({ ok: true, value: 'saved_pending_sync' });
  button('.save-go').click();
  await tick();
  expect(host.querySelector('.save-title')?.textContent).toBe('Saved. Sync Triwarden to see your changes.');
  expect(host.querySelector('.save-go')).toBeNull();
  document.dispatchEvent(new Event('visibilitychange'));
  await tick();
  expect(send).toHaveBeenCalledTimes(2);
});

it('warns about an unconfirmed write without dropping the offer or sending another write', async () => {
  waiting = [{ id: 'unknown', name: '', accountID: 'a1' }];
  const { host, button } = await showCard();
  vi.mocked(send).mockResolvedValueOnce({ ok: false, code: 'save_unconfirmed' });
  button('.save-go').click();
  await tick();
  expect(host.querySelector('.save-error')?.textContent).toBe('Save not confirmed. Sync and check your vault before trying again.');
  expect(button('.save-go')).not.toBeNull();
  expect(send).toHaveBeenCalledTimes(2);
});

it('requires an explicit choice between matching logins and keeps the selected account visible', async () => {
  canChooseFolder = true;
  waiting = [{ id: 'ambiguous', name: '', detail: 'alex', accountID: 'a1', account: 'default', loginChoices: matchingLogins }];
  const { host, button, options } = await showCard();
  const trigger = button('.save-login');
  const key = (key: string) => document.activeElement!.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true }));
  expect(button('.save-go').disabled).toBe(true);
  expect(host.querySelector('.save-folder')).toBeNull();
  expect(host.textContent).not.toContain('default');
  trigger.focus();
  key('ArrowDown');
  const menu = host.querySelector('[role="menu"]')!;
  expect(document.activeElement).toBe(menu);
  expect(trigger.getAttribute('aria-controls')).toBe(menu.id);
  expect([...options()].map((a) => a.getAttribute('aria-checked'))).toEqual(['false', 'false', 'false']);
  expect(options()[1]!.textContent).toContain(matchingLogins[1]!.detail);
  key('Escape');
  expect(document.activeElement).toBe(trigger);
  expect(button('.save-go').disabled).toBe(true);
  key('ArrowDown');
  key('ArrowDown');
  expect(document.activeElement!.getAttribute('aria-activedescendant')).toBe(options()[1]!.id);
  key('Enter');
  expect(document.activeElement).toBe(trigger);
  expect(trigger.textContent).toContain(matchingLogins[1]!.detail);
  expect(button('.save-go').textContent).toBe('Update');
  expect(send).toHaveBeenCalledTimes(1);
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'ambiguous', field: 'save', loginChoice: 'opaque-b' });
  expect(host.querySelector('.save-title')!.textContent).toBe('Password updated.');
});

it('uses an explicit empty choice for Save as New and offers the usual account and folder controls', async () => {
  canChooseFolder = true;
  accounts = [{ id: 'a1', name: 'Work' }, { id: 'a2', name: 'Home' }];
  waiting = [{ id: 'ambiguous', name: '', accountID: 'a1', loginChoices: matchingLogins, loginChoice: 'opaque-a' }];
  const { host, button, options } = await showCard();
  expect(button('.save-login').textContent).toContain('bitwarden.com');
  button('.save-login').click();
  expect(options()[0]!.getAttribute('aria-checked')).toBe('true');
  expect(options()[2]!.textContent).toBe('Save as New');
  options()[2]!.click();
  button('.save-account:not(.save-login)').click();
  options()[1]!.click();
  button('.save-folder').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'ambiguous', field: 'folders', account: 'a2' });
  options()[1]!.click();
  expect(button('.save-go').textContent).toBe('Save');
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'ambiguous', field: 'save', loginChoice: '', account: 'a2', folder: 'home' });
  expect(host.querySelector('.save-title')!.textContent).toBe('Saved to Home › Personal.');
});

it('can switch a failed Save as New attempt to an update without inheriting a missing folder', async () => {
  canChooseFolder = true;
  waiting = [{
    id: 'ambiguous', name: '', provider: 'google', accountID: 'a1', folderID: 'gone',
    loginChoices: matchingLogins, loginChoice: '',
  }];
  const { host, button, options } = await showCard();
  expect(button('.save-login').textContent).toBe('Save as New');
  vi.mocked(send).mockResolvedValueOnce({ ok: false, code: 'save_folder' });
  button('.save-go').click();
  await tick();
  expect(button('.save-go').disabled).toBe(true);
  button('.save-login').click();
  options()[0]!.click();
  expect(host.querySelector('.save-folder')).toBeNull();
  expect(host.querySelector('.save-error')).toBeNull();
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'ambiguous', field: 'save', loginChoice: 'opaque-a' });
  expect(host.querySelector('.save-title')!.textContent).toBe('Login updated.');
});

it('refreshes unavailable logins, requiring a fresh selection even if a retry choice comes back', async () => {
  waiting = [{ id: 'ambiguous', name: '', loginChoices: matchingLogins, loginChoice: 'opaque-b' }];
  const { host, button, options } = await showCard();
  waiting = [{ id: 'ambiguous', name: '', loginChoices: [matchingLogins[0]!], loginChoice: 'opaque-a' }];
  vi.mocked(send).mockResolvedValueOnce({ ok: false, code: 'save_login' });
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending' });
  expect(host.querySelector('.save-error')!.textContent).toContain('Choose another login');
  expect(button('.save-go').disabled).toBe(true);
  button('.save-login').click();
  expect(options()).toHaveLength(2);
  expect(options()[0]!.getAttribute('aria-checked')).toBe('false');
  options()[0]!.click();
  expect(host.querySelector('.save-error')).toBeNull();
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'ambiguous', field: 'save', loginChoice: 'opaque-a' });
});

it('never silently converts an unknown login or an empty list of unlocked matches to a new login', async () => {
  waiting = [{ id: 'ambiguous', name: '', accountID: 'a1', loginChoices: [], loginChoice: 'locked' }];
  const { host, button, options } = await showCard();
  expect(host.querySelector('.save-error')!.textContent).toContain('unavailable');
  expect(button('.save-go').disabled).toBe(true);
  button('.save-login').click();
  expect(options()).toHaveLength(1);
  expect(options()[0]!.textContent).toBe('Save as New');
  expect(options()[0]!.getAttribute('aria-checked')).toBe('false');
  button('.save-later').click();
  await tick();
  expect(send).toHaveBeenCalledWith({ command: 'pending', query: 'ambiguous', field: 'never' });
});

it('retains native recovery instructions when the host cannot carry a login choice', async () => {
  waiting = [{ id: 'old', name: '' }];
  const { host, button } = await showCard();
  vi.mocked(send).mockResolvedValueOnce({ ok: false, code: 'save_login', error: 'Open Triwarden to choose a login.' });
  button('.save-go').click();
  await tick();
  expect(host.querySelector('.save-error')!.textContent).toBe('Open Triwarden to choose a login.');
  expect(button('.save-go').disabled).toBe(true);
  expect(host.querySelector('.save-login')).toBeNull();
});

it('shows the waiting login for the site it was typed on; a failed save keeps the choices, a retry saves', async () => {
  failNext = true;
  waiting = [{ id: 'p1', name: '', detail: 'me@example.com', account: 'work@vault.example' }];
  const { host, button } = await showCard();
  expect(host.querySelector('.save-title')!.textContent).toBe('Save this login for accounts.example.com?');
  expect(host.querySelector('.save-detail')!.textContent).toBe('me@example.com');
  expect(host.querySelector('.save-folder')).toBeNull();
  // More than one unlocked account: the card names the one Save writes to.
  const { t } = await import('../../lib/i18n');
  expect(host.querySelectorAll('.save-detail')[1]!.textContent).toBe(t('save.toAccount', 'work@vault.example'));

  button('.save-go').click();
  await tick();
  expect(host.querySelector('.save-error')!.textContent).toBe("Couldn't save it. It's still waiting in Triwarden.");
  expect(host.querySelector('.save-go')).not.toBeNull(); // still there to try again

  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p1', field: 'save' });
  expect(host.querySelector('.save-title')!.textContent).toBe('Saved to work@vault.example.');
  expect(host.querySelector('.save-actions')).toBeNull();
});

it('requests folders only for the selected account and clears the choice on account changes', async () => {
  canChooseFolder = true;
  waiting = [{ id: 'p3', name: '', detail: 'me@example.com', account: 'work@vault.example' }];
  accounts = [
    { id: 'a1', name: 'work@vault.example', detail: '' },
    { id: 'a2', name: 'home@vault.example', detail: '' },
  ];
  const { host, button, options } = await showCard();
  expect(host.querySelectorAll('.save-account svg')).toHaveLength(2);
  const folder = button('.save-folder');
  expect(folder.textContent).toBe('Folder: No folder');
  folder.click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p3', field: 'folders' });
  expect(options()[1]!.textContent).toBe('Work/Servers');
  options()[1]!.click();
  expect(folder.textContent).toBe('Folder: Work/Servers');
  button('.save-account').click();
  options()[1]!.click();
  expect(folder.textContent).toBe('Folder: No folder');
  folder.click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p3', field: 'folders', account: 'a2' });
  expect(options()[1]!.textContent).toBe('Personal');
  options()[1]!.click();
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p3', field: 'save', account: 'a2', folder: 'home' });
  expect(host.querySelector('.save-title')!.textContent).toBe('Saved to home@vault.example › Personal.');
});

it('selects a vault by ID and keeps the chosen server visible for matching emails', async () => {
  accounts = [
    { id: 'a1', name: 'me@example.com · bitwarden.com' },
    { id: 'a2', name: 'me@example.com · myvault.example' },
  ];
  waiting = [{ id: 'p5', name: '', account: 'me@example.com', accountID: 'a2' }];
  const { button, options } = await showCard();
  const account = button('.save-account');
  expect(account.textContent).toContain('myvault.example');
  account.click();
  expect([...options()].map((a) => a.getAttribute('aria-checked'))).toEqual(['false', 'true']);
  options()[0]!.click();
  expect(account.textContent).toContain('bitwarden.com');
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p5', field: 'save', account: 'a1' });
});

it('keeps a retry in the previous folder without fetching its private name', async () => {
  canChooseFolder = true;
  waiting = [{ id: 'p6', name: '', accountID: 'a1', folderID: 'work' }];
  const { button } = await showCard();
  expect(button('.save-folder').textContent).toContain('Previously selected folder');
  expect(send).toHaveBeenCalledTimes(1);
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p6', field: 'save', account: 'a1', folder: 'work' });
});

it('pins No folder even if a different tab retries the same login with a folder', async () => {
  canChooseFolder = true;
  waiting = [{ id: 'same', name: '', accountID: 'a1' }];
  const { button } = await showCard();
  waiting = [{ id: 'same', name: '', accountID: 'a1', folderID: 'other-tab' }];
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'same', field: 'save', account: 'a1', folder: '' });
});

it('drops approved folder names when the same pending login moves to another vault', async () => {
  canChooseFolder = true;
  waiting = [{ id: 'same', name: '', accountID: 'a1' }];
  const { button, options } = await showCard();
  button('.save-folder').click();
  await tick();
  options()[1]!.click();
  expect(button('.save-folder').textContent).toContain('Work/Servers');
  waiting = [{ id: 'same', name: '', accountID: 'a2' }];
  const listener = vi.mocked(browser.runtime.onMessage.addListener).mock.calls.at(-1)![0];
  listener({ trigger: 'saves' }, {}, vi.fn());
  await tick();
  expect(button('.save-folder').textContent).toContain('No folder');
  button('.save-folder').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'same', field: 'folders', account: 'a2' });
  expect(options()[1]!.textContent).toBe('Personal');
});

it('shows approval feedback without losing keyboard focus and lets a retry explicitly clear the folder', async () => {
  canChooseFolder = true;
  waiting = [{ id: 'p7', name: '', accountID: 'a1', folderID: 'work' }];
  const { host, button, options } = await showCard();
  let approve!: (value: Reply) => void;
  vi.mocked(send).mockReturnValueOnce(new Promise((resolve) => { approve = resolve; }));
  const folder = button('.save-folder');
  const key = (k: string) => folder.dispatchEvent(new KeyboardEvent('keydown', { key: k, bubbles: true }));
  folder.focus();
  key('ArrowDown');
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p7', field: 'folders', account: 'a1' });
  expect(folder.getAttribute('aria-busy')).toBe('true');
  expect(host.querySelector('.save-hint')!.textContent).toBe('Approve in Triwarden to see folders.');
  expect(button('.save-go').disabled).toBe(true);
  approve({ ok: true, rows: [{ id: 'work', name: 'Work/Servers' }] });
  await tick();
  expect(document.activeElement).toBe(folder);
  expect(host.querySelector('.save-hint')).toBeNull();
  expect(folder.textContent).toContain('Work/Servers');
  expect(options()[1]!.getAttribute('aria-checked')).toBe('true');
  key('ArrowUp');
  key('Enter');
  expect(folder.textContent).toContain('No folder');
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p7', field: 'save', account: 'a1', folder: '' });
});

it('requires an explicit replacement after a folder disappears', async () => {
  canChooseFolder = true;
  waiting = [{ id: 'p8', name: '', accountID: 'a1', folderID: 'removed' }];
  const { host, button, options } = await showCard();
  vi.mocked(send).mockResolvedValueOnce({ ok: false, code: 'save_folder' });
  button('.save-go').click();
  await tick();
  expect(host.querySelector('.save-error')!.textContent).toContain('no longer available');
  expect(button('.save-go').disabled).toBe(true);
  button('.save-folder').click();
  await tick();
  options()[1]!.click();
  expect(host.querySelector('.save-error')).toBeNull();
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p8', field: 'save', account: 'a1', folder: 'work' });
});

it('keeps a locked destination until the person chooses the one remaining account', async () => {
  canChooseFolder = true;
  accounts = [{ id: 'a1', name: 'work@vault.example' }, { id: 'a2', name: 'home@vault.example' }];
  waiting = [{ id: 'p9', name: '', accountID: 'a1', account: 'work@vault.example' }];
  const { host, button, options } = await showCard();
  button('.save-account').click();
  options()[1]!.click();
  accounts = [accounts[0]!];
  waiting = [{ id: 'p9', name: '', accountID: 'a2', account: 'Unavailable account' }];
  vi.mocked(send).mockResolvedValueOnce({ ok: false, code: 'save_account' });
  button('.save-go').click();
  await tick();
  expect(host.querySelector('.save-error')!.textContent).toContain('Unlock it');
  expect(button('.save-account').textContent).toContain('home@vault.example');
  button('.save-account').click();
  expect(options()).toHaveLength(1);
  options()[0]!.click();
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p9', field: 'save', account: 'a1', folder: '' });
});

it('offers the original account if the chosen one locks during folder approval', async () => {
  canChooseFolder = true;
  accounts = [{ id: 'a1', name: 'work@vault.example' }, { id: 'a2', name: 'home@vault.example' }];
  waiting = [{ id: 'p10', name: '', accountID: 'a1', account: 'work@vault.example', folderID: 'work' }];
  const { button, options } = await showCard();
  button('.save-account').click();
  options()[1]!.click();
  expect(button('.save-folder').textContent).toContain('No folder');
  // No save attempt yet. The app only knows about the original destination.
  accounts = undefined;
  waiting = [{ id: 'p10', name: '', accountID: 'a1', folderID: 'work' }];
  vi.mocked(send).mockResolvedValueOnce({ ok: false, code: 'save_account' });
  button('.save-folder').click();
  await tick();
  expect(button('.save-account').textContent).toContain('home@vault.example');
  button('.save-account').click();
  expect(options()).toHaveLength(1);
  expect(options()[0]!.textContent).toBe('work@vault.example');
  options()[0]!.click();
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p10', field: 'save', account: 'a1', folder: '' });
});

it('leaves updates in the existing vault even when the app provides destination IDs', async () => {
  canChooseFolder = true;
  accounts = [{ id: 'a1', name: 'work@vault.example' }, { id: 'a2', name: 'home@vault.example' }];
  waiting = [{ id: 'p11', name: 'Example', accountID: 'a1', account: 'work@vault.example' }];
  const { host, button } = await showCard();
  expect(host.querySelector('.save-account')).toBeNull();
  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p11', field: 'save' });
  expect(host.querySelector('.save-title')!.textContent).toBe('Password updated.');
});

it('with more than one unlocked account, the account menu sends a new login to the one picked', async () => {
  waiting = [{ id: 'p2', name: '', detail: 'me@example.com', account: 'work@vault.example' }];
  accounts = [
    { id: 'a1', name: 'work@vault.example', detail: '' },
    { id: 'a2', name: 'home@vault.example', detail: '' },
  ];
  const { host, button } = await showCard();
  const { t } = await import('../../lib/i18n');
  const trigger = button('.save-account');
  expect(trigger.textContent).toBe(t('save.toAccount', 'work@vault.example'));
  // ↓ opens the same menu as the email one, on the current account; ↓ and Enter pick the next.
  const key = (k: string) => trigger.dispatchEvent(new KeyboardEvent('keydown', { key: k, bubbles: true }));
  key('ArrowDown');
  expect(trigger.getAttribute('aria-expanded')).toBe('true');
  expect([...host.querySelectorAll('.save-accounts .row .name')].map((n) => n.textContent)).toEqual([
    'work@vault.example',
    'home@vault.example',
  ]);
  key('ArrowDown');
  key('Enter');
  expect(host.querySelector('.save-accounts')).toBeNull();
  expect(trigger.textContent).toBe(t('save.toAccount', 'home@vault.example'));

  button('.save-go').click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p2', field: 'save', account: 'a2' });
  expect(host.querySelector('.save-title')!.textContent).toBe('Saved to home@vault.example.');
});

it('waits for the tab to be visible before reporting a password update', async () => {
  vi.mocked(send).mockResolvedValueOnce({
    ok: true, canReportShown: true, rows: [{ id: 'p4', name: 'Example', detail: 'me@example.com' }],
  });
  const hidden = vi.spyOn(document, 'hidden', 'get').mockReturnValue(true);
  await showCard();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending' });
  hidden.mockReturnValue(false);
  document.dispatchEvent(new Event('visibilitychange'));
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p4', field: 'shown' });
  hidden.mockRestore();
});

it('refreshes only a visible waiting card and leaves page focus alone when another tab answered it', async () => {
  waiting = [{ id: 'elsewhere', name: '', loginChoices: matchingLogins, loginChoice: 'opaque-b' }];
  const hidden = vi.spyOn(document, 'hidden', 'get').mockReturnValue(false);
  onTestFinished(() => hidden.mockRestore());
  const { host } = await showCard();
  const input = document.createElement('input');
  document.body.append(input);
  onTestFinished(() => input.remove());
  input.focus();
  hidden.mockReturnValue(true);
  document.dispatchEvent(new Event('visibilitychange'));
  await tick();
  expect(send).toHaveBeenCalledTimes(1);
  waiting = [];
  hidden.mockReturnValue(false);
  document.dispatchEvent(new Event('visibilitychange'));
  await tick();
  expect(host.querySelector('.save-prompt')).toBeNull();
  expect(document.activeElement).toBe(input);
  expect(vi.mocked(send).mock.calls).toEqual([[{ command: 'pending' }], [{ command: 'pending' }]]);
  document.dispatchEvent(new Event('visibilitychange'));
  await tick();
  expect(browser.runtime.sendMessage).toHaveBeenCalledTimes(2);
  expect(send).toHaveBeenCalledTimes(2);
});

it('retires a login answered before the hidden tab could acknowledge it', async () => {
  const hidden = vi.spyOn(document, 'hidden', 'get').mockReturnValue(true);
  onTestFinished(() => hidden.mockRestore());
  waiting = [];
  vi.mocked(send).mockResolvedValueOnce({
    ok: true, canReportShown: true, rows: [{ id: 'hidden', name: 'Example' }],
  }).mockResolvedValueOnce({ ok: false, code: 'save_gone' });
  const { host } = await showCard();
  hidden.mockReturnValue(false);
  document.dispatchEvent(new Event('visibilitychange'));
  await tick();
  expect(send).toHaveBeenNthCalledWith(2, { command: 'pending', query: 'hidden', field: 'shown' });
  expect(host.querySelector('.save-prompt')).toBeNull();
});

it.each(['.save-go', '.save-later', '.save-folder'])('refreshes after save_gone from %s without answering the next offer', async (selector) => {
  canChooseFolder = true;
  waiting = [{ id: 'next', name: '', detail: 'another login' }, { id: 'gone', name: '', detail: 'old login' }];
  const { host, button } = await showCard();
  vi.mocked(send).mockResolvedValueOnce({ ok: false, code: 'save_gone' });
  button(selector).click();
  await tick();
  expect(host.querySelector('.save-detail')!.textContent).toBe('another login');
  expect(host.querySelector('.save-error')).toBeNull();
  expect(host.querySelector('.save-accounts')).toBeNull();
  expect(send).toHaveBeenCalledTimes(3);
  expect(send).toHaveBeenLastCalledWith({ command: 'pending' });
});

it('keeps the current choice during another write and ignores a delayed refresh during this tab’s own save', async () => {
  waiting = [{ id: 'writing', name: '', loginChoices: matchingLogins, loginChoice: 'opaque-b' }];
  const { host, button } = await showCard();
  vi.mocked(send).mockResolvedValueOnce({ ok: false, code: 'save_busy' });
  document.dispatchEvent(new Event('visibilitychange'));
  await tick();
  expect(button('.save-login').textContent).toContain('vault.example');
  let refresh!: (value: Reply) => void;
  let write!: (value: Reply) => void;
  vi.mocked(send).mockReturnValueOnce(new Promise((resolve) => { refresh = resolve; }))
    .mockReturnValueOnce(new Promise((resolve) => { write = resolve; }));
  document.dispatchEvent(new Event('visibilitychange'));
  await tick();
  button('.save-go').click();
  document.dispatchEvent(new Event('visibilitychange'));
  refresh({ ok: true, rows: [] });
  await tick();
  expect(send).toHaveBeenCalledTimes(4);
  expect(button('.save-go').disabled).toBe(true);
  write({ ok: false, error: 'Retry in Triwarden.' });
  await tick();
  expect(host.querySelector('.save-error')!.textContent).toBe('Retry in Triwarden.');
  expect(button('.save-login').textContent).toContain('vault.example');
  expect(button('.save-go').disabled).toBe(false);
});

it.each([false, true])('does not refresh a disposed card after saving (late reply: %s)', async (late) => {
  waiting = [{ id: 'leaving', name: '' }];
  const { button, dispose } = await showCard();
  vi.useFakeTimers();
  try {
    let finish!: (reply: Reply) => void;
    vi.mocked(send).mockReturnValueOnce(new Promise((resolve) => { finish = resolve; }));
    button('.save-go').click();
    if (late) dispose();
    finish({ ok: true, value: 'done' });
    await vi.advanceTimersByTimeAsync(0);
    if (!late) dispose();
    await vi.advanceTimersByTimeAsync(2000);
    expect(browser.runtime.sendMessage).toHaveBeenCalledTimes(1);
    expect(send).toHaveBeenCalledTimes(2);
  } finally {
    vi.useRealTimers();
  }
});

it('closing keeps a login for the bell and only Discard declines it', async () => {
  waiting = [{ id: 'hold', name: '', detail: 'someone' }];
  const first = await showCard();
  first.button('.bridge-banner-dismiss').click();
  await tick();
  expect(waiting).toHaveLength(1);
  const second = await showCard();
  expect(second.button('.save-later').textContent).toBe('Discard');
  second.button('.save-later').click();
  await tick();
  expect(waiting).toHaveLength(0);
});

it('dismisses a stale update when the same tab submits the correct saved password', async () => {
  waiting = [{ id: 'mistyped', name: 'Example', accountID: 'a1', detail: 'alex' }];
  const { host } = await showCard();
  expect(host.querySelector('.save-go')?.textContent).toBe('Update');
  waiting = [];
  const listener = vi.mocked(browser.runtime.onMessage.addListener).mock.calls.at(-1)![0];
  listener({ trigger: 'saves' }, {}, vi.fn());
  await tick();
  expect(host.querySelector('.save-go')).toBeNull();
  expect(vi.mocked(send).mock.calls.some(([r]) => r.field === 'save')).toBe(false);
});
