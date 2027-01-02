import { afterAll, beforeAll, expect, it, vi } from 'vitest';
import type { Reply } from './protocol';

type Listener = (message: unknown, sender: { tab: { id: number }; url: string }, sendResponse: (reply: Reply) => void) => void;
let receive: Listener;
let remove: (tab: number) => void;
const native = vi.fn();
const notify = vi.fn(async () => {});
const noop = { addListener: vi.fn() };
const storage: Record<string, unknown> = {};
vi.mock('wxt/browser', () => ({
  browser: {
    runtime: { sendNativeMessage: native, onMessage: { addListener: (callback: Listener) => { receive = callback; } } },
    commands: { onCommand: noop },
    tabs: {
      sendMessage: notify,
      onRemoved: { addListener: (callback: typeof remove) => { remove = callback; } },
    },
    storage: { session: {
      get: async (key: string) => ({ [key]: storage[key] }),
      set: async (entries: Record<string, unknown>) => Object.assign(storage, entries),
      remove: async (key: string) => { delete storage[key]; },
    } },
  },
}));

beforeAll(async () => {
  let initialize!: () => void;
  vi.stubGlobal('defineBackground', (start: () => void) => { initialize = start; });
  await import('../entrypoints/background');
  initialize();
});
afterAll(() => vi.unstubAllGlobals());

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
async function request(tab: number, command: string, reply: Reply) {
  native.mockResolvedValueOnce(reply);
  await new Promise<Reply>((resolve) =>
    receive({ command, saveScope: 'untrusted' }, { tab: { id: tab }, url: 'https://example.test/' }, resolve));
  await tick();
  return native.mock.calls.at(-1)![1].saveScope;
}

it('keeps separate tab offers, refreshes only the corrected tab and removes its scope on close', async () => {
  const a = await request(1, 'save', { ok: true, value: 'pending' });
  const b = await request(2, 'save', { ok: true, value: 'pending' });
  expect(a).toMatch(/^[0-9a-f-]{36}$/i);
  expect(b).not.toBe(a);
  expect(await request(2, 'pending', { ok: true, rows: [{ id: 'b', name: 'Example' }] })).toBe(b);
  notify.mockClear();
  expect(await request(1, 'save', { ok: true, value: 'unchanged' })).toBe(a);
  expect(notify).toHaveBeenCalledExactlyOnceWith(1, { trigger: 'saves' }, { frameId: 0 });
  expect(await request(1, 'pending', { ok: true, rows: [] })).toBe(a);
  expect(storage.saveTabs).toEqual({ 2: 'https://example.test/' });
  remove(1);
  await tick();
  expect(await request(1, 'save', { ok: true, value: 'pending' })).not.toBe(a);
});
