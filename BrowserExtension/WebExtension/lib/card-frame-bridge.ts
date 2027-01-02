import { browser, type Browser } from 'wxt/browser';
import type { CardRole } from './dom';
import type { CardData } from './protocol';

export const FRAME_PORT = 'triwarden.card-field';
export type FieldBox = Pick<DOMRect, 'left' | 'top' | 'width' | 'height'>;
export type FrameReport = {
  key: string;
  index: number;
  roles: CardRole[];
  number?: FieldBox;
  code?: FieldBox;
};
export type FrameSource = FrameReport & { origin: string; frameId: number };
export type FrameAction = { check: true } | { data: Partial<CardData> } | { code: string };
type Delivery = Pick<FrameSource, 'key' | 'index' | 'frameId' | 'origin'> & { action: FrameAction };

export function secureOrigin(raw?: string): string | undefined {
  try {
    const url = raw && new URL(raw);
    return url && url.protocol === 'https:' ? url.origin : undefined;
  } catch {
    return;
  }
}

/** Only the extension learns about a frame. Reports contain roles and geometry, never field values. */
export function sourceFor(report: FrameReport, sender: Browser.runtime.MessageSender): FrameSource | undefined {
  const { frameId, url, origin } = sender;
  const actual = secureOrigin(url);
  if (!actual || (origin != null && origin !== actual) || frameId == null || frameId <= 0) return;
  return { ...report, frameId, origin: actual };
}

/** A fresh port pins the receiving document through the write. A frame ID alone can be reused on navigation.
 * Never send any field data until that specific content script proves it still owns the same group. */
function deliver(tab: number, target: Delivery): Promise<boolean> {
  return new Promise((resolve) => {
    const { frameId, key, index, origin, action } = target;
    if (!Number.isInteger(frameId) || frameId <= 0 || !origin || secureOrigin(origin) !== origin) return resolve(false);
    const port = browser.tabs.connect(tab, { frameId, name: FRAME_PORT });
    const finish = (ok: boolean) => {
      clearTimeout(timeout);
      resolve(ok);
      port.disconnect();
    };
    const timeout = setTimeout(() => finish(false), 2000);
    let sent = false;
    port.onDisconnect.addListener(() => { clearTimeout(timeout); resolve(false); });
    port.onMessage.addListener((message) => {
      if (sent) return finish(message?.ok === true);
      if (!key || message?.key !== key || message.index !== index || message.origin !== origin) return finish(false);
      if ('check' in action) return finish(true);
      sent = true;
      port.postMessage(action);
    });
  });
}

type FrameMessage = { cardProbe?: boolean; cardReport?: FrameReport; cardDelivery?: Delivery };

export async function relayFrame(message: FrameMessage, sender: Browser.runtime.MessageSender): Promise<boolean> {
  const tab = sender.tab?.id;
  if (tab == null) return false;
  if (message.cardReport) {
    const source = sourceFor(message.cardReport, sender);
    if (!source) return false;
    await browser.tabs.sendMessage(tab, { cardSource: source }, { frameId: 0 });
    return true;
  }
  if (sender.frameId !== 0 || !secureOrigin(sender.url)) return false;
  if (message.cardProbe) {
    // Discovery only. Each eligible child replies separately with its browser-provided sender info.
    await browser.tabs.sendMessage(tab, { ask: 'cardFrames' });
    return true;
  }
  return message.cardDelivery ? deliver(tab, message.cardDelivery) : false;
}

export async function requestFrame(source: FrameSource, action: FrameAction): Promise<boolean> {
  const { frameId, key, index, origin } = source;
  const cardDelivery: Delivery = { frameId, key, index, origin, action };
  return (await browser.runtime.sendMessage({ cardDelivery }).catch(() => false)) === true;
}
