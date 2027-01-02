import { beforeEach, expect, it, vi } from 'vitest';
import type { Browser } from 'wxt/browser';
import type { FrameReport } from './card-frame-bridge';

const tabs = { sendMessage: vi.fn(async () => true), connect: vi.fn() };
vi.mock('wxt/browser', () => ({ browser: { tabs } }));
const { FRAME_PORT, relayFrame, sourceFor } = await import('./card-frame-bridge');

const top = { tab: { id: 8 }, frameId: 0, url: 'https://shop.example/path' } as Browser.runtime.MessageSender;
const origin = 'https://processor.example';
const child = { ...top, origin, frameId: 5, url: origin + '/number' };
const report: FrameReport = { key: 'document-1', index: 2, roles: ['number'] };
const target = { key: report.key, index: 2, frameId: 5, origin };
const action = { data: { number: '4111111111111111' } };
const message = { cardDelivery: { ...target, action } };

beforeEach(() => vi.clearAllMocks());

function port() {
  let receive: (m: unknown) => void;
  let stop: () => void;
  const postMessage = vi.fn();
  tabs.connect.mockReturnValue({
    onDisconnect: { addListener: (callback: () => void) => { stop = callback; } },
    onMessage: { addListener: (callback: typeof receive) => { receive = callback; } },
    disconnect: () => stop(), postMessage,
  });
  return { postMessage, send: (m: unknown) => receive(m), leave: () => stop() };
}

it('attaches the browser-supplied frame ID and origin to reports and routes them only to the merchant', async () => {
  const forged = { ...report, origin: 'https://wrong.example', frameId: 9 };
  expect(await relayFrame({ cardReport: forged }, child)).toBe(true);
  expect(tabs.sendMessage).toHaveBeenCalledWith(8, { cardSource: { ...report, ...target } }, { frameId: 0 });
  expect(sourceFor(report, { ...child, origin: 'null' })).toBeUndefined();
  expect(sourceFor(report, { ...child, url: 'https://other.example' })).toBeUndefined();
  expect(sourceFor(report, { ...child, url: 'http://processor.example', origin: undefined })).toBeUndefined();
  expect(sourceFor(report, top)).toBeUndefined();
});

it('rejects delivery by a child, an insecure page or a missing sender', async () => {
  for (const sender of [child, { ...top, url: 'http://shop.example' }, {}, { ...top, frameId: undefined }]) {
    expect(await relayFrame(message, sender)).toBe(false);
    expect(await relayFrame({ cardProbe: true }, sender)).toBe(false);
  }
  expect(tabs.sendMessage).not.toHaveBeenCalled();
  expect(tabs.connect).not.toHaveBeenCalled();
});

it.each([{ key: 'another-document' }, { index: 3 }, { origin: 'https://other.example' }])(
  'never releases data if a receiving document changed (%o)', async (change) => {
    const p = port();
    const result = relayFrame(message, top);
    p.send({ ...target, ...change });
    expect(await result).toBe(false);
    expect(p.postMessage).not.toHaveBeenCalled();
  },
);

it('only writes to the matching port and waits for confirmation from the field', async () => {
  const p = port();
  const result = relayFrame(message, top);
  expect(tabs.connect).toHaveBeenCalledWith(8, { frameId: 5, name: FRAME_PORT });
  expect(p.postMessage).not.toHaveBeenCalled();
  p.send(target);
  expect(p.postMessage).toHaveBeenCalledExactlyOnceWith(action);
  p.send({ ok: true });
  expect(await result).toBe(true);
  expect(tabs.sendMessage).not.toHaveBeenCalled();
});

it('does not report success on navigation before the field confirms the write', async () => {
  const p = port();
  const result = relayFrame(message, top);
  p.send(target);
  p.leave();
  expect(await result).toBe(false);
});
