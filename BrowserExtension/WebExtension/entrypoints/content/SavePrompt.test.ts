// @vitest-environment jsdom
import { createComponent, render } from 'solid-js/web';
import { beforeEach, expect, it, vi } from 'vitest';

// The background says a login waits in this tab, typed on example.com (an iframe or the page before a redirect).
vi.mock('wxt/browser', () => ({
  browser: {
    runtime: {
      sendMessage: vi.fn(async () => 'https://accounts.example.com/signup'),
      onMessage: { addListener: vi.fn(), removeListener: vi.fn() },
    },
  },
}));
let waiting: { id: string; name: string; detail: string; account: string }[];
let failNext = false;
let canChooseFolder = false;
let accounts: { id: string; name: string; detail: string }[] | undefined;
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
const tick = () => new Promise((r) => setTimeout(r, 0));

beforeEach(() => {
  canChooseFolder = false;
  failNext = false;
  accounts = undefined;
  vi.clearAllMocks();
});

it('shows the waiting login for the site it was typed on; a failed save keeps the choices, a retry saves', async () => {
  failNext = true;
  waiting = [{ id: 'p1', name: '', detail: 'me@example.com', account: 'work@vault.example' }];
  const host = document.createElement('div');
  document.body.append(host);
  const dispose = render(() => createComponent(SavePrompt, {}), host);
  await tick();
  expect(host.querySelector('.save-title')!.textContent).toBe('Save this login for accounts.example.com?');
  expect(host.querySelector('.save-detail')!.textContent).toBe('me@example.com');
  expect(host.querySelector('.save-folder')).toBeNull();
  // More than one unlocked account: the card names the one Save writes to.
  const { t } = await import('../../lib/i18n');
  expect(host.querySelectorAll('.save-detail')[1]!.textContent).toBe(t('save.toAccount', 'work@vault.example'));

  host.querySelector<HTMLButtonElement>('.save-go')!.click();
  await tick();
  expect(host.querySelector('.save-error')!.textContent).toBe("Couldn't save it. It's still waiting in Triwarden.");
  expect(host.querySelector('.save-go')).not.toBeNull(); // still there to try again

  host.querySelector<HTMLButtonElement>('.save-go')!.click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p1', field: 'save' });
  expect(host.querySelector('.save-title')!.textContent).toBe('Saved to work@vault.example.');
  expect(host.querySelector('.save-actions')).toBeNull();
  dispose();
});

it('requests folders only for the selected account and clears the choice on account changes', async () => {
  canChooseFolder = true;
  waiting = [{ id: 'p3', name: '', detail: 'me@example.com', account: 'work@vault.example' }];
  accounts = [
    { id: 'a1', name: 'work@vault.example', detail: '' },
    { id: 'a2', name: 'home@vault.example', detail: '' },
  ];
  const host = document.createElement('div');
  document.body.append(host);
  const dispose = render(() => createComponent(SavePrompt, {}), host);
  await tick();
  const folder = host.querySelector<HTMLButtonElement>('.save-folder')!;
  expect(folder.textContent).toBe('Folder: No folder');
  folder.click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p3', field: 'folders' });
  const options = () => host.querySelectorAll<HTMLElement>('[role="menuitemradio"]');
  expect(options()[1]!.textContent).toBe('Work/Servers');
  options()[1]!.click();
  expect(folder.textContent).toBe('Folder: Work/Servers');
  host.querySelector<HTMLButtonElement>('.save-account')!.click();
  options()[1]!.click();
  expect(folder.textContent).toBe('Folder: No folder');
  folder.click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p3', field: 'folders', account: 'a2' });
  expect(options()[1]!.textContent).toBe('Personal');
  options()[1]!.click();
  host.querySelector<HTMLButtonElement>('.save-go')!.click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p3', field: 'save', account: 'a2', folder: 'home' });
  expect(host.querySelector('.save-title')!.textContent).toBe('Saved to Personal.');
  dispose();
});

it('lets you choose the remaining unlocked account if the original destination locked', async () => {
  canChooseFolder = true;
  waiting = [{ id: 'p5', name: '', detail: 'me@example.com', account: 'work@vault.example' }];
  accounts = [{ id: 'a2', name: 'home@vault.example', detail: '' }];
  const host = document.createElement('div');
  document.body.append(host);
  const dispose = render(() => createComponent(SavePrompt, {}), host);
  await tick();
  host.querySelector<HTMLButtonElement>('.save-account')!.click();
  host.querySelector<HTMLElement>('[role="menuitemradio"]')!.click();
  host.querySelector<HTMLButtonElement>('.save-folder')!.click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p5', field: 'folders', account: 'a2' });
  dispose();
});

it('with more than one unlocked account, the account menu sends a new login to the one picked', async () => {
  waiting = [{ id: 'p2', name: '', detail: 'me@example.com', account: 'work@vault.example' }];
  accounts = [
    { id: 'a1', name: 'work@vault.example', detail: '' },
    { id: 'a2', name: 'home@vault.example', detail: '' },
  ];
  const host = document.createElement('div');
  document.body.append(host);
  const dispose = render(() => createComponent(SavePrompt, {}), host);
  await tick();
  const { t } = await import('../../lib/i18n');
  const trigger = host.querySelector<HTMLButtonElement>('.save-account')!;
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

  host.querySelector<HTMLButtonElement>('.save-go')!.click();
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p2', field: 'save', account: 'a2' });
  expect(host.querySelector('.save-title')!.textContent).toBe('Saved to home@vault.example.');
  dispose();
});

it('waits for the tab to be visible before reporting a password update', async () => {
  vi.mocked(send).mockResolvedValueOnce({
    ok: true, canReportShown: true, rows: [{ id: 'p4', name: 'Example', detail: 'me@example.com' }],
  });
  const hidden = vi.spyOn(document, 'hidden', 'get').mockReturnValue(true);
  const host = document.createElement('div');
  document.body.append(host);
  const dispose = render(() => createComponent(SavePrompt, {}), host);
  await tick();
  expect(send).toHaveBeenLastCalledWith({ command: 'pending' });
  hidden.mockReturnValue(false);
  document.dispatchEvent(new Event('visibilitychange'));
  expect(send).toHaveBeenLastCalledWith({ command: 'pending', query: 'p4', field: 'shown' });
  hidden.mockRestore();
  dispose();
});
