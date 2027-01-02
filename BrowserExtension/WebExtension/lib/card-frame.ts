import { browser, type Browser } from 'wxt/browser';
import { cardGroups, cardRoles, writeCardGroup, writeGroupCode, type CardGroup } from './card-fields';
import { FRAME_PORT, type FrameReport, type FrameAction } from './card-frame-bridge';

function box(field?: HTMLInputElement) {
  if (!field) return;
  const { left, top, width, height } = field.getBoundingClientRect();
  return { left, top, width, height };
}

function childIndex() {
  for (let i = 0; i < parent.length; i++) if (parent.frames[i] === window) return i;
  return -1;
}

/** Compare the entire number again before CVV reuse, including edits that did not fire input.
 * Keep only a per-fill salted digest in this isolated document. Never put it in a frame report. */
export function numberGuard(value: string) {
  const salt = crypto.randomUUID();
  const digest = (number: string) => crypto.subtle.digest('SHA-256', new TextEncoder().encode(salt + number));
  const expected = digest(value.replace(/[\s-]/g, ''));
  return async (field: HTMLInputElement) => {
    const current = field.value;
    const [left, right] = await Promise.all([expected, digest(current.replace(/[\s-]/g, ''))]);
    const bytes = new Uint8Array(right);
    return field.value === current && new Uint8Array(left).every((byte, i) => byte === bytes[i]);
  };
}

function currentGroup() {
  const groups = cardGroups();
  if (groups.length !== 1) return;
  const group = groups[0]!;
  for (const role of cardRoles(group)) {
    const r = group[role]!.getBoundingClientRect();
    if (r.bottom <= 0 || r.right <= 0 || r.left >= innerWidth || r.top >= innerHeight) return;
  }
  return group;
}

export function sameGroup(a?: CardGroup, b?: CardGroup) {
  if (!a || !b) return a === b;
  return a.form === b.form && a.scope === b.scope && a.section === b.section &&
    cardRoles(a).length === cardRoles(b).length && cardRoles(a).every((role) => a[role] === b[role]);
}

/** Runs only in directly embedded HTTPS documents. No vault requests, page messages or payment UI here. */
export function watchCardFrame() {
  if (window === top || parent !== top || !isSecureContext || location.protocol !== 'https:' || window.origin !== location.origin) return;
  let group: CardGroup | undefined;
  let key = crypto.randomUUID();
  let address = location.href;
  let timer: number | undefined;
  let last = '';
  let writing = false;
  let matches: ReturnType<typeof numberGuard> | undefined;

  function scan(force = false, invalidate = false) {
    const next = currentGroup();
    if (invalidate || address !== location.href || !sameGroup(group, next)) {
      key = crypto.randomUUID();
      address = location.href;
      matches = undefined;
    }
    group = next;
    if (!group && !last) return;
    const report: FrameReport = {
      key, index: childIndex(), roles: group ? cardRoles(group) : [],
      number: box(group?.number), code: box(group?.code),
    };
    const serialized = JSON.stringify(report);
    if (force || serialized !== last) void browser.runtime.sendMessage({ cardReport: report }).catch(() => {});
    last = group ? serialized : '';
  }

  const onConnect = async (port: Browser.runtime.Port) => {
    if (port.name !== FRAME_PORT) return;
    scan();
    if (!group) return port.disconnect();
    const snapshot = { key, index: childIndex(), origin: location.origin };
    if (matches && group.number && !await matches(group.number)) {
      invalidate();
      return port.disconnect();
    }
    if (key !== snapshot.key) return port.disconnect();
    port.onMessage.addListener((action: FrameAction) => {
      scan();
      if (!group || key !== snapshot.key || childIndex() !== snapshot.index || writing) return port.disconnect();
      writing = true;
      try {
        const ok = 'data' in action ? writeCardGroup(group, action.data)
          : 'code' in action && writeGroupCode(group, action.code);
        if (ok && 'data' in action && action.data.number) matches = numberGuard(action.data.number);
        port.postMessage({ ok });
      } finally {
        writing = false;
      }
    });
    port.postMessage(snapshot);
  };
  const probe = (message: { ask?: string }) => {
    if (message?.ask === 'cardFrames') scan(true);
    return false;
  };
  const schedule = () => {
    if (timer == null) timer = window.setTimeout(() => { timer = undefined; scan(); }, 120);
  };
  const invalidate = () => scan(true, true);
  const leave = () => {
    if (last) void browser.runtime.sendMessage({ cardReport: { key, index: childIndex(), roles: [] } }).catch(() => {});
    group = undefined;
    last = '';
    matches = undefined;
    key = crypto.randomUUID();
  };
  const edit = (e: Event) => { if (!writing && group && e.target === group.number && matches) invalidate(); };
  const observer = new MutationObserver(schedule);
  observer.observe(document.documentElement, {
    childList: true, subtree: true, attributes: true,
    attributeFilter: ['type', 'name', 'id', 'autocomplete', 'disabled', 'readonly', 'aria-label', 'hidden', 'style', 'class'],
  });
  browser.runtime.onMessage.addListener(probe);
  browser.runtime.onConnect.addListener(onConnect);
  document.addEventListener('input', edit, true);
  window.addEventListener('scroll', schedule, true);
  window.addEventListener('resize', schedule);
  window.addEventListener('pagehide', leave);
  window.addEventListener('pageshow', invalidate);
  window.addEventListener('popstate', invalidate);
  window.addEventListener('hashchange', invalidate);
  scan();
  return () => {
    clearTimeout(timer);
    observer.disconnect();
    browser.runtime.onMessage.removeListener(probe);
    browser.runtime.onConnect.removeListener(onConnect);
    document.removeEventListener('input', edit, true);
    window.removeEventListener('scroll', schedule, true);
    window.removeEventListener('resize', schedule);
    window.removeEventListener('pagehide', leave);
    window.removeEventListener('pageshow', invalidate);
    window.removeEventListener('popstate', invalidate);
    window.removeEventListener('hashchange', invalidate);
  };
}
