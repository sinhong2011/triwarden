import { createSignal, For, onCleanup, onMount, Show } from 'solid-js';
import { browser } from 'wxt/browser';
import type { Row } from '../../lib/protocol';
import { replyErrorMessage } from '../../lib/bridge-status';
import { t } from '../../lib/i18n';
import { send } from '../../lib/send';
import { providerName } from '../../lib/sign-in-with';
import { AppMark } from './AppMark';

/**
 * The page's own "Save login?" card, top right like 1Password and Bitwarden, so a sign-up or a new password is not
 * missed in the menu bar. It shows what the app is holding for this tab's login (the same entries as the bell), so it
 * comes back after the page navigates or reloads until answered. Top frame only. The app is asked only when the
 * background says a login waits in this tab (it pings after any save), never on every page load.
 */
const chevron = (
  <svg viewBox="0 0 16 16" width="10" height="10" aria-hidden="true">
    <path d="M4 6l4 4 4-4" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" />
  </svg>
);

export default function SavePrompt() {
  const [row, setRow] = createSignal<Row | null>(null);
  /** The site the login was typed on (an iframe's or the page before a redirect), from the background. */
  const [site, setSite] = createSignal('');
  /** Saved: the card says so and goes. */
  const [done, setDone] = createSignal<string | null>(null);
  /** Failed: said under the question, with Save / Not Now still there to try again or let it go. */
  const [error, setError] = createSignal<string | null>(null);
  const [busy, setBusy] = createSignal(false);
  /** More than one unlocked account: where a new login can go, and the one picked here (else the one the app named). */
  const [accounts, setAccounts] = createSignal<Row[]>([]);
  const [chosen, setChosen] = createSignal<Row | null>(null);
  const [canChooseFolder, setCanChooseFolder] = createSignal(false);
  const [folders, setFolders] = createSignal<Row[] | null>(null);
  const [folder, setFolder] = createSignal<Row | null>(null);
  const [picking, setPicking] = createSignal<'account' | 'folder' | null>(null);
  const [active, setActive] = createSignal(-1);
  const choices = () => picking() === 'folder' ? folders() ?? [] : accounts();
  const selected = (a: Row) => picking() === 'folder'
    ? a.id === (folder()?.id ?? '')
    : chosen() ? a.id === chosen()?.id : a.name === row()?.account;
  /** Closed with × or Escape on this page: stays in the app's bell, not shown again here until something new waits. */
  const hidden = new Set<string>();
  let asking = 0;
  let canReportShown = false;
  let shown: string | undefined;
  let promptEl: HTMLDivElement | undefined;
  let listEl: HTMLDivElement | undefined;

  function resetFolder() {
    setFolder(null);
    setFolders(null);
    setPicking(null);
  }

  function reportShown() {
    const id = row()?.id;
    if (!canReportShown || !id || id === shown || !promptEl?.isConnected || document.hidden) return;
    shown = id;
    void send({ command: 'pending', query: id, field: 'shown' });
  }

  async function check() {
    const mine = ++asking;
    const url = (await browser.runtime.sendMessage({ ask: 'saves' }).catch(() => null)) as string | null;
    const reply = url ? await send({ command: 'pending' }) : null;
    if (mine !== asking) return;
    const next = (reply?.ok ? (reply.rows ?? []) : []).filter((r) => !hidden.has(r.id)).at(-1) ?? null;
    if (next?.id !== row()?.id) {
      setDone(null);
      setError(null);
      setChosen(null);
      resetFolder();
    }
    setCanChooseFolder(reply?.canChooseFolder === true);
    setAccounts(reply?.ok ? (reply.accounts ?? []) : []);
    // The picked account was locked meanwhile: back to the one the app names, instead of a Save that keeps failing.
    if (chosen() && !accounts().some((a) => a.id === chosen()?.id)) {
      setChosen(null);
      resetFolder();
    }
    if (url) setSite(new URL(url).hostname);
    setRow(next);
    canReportShown = reply?.canReportShown === true;
    reportShown();
  }

  async function answer(r: Row, save: boolean) {
    if (busy()) return;
    setBusy(true);
    const account = save ? chosen()?.id : undefined;
    const target = save ? folder()?.id : undefined;
    const reply = await send({
      command: 'pending', query: r.id, field: save ? 'save' : 'never',
      ...(account && { account }), ...(target && { folder: target }),
    });
    setBusy(false);
    if (row()?.id !== r.id) return;
    if (!reply.ok) {
      if (reply.code === 'save_folder') {
        resetFolder();
        return setError(t('save.folderUnavailable'));
      }
      if (reply.code === 'save_account') {
        setChosen(null);
        resetFolder();
        return setError(t('save.accountUnavailable'));
      }
      return setError(replyErrorMessage(reply));
    }
    hidden.add(r.id);
    if (save) {
      const to = folder()?.name ?? chosen()?.name ?? r.account;
      setDone(r.name && !r.provider ? t('save.updated') : to ? t('save.savedTo', to) : t('save.saved'));
      setTimeout(() => void check(), 1600);
    } else void check();
  }

  /** A new login can go to another unlocked account; an update stays in the account that has the login. */
  const canPick = (r: Row) => !r.name && (accounts().length > 1 || accounts().some((a) => a.name !== r.account));
  const pick = (a: Row) => {
    if (picking() === 'folder') setFolder(a.id ? a : null);
    else if (!selected(a)) {
      setChosen(a);
      resetFolder();
    }
    setError(null);
    setPicking(null);
  };
  const openPicker = async (kind: 'account' | 'folder') => {
    if (picking() === kind) return setPicking(null);
    const id = row()?.id;
    if (!id) return;
    setError(null);
    setPicking(kind);
    if (kind === 'folder' && !folders()) {
      const account = chosen()?.id;
      setBusy(true);
      const reply = await send({ command: 'pending', query: id, field: 'folders', ...(account && { account }) });
      setBusy(false);
      if (row()?.id !== id || picking() !== kind) return;
      if (!reply.ok) {
        setPicking(null);
        if (reply.code === 'save_account') return setError(t('save.accountUnavailable'));
        return setError(replyErrorMessage(reply));
      }
      setFolders([{ id: '', name: t('save.noFolder') }, ...(reply.rows ?? [])]);
    }
    setActive(Math.max(0, choices().findIndex(selected)));
    listEl?.children[active()]?.scrollIntoView?.({ block: 'nearest' });
  };
  const pickerKeys = (e: KeyboardEvent, kind: 'account' | 'folder') => {
    if (picking() !== kind) {
      if (e.key === 'ArrowDown') {
        e.preventDefault();
        void openPicker(kind);
      }
      return;
    }
    const list = choices();
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      e.preventDefault();
      setActive((i) => (e.key === 'ArrowDown' ? Math.min(i + 1, list.length - 1) : Math.max(i - 1, 0)));
      listEl?.children[active()]?.scrollIntoView?.({ block: 'nearest' });
    } else if (e.key === 'Enter' && list[active()]) {
      e.preventDefault();
      pick(list[active()]!);
    }
  };

  const close = (r: Row) => {
    hidden.add(r.id);
    setRow(null);
  };

  onMount(() => {
    void check();
    const asked = (message: unknown) => {
      if ((message as { trigger?: string } | null)?.trigger === 'saves') void check();
      return false;
    };
    const keys = (e: KeyboardEvent) => {
      const r = row();
      if (e.key !== 'Escape' || !r) return;
      if (picking()) setPicking(null);
      else close(r);
    };
    // A click outside closes the account menu, as with the email menu.
    const outside = (e: MouseEvent) => {
      if (picking() && promptEl && !e.composedPath().includes((promptEl.getRootNode() as ShadowRoot).host)) setPicking(null);
    };
    browser.runtime.onMessage.addListener(asked);
    document.addEventListener('visibilitychange', reportShown);
    document.addEventListener('keydown', keys, true);
    document.addEventListener('mousedown', outside, true);
    onCleanup(() => {
      browser.runtime.onMessage.removeListener(asked);
      document.removeEventListener('visibilitychange', reportShown);
      document.removeEventListener('keydown', keys, true);
      document.removeEventListener('mousedown', outside, true);
    });
  });

  return (
    <Show when={row()}>
      {(r) => (
        <div
          ref={(el) => {
            promptEl = el;
          }}
          class="save-prompt"
          role="region"
          aria-label={t('save.dialog')}
        >
          <div class="save-card" dir="auto">
            <AppMark size={28} />
            {/* Announced when it appears or changes, without taking focus from the page. */}
            <div class="save-text" role="status" aria-live="polite">
              <Show when={!done()} fallback={<span class="save-title">{done()}</span>}>
                <span class="save-title">
                  {r().provider
                    ? t('save.rememberSignIn', providerName(r().provider!))
                    : r().name
                      ? t('save.updateFor', r().name)
                      : t('save.saveFor', site() || location.hostname)}
                </span>
                {/* A sign-in method has no username of its own: the email is shown when the person picked one. */}
                <Show when={r().provider ? r().detail : (r().detail || t('save.noUsername'))}>
                  {(detail) => <span class="save-detail">{detail()}</span>}
                </Show>
                <Show when={r().account}>
                  {(a) => (
                    <Show
                      when={canPick(r())}
                      fallback={<span class="save-detail">{t('save.toAccount', a())}</span>}
                    >
                      <button
                        type="button"
                        class="save-detail save-account"
                        aria-haspopup="menu"
                        aria-expanded={picking() === 'account'}
                        aria-activedescendant={picking() === 'account' ? `save-option-${active()}` : undefined}
                        disabled={busy()}
                        on:click={() => void openPicker('account')}
                        on:keydown={(e) => pickerKeys(e, 'account')}
                      >
                        <span class="save-account-name">{t('save.toAccount', chosen()?.name ?? a())}</span>
                        {chevron}
                      </button>
                    </Show>
                  )}
                </Show>
                <Show when={canChooseFolder() && !r().name}>
                  <button
                    type="button"
                    class="save-detail save-account save-folder"
                    aria-haspopup="menu"
                    aria-expanded={picking() === 'folder'}
                    aria-activedescendant={picking() === 'folder' && folders() ? `save-option-${active()}` : undefined}
                    disabled={busy()}
                    on:click={() => void openPicker('folder')}
                    on:keydown={(e) => pickerKeys(e, 'folder')}
                  >
                    <span class="save-account-name">{t('save.folder', folder()?.name ?? t('save.noFolder'))}</span>
                    {chevron}
                  </button>
                </Show>
                <Show when={error()}>
                  <span class="save-error">{error()}</span>
                </Show>
              </Show>
            </div>
            <button
              type="button"
              class="bridge-banner-dismiss"
              aria-label={t('save.close')}
              title={t('save.close')}
              on:click={() => close(r())}
            >
              ×
            </button>
          </div>
          <Show when={picking() && !done() && choices().length}>
            <div
              class="menu save-accounts"
              role="menu"
              aria-label={t(picking() === 'folder' ? 'save.chooseFolder' : 'save.chooseAccount')}
              on:mousedown={(e) => e.preventDefault()}
            >
              <div class="group">{t(picking() === 'folder' ? 'save.chooseFolder' : 'save.chooseAccount')}</div>
              <div class="list" ref={listEl}>
                <For each={choices()}>
                  {(a, i) => (
                    <div
                      id={`save-option-${i()}`}
                      class="row"
                      role="menuitemradio"
                      aria-checked={selected(a)}
                      data-active={i() === active()}
                      onMouseEnter={() => setActive(i())}
                      on:click={() => pick(a)}
                    >
                      <span class="text">
                        <span class="name" dir="auto">
                          {a.name}
                        </span>
                      </span>
                    </div>
                  )}
                </For>
              </div>
            </div>
          </Show>
          <Show when={!done()}>
            <div class="save-actions">
              <button type="button" class="save-later" disabled={busy()} on:click={() => void answer(r(), false)}>
                {t('save.notNow')}
              </button>
              <button type="button" class="save-go" disabled={busy()} on:click={() => void answer(r(), true)}>
                {r().name && !r().provider ? t('save.update') : t('save.save')}
              </button>
            </div>
          </Show>
        </div>
      )}
    </Show>
  );
}
