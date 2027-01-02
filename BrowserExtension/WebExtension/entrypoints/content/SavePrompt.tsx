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
const Chevron = () => (
  <svg viewBox="0 0 16 16" width="10" height="10" aria-hidden="true">
    <path d="M4 6l4 4 4-4" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" />
  </svg>
);

type Picker = 'account' | 'folder' | 'login';

export default function SavePrompt() {
  const [row, setRow] = createSignal<Row | null>(null);
  /** The site the login was typed on (an iframe's or the page before a redirect), from the background. */
  const [site, setSite] = createSignal('');
  /** Saved: the card says so and goes. */
  const [done, setDone] = createSignal<string | null>(null);
  /** Failed: said under the question, with Save / Discard still there to try again or let it go. */
  const [error, setError] = createSignal<string | null>(null);
  const [busy, setBusy] = createSignal<'answer' | 'folders' | null>(null);
  // Only a deliberate choice can turn an ambiguous offer into an update or a new login.
  const [loginChoice, setLoginChoice] = createSignal<string>();
  const [loginError, setLoginError] = createSignal<string | null>(null);
  const needsChoice = () => row()?.loginChoices !== undefined || !!loginError();
  const selectedLogin = () => row()?.loginChoices?.find((login) => login.id && login.id === loginChoice());
  const newLogin = () => needsChoice() ? loginChoice() === '' : !row()?.name;
  /** A new login goes to the destination in the app until the person picks another. */
  const [accounts, setAccounts] = createSignal<Row[]>([]);
  const [chosen, setChosen] = createSignal<Row | null>(null);
  const accountID = () => chosen()?.id ?? row()?.accountID;
  const accountName = () => accounts().find((a) => a.id === accountID())?.name ?? chosen()?.name ?? row()?.account;
  const [canChooseFolder, setCanChooseFolder] = createSignal(false);
  const [folders, setFolders] = createSignal<Row[] | null>(null);
  /** Undefined keeps a pending destination. An empty ID explicitly clears it. */
  const [folder, setFolder] = createSignal<string>();
  const [staleFolder, setStaleFolder] = createSignal(false);
  const canSave = () => !busy() && (newLogin() ? !staleFolder() : !needsChoice() || !!selectedLogin());
  const folderID = () => folder() ?? row()?.folderID ?? '';
  const folderName = () => folderID()
    ? folders()?.find((f) => f.id === folderID())?.name ?? t('save.previousFolder')
    : t('save.noFolder');
  const [picking, setPicking] = createSignal<Picker | null>(null);
  const [active, setActive] = createSignal(-1);
  const choices = (): Row[] => {
    if (picking() === 'login') return [...(row()?.loginChoices ?? []), { id: '', name: t('save.asNew') }];
    return picking() === 'folder' ? folders() ?? [] : accounts();
  };
  const pickerLabel = () => t(picking() === 'login' ? 'save.chooseLogin' : picking() === 'folder' ? 'save.chooseFolder' : 'save.chooseAccount');
  const selectedAccount = (a: Row) => accountID() ? a.id === accountID() : a.name === row()?.account;
  const selected = (a: Row) => {
    if (picking() === 'login') return a.id === loginChoice();
    return picking() === 'folder' ? a.id === folderID() : selectedAccount(a);
  };
  /** Closed with × or Escape on this page: stays in the app's bell, not shown again here until something new waits. */
  const hidden = new Set<string>();
  let asking = 0;
  let disposed = false;
  let nextOfferTimer: ReturnType<typeof setTimeout> | undefined;
  let canReportShown = false;
  let shown: string | undefined;
  let promptEl: HTMLDivElement | undefined;
  let listEl: HTMLDivElement | undefined;
  let loginButton: HTMLButtonElement | undefined;

  function closePicker() {
    if (picking() === 'login') loginButton?.focus();
    setPicking(null);
  }

  function resetFolder(id?: string) {
    setFolder(id);
    setStaleFolder(false);
    setFolders(null);
    setPicking(null);
  }

  // Another tab, the bell or the menu bar answered this offer. Retire only that
  // card, even if checking for the next one fails or returns a stale list.
  function gone(id: string) {
    if (row()?.id !== id || busy() || done()) return;
    hidden.add(id);
    setRow(null);
    void check();
  }

  function reportShown() {
    const id = row()?.id;
    if (!canReportShown || !id || id === shown || !promptEl?.isConnected || document.hidden) return;
    shown = id;
    void send({ command: 'pending', query: id, field: 'shown' }).then((reply) => {
      if (reply.code === 'save_gone') gone(id);
    });
  }

  function onVisibilityChange() {
    const id = row()?.id;
    if (document.hidden || !id || done() || busy()) return;
    // The first visible acknowledgement already checks whether this ID still exists.
    if (canReportShown && shown !== id) reportShown();
    else void check(id);
  }

  async function check(retryID?: string) {
    if (disposed || busy() === 'answer') return;
    const mine = ++asking;
    const url = (await browser.runtime.sendMessage({ ask: 'saves' }).catch(() => null)) as string | null;
    if (mine !== asking) return;
    const reply = url ? await send({ command: 'pending' }) : null;
    if (mine !== asking || reply?.code === 'save_busy' || (retryID && (row()?.id !== retryID || !reply?.ok))) return;
    const offers = (reply?.ok ? reply.rows ?? [] : []).filter((r) => !hidden.has(r.id));
    const next = offers.find((r) => r.id === retryID) ?? offers.at(-1) ?? null;
    if (next?.id !== row()?.id) {
      setDone(null);
      setError(null);
      setChosen(null);
      setLoginChoice(next?.loginChoice);
      setLoginError(null);
      resetFolder();
    } else if (!chosen() && next?.accountID !== row()?.accountID) {
      // Another card retried this login in a different vault. Its folders
      // require their own approval, even when this is still the same offer.
      resetFolder();
    }
    // If the selected account locks, never switch to the remaining login or Save as New.
    // Older native hosts may strip the new fields on a retry.
    if (next && !next.loginChoices && (loginChoice() !== undefined || (next.id === row()?.id && needsChoice()))) {
      setLoginChoice(undefined);
      setLoginError(t('save.openTriwarden'));
      setPicking(null);
    } else if (next?.loginChoices && loginChoice() && !next.loginChoices.some((a) => a.id === loginChoice())) {
      setLoginChoice(undefined);
      setLoginError(t('save.loginUnavailable'));
      setPicking(null);
    }
    setCanChooseFolder(reply?.canChooseFolder === true);
    // A locked account can disappear before a folder lookup. The app omits the list if
    // only the original destination remains. Keep that one option for an explicit switch.
    const remaining = chosen() && next?.accountID !== chosen()?.id
      ? accounts().filter((a) => a.id === next?.accountID) : [];
    setAccounts(reply?.ok ? (reply.accounts ?? remaining) : []);
    if (url) setSite(new URL(url).hostname);
    setRow(next);
    // Never redirect a failed save to a different unlocked account.
    if (next && newLogin() && accounts().length && accountID() && !accounts().some(selectedAccount)) {
      setFolders(null);
      setPicking(null);
      setError(t('save.accountUnavailable'));
    }
    canReportShown = reply?.canReportShown === true;
    reportShown();
  }

  async function answer(r: Row, save: boolean) {
    if (busy() || (save && !canSave())) return;
    ++asking; // An earlier visibility refresh must not remove the card mid-write.
    setBusy('answer');
    setPicking(null);
    // Pin the visible destination, even if another tab has since retried the same login.
    const choice = save && r.loginChoices ? loginChoice() : undefined;
    const creating = save && newLogin();
    const account = creating ? accountID() : undefined;
    // On an ID-aware card even "No folder" is a choice. Omission would reuse
    // a folder picked in another tab since this card appeared.
    const target = creating && canChooseFolder() ? (r.accountID ? folderID() : folder()) : undefined;
    const to = [accountName(), folderID() && folderName()].filter(Boolean).join(' › ');
    const reply = await send({
      command: 'pending', query: r.id, field: save ? 'save' : 'never',
      ...(choice !== undefined && { loginChoice: choice }),
      ...(account && { account }), ...(target !== undefined && { folder: target }),
    });
    setBusy(null);
    if (disposed || row()?.id !== r.id) return;
    if (!reply.ok) {
      if (reply.code === 'save_gone') return gone(r.id);
      if (reply.code === 'save_login') {
        setLoginChoice(undefined);
        setError(null);
        setLoginError(t('save.loginUnavailable'));
        await check(r.id);
        if (row()?.id === r.id && !row()?.loginChoices) setLoginError(reply.error || t('save.openTriwarden'));
        return;
      } else if (reply.code === 'save_folder') {
        setFolders(null);
        setStaleFolder(true);
        setError(null);
      } else if (reply.code === 'save_account') {
        setFolders(null);
        setError(t('save.accountUnavailable'));
      } else if (reply.code === 'save_unconfirmed') {
        setError(t('save.unconfirmed'));
      } else setError(replyErrorMessage(reply));
      if (reply.code === 'save_account') await check(r.id);
      return;
    }
    hidden.add(r.id);
    if (save) {
      if (reply.value === 'saved_pending_sync') setDone(t('save.syncPending'));
      else setDone(!creating ? t(r.provider ? 'save.loginUpdated' : 'save.updated') : to ? t('save.savedTo', to) : t('save.saved'));
      clearTimeout(nextOfferTimer);
      nextOfferTimer = setTimeout(() => void check(), 1600);
    } else void check();
  }

  /** A new login can go to another unlocked account; an update stays in the account that has the login. */
  const canPick = () => newLogin() && accounts().some((a) => !selectedAccount(a));
  const pick = (a: Row) => {
    if (picking() === 'login') {
      setLoginChoice(a.id);
      setLoginError(null);
    } else if (picking() === 'folder') {
      setFolder(a.id);
      setStaleFolder(false);
    } else if (!selectedAccount(a)) {
      setChosen(a);
      resetFolder('');
    }
    setError(null);
    closePicker();
  };
  const openPicker = async (kind: Picker) => {
    if (busy()) return;
    if (picking() === kind) return setPicking(null);
    const id = row()?.id;
    if (!id) return;
    setError(null);
    setPicking(kind);
    if (kind === 'folder' && !folders()) {
      const account = accountID();
      setBusy('folders');
      const reply = await send({ command: 'pending', query: id, field: 'folders', ...(account && { account }) });
      setBusy(null);
      if (reply.code === 'save_gone') return gone(id);
      if (row()?.id !== id || picking() !== kind) return;
      if (!reply.ok) {
        setPicking(null);
        if (reply.code === 'save_account') {
          setError(t('save.accountUnavailable'));
          return check(id);
        }
        return setError(replyErrorMessage(reply));
      }
      const list = [{ id: '', name: t('save.noFolder') }, ...(reply.rows ?? [])];
      setFolders(list);
      setStaleFolder(!list.some(selected));
    }
    setActive(Math.max(0, choices().findIndex(selected)));
    if (kind === 'login') listEl?.focus();
    listEl?.children[active()]?.scrollIntoView?.({ block: 'nearest' });
  };
  const pickerKeys = (e: KeyboardEvent, kind: Picker) => {
    if (e.key === 'Tab') return closePicker();
    if (busy()) return;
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
    } else if ((e.key === 'Enter' || e.key === ' ') && list[active()]) {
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
      if (picking()) closePicker();
      else close(r);
    };
    // A click outside closes the account menu, as with the email menu.
    const outside = (e: MouseEvent) => {
      if (picking() && promptEl && !e.composedPath().includes((promptEl.getRootNode() as ShadowRoot).host)) setPicking(null);
    };
    browser.runtime.onMessage.addListener(asked);
    document.addEventListener('visibilitychange', onVisibilityChange);
    document.addEventListener('keydown', keys, true);
    document.addEventListener('mousedown', outside, true);
    onCleanup(() => {
      disposed = true;
      ++asking;
      clearTimeout(nextOfferTimer);
      browser.runtime.onMessage.removeListener(asked);
      document.removeEventListener('visibilitychange', onVisibilityChange);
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
                    : r().loginChoices && !newLogin()
                      ? t('save.chooseLoginFor', site() || location.hostname)
                      : r().name
                        ? t('save.updateFor', r().name)
                        : t('save.saveFor', site() || location.hostname)}
                </span>
                {/* A sign-in method has no username of its own: the email is shown when the person picked one. */}
                <Show when={r().provider ? r().detail : (r().detail || t('save.noUsername'))}>
                  {(detail) => <span class="save-detail">{detail()}</span>}
                </Show>
                <Show when={r().loginChoices}>
                  <button
                    ref={loginButton}
                    type="button"
                    class="save-detail save-account save-login"
                    aria-haspopup="menu"
                    aria-expanded={picking() === 'login'}
                    aria-controls={picking() === 'login' ? 'save-logins' : undefined}
                    disabled={!!busy()}
                    on:click={() => void openPicker('login')}
                    on:keydown={(e) => pickerKeys(e, 'login')}
                  >
                    <span class="save-account-name">
                      {selectedLogin()?.name ?? t(newLogin() ? 'save.asNew' : 'save.chooseLogin')}
                      <Show when={selectedLogin()?.detail}>
                        {(detail) => <span class="detail" dir="auto">{detail()}</span>}
                      </Show>
                    </span>
                    <Chevron />
                  </button>
                  <Show when={!r().loginChoices?.length && !newLogin() && !loginError()}>
                    <span class="save-hint">{t('save.noLogins')}</span>
                  </Show>
                </Show>
                <Show when={(!needsChoice() || newLogin()) && accountName()}>
                  {(a) => (
                    <Show
                      when={canPick()}
                      fallback={<span class="save-detail save-destination">{t('save.toAccount', a())}</span>}
                    >
                      <button
                        type="button"
                        class="save-detail save-account"
                        aria-haspopup="menu"
                        aria-expanded={picking() === 'account'}
                        aria-activedescendant={picking() === 'account' ? `save-option-${active()}` : undefined}
                        disabled={!!busy()}
                        on:click={() => void openPicker('account')}
                        on:keydown={(e) => pickerKeys(e, 'account')}
                      >
                        <span class="save-account-name">{t('save.toAccount', a())}</span>
                        <Chevron />
                      </button>
                    </Show>
                  )}
                </Show>
                <Show when={canChooseFolder() && newLogin()}>
                  <button
                    type="button"
                    class="save-detail save-account save-folder"
                    aria-haspopup="menu"
                    aria-expanded={picking() === 'folder' && !!folders()}
                    aria-busy={busy() === 'folders'}
                    aria-activedescendant={picking() === 'folder' && folders() ? `save-option-${active()}` : undefined}
                    disabled={busy() === 'answer'}
                    on:click={() => void openPicker('folder')}
                    on:keydown={(e) => pickerKeys(e, 'folder')}
                  >
                    <span class="save-account-name">{t('save.folder', folderName())}</span>
                    <Chevron />
                  </button>
                </Show>
                <Show when={busy() === 'folders'}>
                  <span class="save-hint">{t('save.approveFolders')}</span>
                </Show>
                <Show when={loginError() ?? error() ?? (newLogin() && staleFolder() && t('save.folderUnavailable'))}>
                  {(message) => <span class="save-error">{message()}</span>}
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
              on:mousedown={(e) => e.preventDefault()}
            >
              <div class="group">{pickerLabel()}</div>
              <div
                class="list"
                ref={listEl}
                role="menu"
                aria-label={pickerLabel()}
                id={picking() === 'login' ? 'save-logins' : undefined}
                tabIndex={picking() === 'login' ? -1 : undefined}
                aria-activedescendant={picking() === 'login' ? `save-option-${active()}` : undefined}
                on:keydown={(e) => { if (picking() === 'login') pickerKeys(e, 'login'); }}
              >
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
                        <Show when={picking() === 'login' && a.detail}>
                          {(detail) => <span class="detail" dir="auto">{detail()}</span>}
                        </Show>
                      </span>
                    </div>
                  )}
                </For>
              </div>
            </div>
          </Show>
          <Show when={!done()}>
            <div class="save-actions">
              <button type="button" class="save-later" disabled={!!busy()} on:click={() => void answer(r(), false)}>
                {t('save.discard')}
              </button>
              <button type="button" class="save-go" disabled={!canSave()} on:click={() => void answer(r(), true)}>
                {t(selectedLogin() || (r().name && !r().provider) ? 'save.update' : 'save.save')}
              </button>
            </div>
          </Show>
        </div>
      )}
    </Show>
  );
}
