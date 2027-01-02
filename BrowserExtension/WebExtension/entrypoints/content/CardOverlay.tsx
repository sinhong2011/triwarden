import { createSignal, For, onCleanup, onMount, Show } from 'solid-js';
import { browser } from 'wxt/browser';
import { cardTargets, fillCard, fillCardCode, targetForField, type CardTarget } from '../../lib/card-fields';
import { cardError, cardLabel, type CardPick } from '../../lib/card-requests';
import { isRTL, visible } from '../../lib/dom';
import { t } from '../../lib/i18n';
import { iconPosition, menuLeft, menuVertical } from '../../lib/overlay-layout';
import type { CardSummary, Request } from '../../lib/protocol';
import { send } from '../../lib/send';
import { AppMark } from './AppMark';

type Selection = { target: CardTarget; card: CardSummary; checkout: string };
type Panel = { target: CardTarget } & (
  | { kind: 'busy' | 'note'; text: string }
  | { kind: 'choose'; cards: CardSummary[] }
  | { kind: 'code'; selection: Selection }
);

/** Top-level HTTPS checkout only. No data from the vault is written on focus, even with just one card. */
export default function CardOverlay() {
  const [numbers, setNumbers] = createSignal<HTMLInputElement[]>([]);
  const [panel, setPanel] = createSignal<Panel>();
  const [selected, setSelected] = createSignal<Selection>();
  const [toast, setToast] = createSignal('');
  const [tick, setTick] = createSignal(0);
  let root!: HTMLDivElement;
  let menu: HTMLDivElement | undefined;
  let page = crypto.randomUUID();
  let address = location.href;
  let generation = 0;
  let timer: number | undefined;
  let clicked: Element | null = null;

  function close() {
    generation++;
    setPanel(undefined);
  }

  function flash(text: string) {
    close();
    clearTimeout(timer);
    setToast(text);
    timer = window.setTimeout(() => setToast(''), 2600);
  }

  const refreshMenu = () => void browser.runtime.sendMessage({ cardsChanged: true }).catch(() => {});

  function reset() {
    close();
    setSelected(undefined);
    setToast('');
    clicked = null;
    page = crypto.randomUUID();
    address = location.href;
    if (numbers().length) refreshMenu();
  }

  function scan() {
    if (address !== location.href) reset();
    const fields = cardTargets().map((target) => target.number);
    const previous = numbers();
    if (fields.length !== previous.length || fields.some((el, i) => el !== previous[i])) {
      setNumbers(fields);
      if (selected() && !fields.includes(selected()!.target.number)) setSelected(undefined);
      if (panel() && !fields.includes(panel()!.target.number)) close();
      refreshMenu();
    }
    setTick((n) => n + 1);
  }

  function valid(target: CardTarget) {
    return address === location.href && targetForField(target, target.number);
  }

  function eligible(selection: Selection) {
    const { target, card } = selection;
    return selection.checkout === page && valid(target) && target.number.value.replace(/\D/g, '').endsWith(card.last4);
  }

  function show(target: CardTarget, text: string) {
    setPanel({ target, kind: 'note', text });
  }

  async function open(target: CardTarget, pick?: CardPick) {
    if (!valid(target)) return flash(t('cards.changed'));
    setToast('');
    const mine = ++generation;
    setPanel({ target, kind: 'busy', text: t('cards.loading') });
    const reply = await send({ command: 'cards', foreground: true, checkout: page });
    if (mine !== generation) return;
    if (!valid(target)) return flash(t('cards.changed'));
    if (!reply.ok || !reply.cards) return show(target, cardError(reply));
    if (pick) {
      const card = reply.cards.find((c) => c.id === pick.id);
      if (!card) return show(target, t('cards.unavailable'));
      return act(target, card, pick.action);
    }
    if (!reply.cards.length) return show(target, t('cards.empty'));
    setPanel({ target, kind: 'choose', cards: reply.cards });
    focusFirst();
  }

  // Only the next explicit CVV action for the selected card and unchanged form receives
  // the same checkout nonce. The app independently checks identity, lock state and expiry.
  async function act(target: CardTarget, card: CardSummary, action: CardPick['action'] | 'code') {
    if (!valid(target)) return flash(t('cards.changed'));
    const prior = selected();
    const cvv = action === 'cvv' || action === 'code';
    const reuse = cvv && prior && prior.card.id === card.id && prior.target.number === target.number &&
      prior.target.code === target.code && eligible(prior);
    if (action === 'code' && (!reuse || !targetForField(target, target.code ?? null))) return flash(t('cards.changed'));
    const checkout = cvv && !reuse ? crypto.randomUUID() : page;
    if (cvv || action === 'fill' || card.id !== prior?.card.id) setSelected(undefined);
    const request: Request = action === 'fill' ? { command: 'fillCard' }
      : action === 'code' ? { command: 'fillCardCode' } : { command: 'copyCard', field: action };
    const mine = ++generation;
    setPanel({ target, kind: 'busy', text: t('cards.approve') });
    const reply = await send({ ...request, checkout, query: card.id });
    if (mine !== generation) return;
    if (!valid(target)) return flash(t('cards.changed'));
    if (!reply.ok) return show(target, cardError(reply));
    if (action === 'fill') {
      if (!reply.card || !fillCard(target, reply.card)) return flash(t('cards.changed'));
      if (mine !== generation || !valid(target)) return;
      if (!card.hasCode) return flash(target.code ? t('cards.noCode') : t('cards.filled'));
      const selection = { target, card, checkout };
      setSelected(selection);
      offerCode(selection);
      return;
    }
    if (action === 'code') {
      if (!prior || !eligible(prior) || !reply.value || !fillCardCode(target, reply.value)) return flash(t('cards.changed'));
      return flash(t('cards.codeFilled'));
    }
    flash(t('cards.copied'));
  }

  function offerCode(selection: Selection) {
    setPanel({ target: selection.target, kind: 'code', selection });
    // Return focus to the dialog without letting a repeated Enter key disclose the code.
    queueMicrotask(() => { if (panel()?.kind === 'code') menu?.focus({ preventScroll: true }); });
  }

  const focusFirst = () => queueMicrotask(() => menu?.querySelector<HTMLButtonElement>('button.row')?.focus({ preventScroll: true }));

  function place(field: HTMLInputElement) {
    tick();
    return field.isConnected && visible(field) ? iconPosition(field.getBoundingClientRect(), isRTL(field), innerWidth)
      : { display: 'none' };
  }

  function menuStyle(current: Panel) {
    tick();
    const anchor = current.kind === 'code' && current.target.code ? current.target.code : current.target.number;
    const box = anchor.getBoundingClientRect();
    const height = menu?.offsetHeight || 120;
    return { left: menuLeft(box, 332, isRTL(anchor), innerWidth), top: menuVertical(box, height, innerHeight).top };
  }

  function onMessage(message: unknown, _sender: unknown, respond: (value: unknown) => void) {
    const msg = message as Partial<Omit<CardPick, 'trigger'>> & { ask?: string; trigger?: string };
    if (!msg) return false;
    if (msg.ask === 'cardMenu' && numbers().length && address === location.href && cardTargets().length) {
      const current = page;
      void send({ command: 'cards', silent: true, checkout: current }).then((reply) =>
        respond(current === page && reply.ok && reply.cards ? { page, cards: reply.cards } : null));
      return true;
    }
    if (msg.trigger === 'resetCards') reset();
    if (msg.trigger === 'card' && msg.page === page && msg.id && msg.action) {
      const targets = cardTargets();
      const field = clicked ?? document.activeElement;
      const target = targets.find((item) => targetForField(item, field)) ??
        (targets.length === 1 && (!clicked || clicked.isConnected) ? targets[0] : undefined);
      clicked = null;
      if (target) void open(target, msg as CardPick);
      else flash(t('cards.changed'));
    }
    return false;
  }

  onMount(() => {
    let pending: number | undefined;
    const rescan = () => {
      if (pending != null) return;
      pending = window.setTimeout(() => { pending = undefined; scan(); }, 180);
    };
    const move = () => setTick((n) => n + 1);
    const observer = new MutationObserver(rescan);
    observer.observe(document.documentElement, {
      childList: true, subtree: true, attributes: true,
      attributeFilter: ['type', 'name', 'id', 'autocomplete', 'disabled', 'readonly', 'aria-label', 'hidden', 'style', 'class'],
    });
    const context = (e: MouseEvent) => { if (e.isTrusted) clicked = e.target instanceof Element ? e.target : null; };
    const outside = (e: Event) => {
      if (panel() && !e.composedPath().includes((root.getRootNode() as ShadowRoot).host)) close();
    };
    const edited = (e: Event) => {
      if (e.target === selected()?.target.number) {
        setSelected(undefined);
        close();
      }
    };
    const escape = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && panel()) {
        e.preventDefault();
        const field = panel()!.target.number;
        close();
        field.focus({ preventScroll: true });
      }
    };
    browser.runtime.onMessage.addListener(onMessage);
    window.addEventListener('pagehide', reset);
    window.addEventListener('popstate', reset);
    window.addEventListener('hashchange', reset);
    window.addEventListener('scroll', move, true);
    window.addEventListener('resize', rescan);
    document.addEventListener('contextmenu', context, true);
    document.addEventListener('pointerdown', outside, true);
    document.addEventListener('input', edited, true);
    document.addEventListener('keydown', escape, true);
    scan();
    onCleanup(() => {
      generation++;
      clearTimeout(timer);
      clearTimeout(pending);
      observer.disconnect();
      browser.runtime.onMessage.removeListener(onMessage);
      window.removeEventListener('pagehide', reset);
      window.removeEventListener('popstate', reset);
      window.removeEventListener('hashchange', reset);
      window.removeEventListener('scroll', move, true);
      window.removeEventListener('resize', rescan);
      document.removeEventListener('contextmenu', context, true);
      document.removeEventListener('pointerdown', outside, true);
      document.removeEventListener('input', edited, true);
      document.removeEventListener('keydown', escape, true);
    });
  });

  function observeMenu(el: HTMLDivElement) {
    menu = el;
    if (typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(() => setTick((n) => n + 1));
    observer.observe(el);
    onCleanup(() => { observer.disconnect(); menu = undefined; });
  }

  function arrows(e: KeyboardEvent) {
    if (!menu || (e.key !== 'ArrowDown' && e.key !== 'ArrowUp')) return;
    const rows = [...menu.querySelectorAll<HTMLButtonElement>('button.row')];
    if (!rows.length) return;
    e.preventDefault();
    const index = rows.indexOf(e.target as HTMLButtonElement);
    if (index < 0) return rows[e.key === 'ArrowDown' ? 0 : rows.length - 1]?.focus();
    rows[(index + (e.key === 'ArrowDown' ? 1 : -1) + rows.length) % rows.length]?.focus();
  }

  return (
    <div ref={root}>
      <For each={numbers()}>{(number) =>
        <button type="button" class="key" style={place(number)} aria-label={t('cards.choose')} title={t('cards.choose')}
          on:click={(e) => {
            if (!e.isTrusted) return;
            if (panel()?.target.number === number && panel()?.kind !== 'code') return close();
            const target = cardTargets().find((item) => item.number === number);
            if (target) void open(target);
          }}><AppMark size={22} /></button>
      }</For>
      <Show when={selected()}>{(selection) =>
        <Show when={selection().target.code}>{(code) =>
          <button type="button" class="key" style={place(code())} aria-label={t('cards.fillCode')} title={t('cards.fillCode')}
            on:click={(e) => {
              if (e.isTrusted) offerCode(selection());
            }}><AppMark size={22} /></button>
        }</Show>
      }</Show>
      <Show when={panel()} keyed>{(current) =>
        <div ref={observeMenu} class="menu card-picker" role="dialog" tabIndex={-1} aria-label={t('cards.title')}
          style={menuStyle(current)} on:keydown={arrows}>
          <div class="card-title">
            <span>{current.kind === 'code' ? t('cards.filled') : t('cards.title')}</span>
            <button type="button" aria-label={t('dismiss')} on:click={close}>×</button>
          </div>
          <div class="card-site" dir="ltr">{current.kind === 'choose' ? t('cards.onSite', location.host) : location.host}</div>
          <Show when={current.kind === 'choose' && current.cards}>{(rows) => <>
            <div class="list"><For each={rows()}>{(card) =>
              <button type="button" class="row" on:click={(e) => e.isTrusted && void act(current.target, card, 'fill')}>
                <svg width="24" height="18" viewBox="0 0 24 18" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">
                  <rect x="1" y="1" width="22" height="16" rx="3" /><path d="M1 6h22M5 12h4" />
                </svg>
                <span class="name" dir="ltr">{cardLabel(card)}</span>
                <Show when={card.expired}><span class="card-expired">{t('cards.expired')}</span></Show>
              </button>
            }</For></div>
            <div class="hint">{t('cards.separate')}</div>
          </>}</Show>
          <Show when={current.kind === 'code' && current.selection}>{(selection) => <>
            <div class="card-identity">{t('cards.codeFor', cardLabel(selection().card))}</div>
            <Show when={current.target.code}>
              <button type="button" class="row" on:click={(e) => e.isTrusted && void act(current.target, selection().card, 'code')}>
                <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" aria-hidden="true">
                  <rect x="1" y="3" width="14" height="10" rx="2" /><path d="M4 8h1m2 0h1m2 0h1" stroke-linecap="round" />
                </svg>
                {t('cards.fillCode')}
              </button>
            </Show>
            <button type="button" class="row" on:click={(e) => e.isTrusted && void act(current.target, selection().card, 'cvv')}>
              <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" aria-hidden="true">
                <rect x="5" y="5" width="9" height="10" rx="2" /><path d="M3 11H2a1 1 0 0 1-1-1V3a2 2 0 0 1 2-2h6a1 1 0 0 1 1 1v1" />
              </svg>
              {t('cards.copyCode')}
            </button>
          </>}</Show>
          <Show when={(current.kind === 'busy' || current.kind === 'note') && current.text}>{(text) =>
            <div class="note" role="status">{text()}</div>
          }</Show>
          <Show when={current.kind === 'note'}>
            <button type="button" class="row" on:click={(e) => e.isTrusted && void open(current.target)}>{t('cards.retry')}</button>
          </Show>
        </div>
      }</Show>
      <Show when={toast()}><div class="fill-toast" role="status">{toast()}</div></Show>
    </div>
  );
}
