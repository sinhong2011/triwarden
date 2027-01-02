// Relays page requests to the Triwarden app (Safari: the extension's native handler; Chrome and Firefox: the
// bundled `tw` native-messaging host). The app decides everything: what matches, Touch ID, saving.
import { browser, type Browser } from 'wxt/browser';
import { replyErrorMessage } from '../lib/bridge-status';
import { t } from '../lib/i18n';
import { cardActions, cardLabel, cardRequest, type CardMenu, type CardPick } from '../lib/card-requests';
import { relayFrame } from '../lib/card-frame-bridge';
import { canFillPassword, CARD_COMMANDS, COMMANDS, type CardAction, type Reply, type Row } from '../lib/protocol';
import { vaultFillInOverlay } from '../lib/runtime';
import { arrive, idpSite, isProvider, providerFromUrl, stage, take, visit, type Attempt } from '../lib/sign-in-with';

const HOST = 'io.github.sinhong2011.triwarden';

/**
 * Tabs with a login waiting to be saved → the address of the frame that typed it. The page's save card asks the app
 * only in these tabs (not on every page load), and asks for that address, so a login typed in another site's iframe
 * or before a redirect (login.example.com → example.com) is still found. Session storage outlives the service
 * worker; a browser without it falls back to memory.
 */
const SAVES = 'saveTabs';
let savesInMemory: Record<string, string> = {};
async function saveTabs(): Promise<Record<string, string>> {
  try {
    return ((await browser.storage.session.get(SAVES))[SAVES] as Record<string, string> | undefined) ?? {};
  } catch {
    return savesInMemory;
  }
}
async function setSaveTab(tab: number, url: string | null): Promise<void> {
  const tabs = { ...(await saveTabs()) };
  if (url) tabs[tab] = url;
  else delete tabs[tab];
  savesInMemory = tabs;
  try {
    await browser.storage.session.set({ [SAVES]: tabs });
  } catch {
    // Kept in memory only.
  }
}

// One opaque ID per tab, including its frames and redirects. Never accept an
// ID from a content script or reuse a tab number after the browser restarts.
const saveScopes = new Map<number, Promise<string>>();
const scopeKey = (tab: number) => `saveScope.${tab}`;
function saveScope(tab: number): Promise<string> {
  const previous = saveScopes.get(tab);
  if (previous) return previous;
  const current = (async () => {
    const key = scopeKey(tab);
    const id = crypto.randomUUID();
    try {
      const saved = (await browser.storage.session.get(key))[key];
      if (typeof saved === 'string') return saved;
      await browser.storage.session.set({ [key]: id });
    } catch {
      // Safari versions without session storage retain it for this worker.
    }
    return id;
  })();
  saveScopes.set(tab, current);
  return current;
}

/** The top frame's address. Asked of the page itself: the `tabs` permission (every tab's address) is not needed. */
const pageUrl = async (tabId: number): Promise<string | undefined> => {
  try {
    const url = await browser.tabs.sendMessage(tabId, { ask: 'url' }, { frameId: 0 });
    return typeof url === 'string' && /^https?:/.test(url) ? url : undefined;
  } catch {
    return undefined; // no content script here (browser pages, the web store, a tab still loading)
  }
};

/**
 * Sign-in-with attempts (see lib/sign-in-with.ts): a button click, the provider page, the return. Session storage like
 * the saves above; changes are queued so two frames asking at once cannot both take the same attempt.
 */
const ATTEMPTS = 'signIns';
let attemptsInMemory: Attempt[] = [];
let queue: Promise<unknown> = Promise.resolve();
const queued = <T>(job: () => Promise<T>): Promise<T> => {
  const run = queue.then(job);
  queue = run.catch(() => {});
  return run;
};
async function attempts(): Promise<Attempt[]> {
  try {
    return ((await browser.storage.session.get(ATTEMPTS))[ATTEMPTS] as Attempt[] | undefined) ?? [];
  } catch {
    return attemptsInMemory;
  }
}
async function setAttempts(list: Attempt[]): Promise<void> {
  attemptsInMemory = list;
  try {
    await browser.storage.session.set({ [ATTEMPTS]: list });
  } catch {
    // Kept in memory only.
  }
}
const hostOf = (url?: string): string | null => {
  try {
    return url && /^https?:/.test(url) ? new URL(url).hostname : null;
  } catch {
    return null;
  }
};

/** Every address here is the browser's (sender.url, or the top frame's own answer), never a value the page sent. */
function handleSignIn(message: { signIn?: string; provider?: unknown; email?: unknown }, sender: Browser.runtime.MessageSender): Promise<unknown> {
  const tab = sender.tab?.id;
  const top = sender.frameId === 0;
  return queued(async () => {
    const now = Date.now();
    const list = await attempts();
    if (message.signIn === 'stage' && isProvider(message.provider) && tab != null) {
      const site = hostOf(top ? sender.url : await pageUrl(tab));
      if (site) await setAttempts(stage(list, site, message.provider, now));
    } else if (message.signIn === 'visit' && sender.url) {
      const page = new URL(sender.url);
      const flow = idpSite(page);
      const provider = flow?.provider ?? providerFromUrl(page);
      const email = typeof message.email === 'string' && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(message.email) ? message.email.slice(0, 254) : undefined;
      if (provider) await setAttempts(visit(list, flow?.site, provider, email, now));
    } else if (message.signIn === 'arrive' && top) {
      const host = hostOf(sender.url);
      if (host && list.length) await setAttempts(arrive(list, host, now));
    } else if (message.signIn === 'take' && top) {
      const host = hostOf(sender.url);
      const [hit, rest] = host ? take(list, host, now, (message as { fresh?: unknown }).fresh === true) : [undefined, list];
      if (hit) await setAttempts(rest);
      return hit ? { provider: hit.provider, email: hit.email } : null;
    }
    return null;
  });
}

export default defineBackground(() => {
  // Right-click menu, like the password managers': Triwarden > Autofill login / Copy username / Copy password / Copy
  // verification code > one entry per login of the page's site. Chrome has no "menu is about to show" event, so the
  // entries are built ahead for the active tab (when it changes or finishes loading) from a names-only `match`: no
  // Touch ID until an entry is picked. Only a recognized checkout asks the app for masked cards.
  const refreshMenu = browser.contextMenus ? setUpContextMenu() : undefined;

  // The fill shortcut: Chromium/Firefox open the vault overlay. Safari leaves pick/fill to system AutoFill.
  browser.commands.onCommand.addListener(async (command, tab) => {
    if (command !== 'fill-login') return;
    if (import.meta.env.BROWSER === 'safari') return;
    const id = tab?.id ?? (await browser.tabs.query({ active: true, currentWindow: true }))[0]?.id;
    if (id != null) await browser.tabs.sendMessage(id, { trigger: 'fill' }).catch(() => {});
  });

  browser.tabs.onRemoved.addListener((tab) => {
    const current = saveScopes.get(tab);
    saveScopes.delete(tab);
    void queued(async () => {
      await current;
      await setSaveTab(tab, null);
      try { await browser.storage.session.remove(scopeKey(tab)); } catch { /* memory only */ }
    });
  });

  browser.runtime.onMessage.addListener((message, sender, sendResponse) => {
    const tab = sender.tab?.id;
    if (message?.cardReport || message?.cardProbe || message?.cardDelivery) {
      void relayFrame(message, sender).then(sendResponse, () => sendResponse(false));
      return true;
    }
    if (message?.cardsChanged && sender.frameId === 0 && sender.tab?.active) {
      refreshMenu?.();
      return false;
    }
    // The save card: is a login waiting in this tab? Answers the address it was typed on, or null.
    if (message?.ask === 'saves' && tab != null) {
      void saveTabs().then((tabs) => sendResponse(tabs[tab] ?? null));
      return true;
    }
    if (message?.signIn && tab != null) {
      void handleSignIn(message, sender).then(sendResponse, () => sendResponse(null));
      return true;
    }
    if (!message || !COMMANDS.has(message.command) || !sender.tab || tab == null) return false;
    if (CARD_COMMANDS.some((c) => c === message.command)) {
      const request = cardRequest(message, tab, sender.frameId, sender.url, sender.tab.incognito);
      if (!request) {
        sendResponse({ ok: false, code: 'card_changed' });
        return false;
      }
      void Promise.resolve(browser.runtime.sendNativeMessage(HOST, request)).then(
        (reply) => sendResponse(reply ?? { ok: false, error: t('noAnswer') }),
        () => sendResponse({ ok: false, error: t('unavailable') }),
      );
      return true;
    }
    // The page URL comes from the browser, not from the page, so a frame can't claim another site.
    const own = sender.url ?? sender.tab.url;
    void (async () => {
      // The save card asks about the login of this tab, where it was typed (which this browser recorded).
      let url = message.command === 'pending' ? ((await saveTabs())[tab] ?? own) : own;
      // Returning from a provider usually lands on a callback address carrying a one-time code: only the site goes on.
      if (message.command === 'save' && message.provider && url) url = `${new URL(url).origin}/`;
      const scope = message.command === 'save' || message.command === 'pending' ? await saveScope(tab) : undefined;
      const reply = (await Promise.resolve(browser.runtime.sendNativeMessage(HOST, { ...message, url, saveScope: scope }))) as
        | Reply
        | undefined;
      sendResponse(reply ?? { ok: false, error: t('noAnswer') });
      if (message.command === 'save' && reply?.value === 'pending' && own) {
        // A login now waits to be saved: the tab's top frame shows the card, whichever frame typed it.
        await queued(() => setSaveTab(tab, own));
        browser.tabs.sendMessage(tab, { trigger: 'saves' }, { frameId: 0 }).catch(() => {});
      } else if (message.command === 'save' && reply?.ok && reply.value === 'unchanged') {
        // The user corrected a typo. Re-read this tab's remaining offers so
        // a still-open card cannot submit the previous attempt.
        if ((await saveTabs())[tab]) browser.tabs.sendMessage(tab, { trigger: 'saves' }, { frameId: 0 }).catch(() => {});
      } else if (message.command === 'pending' && !message.query && reply?.ok && !reply.rows?.length) {
        await queued(async () => {
          if ((await saveTabs())[tab] === url) await setSaveTab(tab, null);
        });
      }
    })()
      .catch((error: unknown) =>
        sendResponse({ ok: false, error: String((error as Error)?.message ?? error) }),
      );
    return true; // async response
  });
});

const actionDefs = [
  { id: 'fill', titleKey: 'ctx.autofill', field: undefined, accepts: canFillPassword },
  { id: 'username', titleKey: 'ctx.copyUsername', field: 'username', accepts: (row: Row) => !!row.detail },
  { id: 'password', titleKey: 'ctx.copyPassword', field: 'password', accepts: canFillPassword },
  { id: 'totp', titleKey: 'ctx.copyTotp', field: 'totp', accepts: (row: Row) => !!row.totpPeriod },
] as const;

function setUpContextMenu() {
  let generation = 0;
  let timer: ReturnType<typeof setTimeout> | undefined;

  const label = (row: { name: string; detail?: string }) => {
    const text = row.detail ? `${row.name} (${row.detail})` : row.name;
    return text.replace(/&/g, '&&'); // a lone & marks a keyboard mnemonic in menu titles
  };

  async function rebuild(tabId: number) {
    const mine = ++generation;
    const [url, checkout] = await Promise.all([
      vaultFillInOverlay() ? pageUrl(tabId) : undefined,
      browser.tabs.sendMessage(tabId, { ask: 'cardMenu' }, { frameId: 0 }).catch(() => null) as Promise<CardMenu | null>,
    ]);
    if (mine !== generation) return;
    let logins: Row[] = [];
    let problem = '';
    if (url) {
      try {
        const reply = (await browser.runtime.sendNativeMessage(HOST, {
          command: 'match', url, includePasskeys: true, includeCodeOnly: true, silent: true,
        })) as Reply | undefined;
        if (reply?.ok) logins = (reply.rows ?? []).filter((r) => !r.provider);
        else problem = replyErrorMessage(reply);
      } catch (error) {
        problem = String((error as Error)?.message ?? error);
      }
    }
    if (mine !== generation) return;
    await browser.contextMenus.removeAll();
    const hasCards = checkout?.cards?.length;
    if (mine !== generation || (!url && !hasCards)) return;

    browser.contextMenus.create({ id: 'root', title: t('extName'), contexts: ['all'] });
    if (checkout && hasCards) {
      browser.contextMenus.create({ id: 'cards', parentId: 'root', title: t('cards.title'), contexts: ['all'] });
      for (const card of checkout.cards) {
        const parentId = `cards:${card.id}`;
        const title = cardLabel(card) + (card.expired ? ` · ${t('cards.expired')}` : '') +
          (card.lastUsed ? ` · ${t('cards.lastUsed')}` : '');
        browser.contextMenus.create({ id: parentId, title, parentId: 'cards', contexts: ['all'] });
        for (const [action, key] of Object.entries(cardActions)) {
          if ((action === 'expiry' && !card.hasExpiry) || (action === 'cvv' && !card.hasCode)) continue;
          const id = `card:${checkout.page}:${action}:${card.id}`;
          browser.contextMenus.create({ id, title: t(key), parentId, contexts: ['all'] });
        }
      }
      if (!logins.length) return;
    }
    const empty = (parentId: string, title: string) =>
      browser.contextMenus.create({ id: `${parentId}:none`, parentId, title, enabled: false, contexts: ['all'] });
    if (problem || !logins.length) {
      empty('root', problem ? problem.slice(0, 60) : t('overlay.noLoginsShort'));
      return;
    }
    const passkeys = logins.some((row) => row.passkey);
    for (const action of actionDefs) {
      const rows = logins.filter(action.accepts);
      if (!rows.length && (passkeys || action.id !== 'totp')) continue;
      const title = t(passkeys && action.id === 'fill' ? 'gen.fillPassword' : action.titleKey);
      browser.contextMenus.create({ id: action.id, parentId: 'root', title, contexts: ['all'] });
      if (!rows.length) empty(action.id, t('overlay.noLoginHasCode'));
      for (const login of rows) {
        browser.contextMenus.create({ id: `${action.id}:${login.id}`, parentId: action.id, title: label(login), contexts: ['all'] });
      }
    }
    if (passkeys) empty('root', t('overlay.usePasskey'));
  }

  const schedule = () => {
    clearTimeout(timer);
    timer = setTimeout(async () => {
      const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
      if (tab?.id != null) void rebuild(tab.id);
    }, 250);
  };
  browser.tabs.onActivated.addListener(schedule);
  browser.tabs.onUpdated.addListener((_id, change, tab) => {
    if (change.url || change.status === 'loading') {
      void browser.tabs.sendMessage(_id, { trigger: 'resetCards' }, { frameId: 0 }).catch(() => {});
    }
    if (change.status === 'complete' && tab.active) schedule();
  });
  browser.runtime.onInstalled.addListener(schedule);
  browser.runtime.onStartup.addListener(schedule);

  browser.contextMenus.onClicked.addListener((info, tab) => {
    const [actionId, ...rest] = String(info.menuItemId).split(':');
    if (actionId === 'card') {
      const [page, action, ...parts] = rest;
      if (tab?.id == null || !page || !action || !Object.hasOwn(cardActions, action)) return;
      const pick: CardPick = { trigger: 'card', page, action: action as CardAction, id: parts.join(':'), frame: info.frameId };
      void browser.tabs.sendMessage(tab.id, pick, { frameId: 0 }).catch(() => {});
      return;
    }
    const loginId = rest.join(':');
    const action = actionDefs.find((a) => a.id === actionId);
    if (!action || !loginId || loginId === 'none' || tab?.id == null) return;
    if (!action.field) {
      // On a field only its own frame answers; elsewhere every frame hears it and the one with a form fills.
      const frameId = info.editable ? (info as { frameId?: number }).frameId : undefined;
      browser.tabs
        .sendMessage(tab.id, { trigger: 'fill', row: loginId }, frameId != null ? { frameId } : undefined)
        .catch(() => {});
      return;
    }
    // Copying is the app's job: the value goes to the clipboard from there and never passes through the extension.
    const url = info.pageUrl ?? tab.url;
    const tabId = tab.id;
    void Promise.resolve(browser.runtime.sendNativeMessage(HOST, { command: 'copy', query: loginId, field: action.field, url }))
      .then((answer) => {
        const reply = answer as Reply | undefined;
        if (reply?.code === 'login_unavailable') {
          schedule();
          return browser.tabs.sendMessage(tabId, { trigger: 'login-unavailable', note: replyErrorMessage(reply) }, { frameId: 0 });
        }
      }).catch(() => {});
  });
  return schedule;
}
