import { createSignal, For, onCleanup, onMount, Show } from 'solid-js';
import { browser } from 'wxt/browser';
import { numberGuard } from '../../lib/card-frame';
import type { FrameSource } from '../../lib/card-frame-bridge';
import { CardFrames, fillPlan, fillPlanCode, matchesClick, ready, samePlan, type CardPlan } from '../../lib/card-plan';
import { cardError, cardLabel, type CardPick } from '../../lib/card-requests';
import { isRTL, visible } from '../../lib/dom';
import { t } from '../../lib/i18n';
import { iconPosition, menuLeft, menuVertical } from '../../lib/overlay-layout';
import type { CardSummary, Request } from '../../lib/protocol';
import { send } from '../../lib/send';
import { AppMark } from './AppMark';

type Selection = { target: CardPlan; card: CardSummary; checkout: string; matches?: ReturnType<typeof numberGuard> };
type Panel = { target: CardPlan } & (
  | { kind: 'busy' | 'note'; text: string }
  | { kind: 'choose'; cards: CardSummary[] }
  | { kind: 'code'; selection: Selection }
);

/** The HTTPS top document owns the picker and all requests to the vault, including hosted card fields. */
export default function CardOverlay() {
  const frames = new CardFrames();
  const [numbers, setNumbers] = createSignal<CardPlan['number'][]>([]);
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
  let children: HTMLIFrameElement[] = [];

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
    const next = [...document.querySelectorAll('iframe')];
    if (next.length && (next.length !== children.length || next.some((el, i) => el !== children[i]))) {
      void browser.runtime.sendMessage({ cardProbe: true }).catch(() => {});
    }
    children = next;
    const plans = frames.plans();
    const fields = plans.map((target) => target.number);
    const active = selected();
    if (active && !plans.some((p) => samePlan(active.target, p))) setSelected(undefined);
    const current = panel();
    if (current && !plans.some((p) => samePlan(current.target, p))) flash(t('cards.frameChanged'));
    const previous = numbers();
    if (fields.length !== previous.length || fields.some((el, i) => el !== previous[i])) {
      setNumbers(fields);
      refreshMenu();
    }
    setTick((n) => n + 1);
  }

  function valid(target: CardPlan) {
    return address === location.href && frames.valid(target);
  }

  async function eligible(selection: Selection) {
    const { target, matches } = selection;
    return selection.checkout === page && valid(target) && (target.number instanceof HTMLIFrameElement ||
      (!!matches && await matches(target.number)));
  }

  function show(target: CardPlan, text: string) {
    setPanel({ target, kind: 'note', text });
  }

  async function open(target: CardPlan, pick?: CardPick) {
    if (!valid(target)) return flash(t('cards.changed'));
    if (target.blocked) return show(target, t('cards.frameUnavailable'));
    setToast('');
    const mine = ++generation;
    setPanel({ target, kind: 'busy', text: t('cards.loading') });
    const reply = await send({ command: 'cards', foreground: true, checkout: page });
    if (mine !== generation) return;
    if (!valid(target)) return flash(t('cards.changed'));
    if (!reply.ok || !reply.cards) return show(target, cardError(reply));
    // An older app would ignore additional recipients and only name the merchant in its prompt.
    if (target.origins.length && !reply.canFillCardFrames) return show(target, t('cards.update'));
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
  async function act(target: CardPlan, card: CardSummary, action: CardPick['action'] | 'code') {
    if (!valid(target)) return flash(t('cards.changed'));
    const prior = selected();
    const cvv = action === 'cvv' || action === 'code';
    const mine = ++generation;
    const reuse = cvv && prior && prior.card.id === card.id && samePlan(prior.target, target) && await eligible(prior);
    if (mine !== generation) return;
    if (action === 'code' && (!reuse || !target.code)) return flash(t('cards.changed'));
    const checkout = cvv && !reuse ? crypto.randomUUID() : page;
    if (cvv || action === 'fill' || card.id !== prior?.card.id) setSelected(undefined);
    const request: Request = action === 'fill' ? { command: 'fillCard' }
      : action === 'code' ? { command: 'fillCardCode' } : { command: 'copyCard', field: action };
    setPanel({ target, kind: 'busy', text: t('cards.approve') });
    const current = () => mine === generation && valid(target);
    const scope = { checkout, query: card.id, ...(target.origins.length && { cardOrigins: target.origins }) };
    if (!await ready(target) || !current()) {
      if (mine === generation) flash(t('cards.frameChanged'));
      return;
    }
    const reply = await send({ ...request, ...scope });
    if (mine !== generation) return;
    if (!valid(target)) return flash(t('cards.changed'));
    if (!reply.ok) return show(target, cardError(reply));
    if (action === 'fill') {
      if (!reply.card) return show(target, t('cards.update'));
      const filled = await fillPlan(target, reply.card, current);
      if (mine !== generation) return;
      if (!filled || !valid(target)) return flash(t('cards.frameChanged'));
      // Only an actual successful fill changes the soft preference. The receipt has no card data.
      const receipt = await send({ command: 'cardUsed', ...scope });
      if (receipt.ok) refreshMenu();
      if (!current()) return;
      if (!card.hasCode) return flash(target.code ? t('cards.noCode') : t('cards.filled'));
      const selection = { target, card, checkout, matches: target.number instanceof HTMLInputElement
        ? numberGuard(reply.card.number) : undefined };
      setSelected(selection);
      offerCode(selection);
      return;
    }
    if (action === 'code') {
      const filled = prior && reply.value && await fillPlanCode(target, reply.value, async () => await eligible(prior) && current());
      if (mine === generation) flash(filled ? t('cards.codeFilled') : t('cards.frameChanged'));
      return;
    }
    flash(t('cards.copied'));
  }

  function offerCode(selection: Selection) {
    setPanel({ target: selection.target, kind: 'code', selection });
    // Return focus to the dialog without letting a repeated Enter key disclose the code.
    queueMicrotask(() => { if (panel()?.kind === 'code') menu?.focus({ preventScroll: true }); });
  }

  const focusFirst = () => queueMicrotask(() => menu?.querySelector<HTMLButtonElement>('button.row')?.focus({ preventScroll: true }));

  function place(field: HTMLElement, role: 'number' | 'code' = 'number') {
    tick();
    return field.isConnected && visible(field) ? iconPosition(frames.bounds(field, role), isRTL(field), innerWidth)
      : { display: 'none' };
  }

  function menuStyle(current: Panel) {
    tick();
    const anchor = current.kind === 'code' && current.target.code ? current.target.code : current.target.number;
    const box = frames.bounds(anchor, current.kind === 'code' && current.target.code ? 'code' : 'number');
    const height = menu?.offsetHeight || 120;
    return { left: menuLeft(box, 332, isRTL(anchor), innerWidth), top: menuVertical(box, height, innerHeight).top };
  }

  function onMessage(message: unknown, _sender: unknown, respond: (value: unknown) => void) {
    const msg = message as Partial<Omit<CardPick, 'trigger'>> & { ask?: string; trigger?: string; cardSource?: FrameSource };
    if (!msg) return false;
    if (msg.cardSource) {
      frames.update(msg.cardSource);
      scan();
      return false;
    }
    if (msg.ask === 'cardMenu' && numbers().length && address === location.href && frames.plans().length) {
      const current = page;
      void send({ command: 'cards', silent: true, checkout: current }).then((reply) =>
        respond(current === page && reply.ok && reply.cards ? { page, cards: reply.cards } : null));
      return true;
    }
    if (msg.trigger === 'resetCards') reset();
    if (msg.trigger === 'card' && msg.page === page && msg.id && msg.action) {
      const targets = frames.plans();
      const field = clicked ?? document.activeElement;
      const target = targets.find((item) => matchesClick(item, field, msg.frame)) ??
        (!msg.frame && targets.length === 1 && (!clicked || clicked.isConnected) ? targets[0] : undefined);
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
    const move = () => {
      setTick((n) => n + 1);
      if (window.length) rescan();
    };
    const observer = new MutationObserver(rescan);
    observer.observe(document.documentElement, {
      childList: true, subtree: true, attributes: true,
      attributeFilter: ['type', 'name', 'id', 'autocomplete', 'disabled', 'readonly', 'aria-label', 'hidden', 'style', 'class', 'src', 'sandbox'],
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
            const target = frames.plans().find((item) => item.number === number);
            if (target) void open(target);
          }}><AppMark size={22} /></button>
      }</For>
      <Show when={selected()}>{(selection) =>
        <Show when={selection().target.code}>{(code) =>
          <button type="button" class="key" style={place(code(), 'code')} aria-label={t('cards.fillCode')} title={t('cards.fillCode')}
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
          <Show when={current.target.origins.length > 0}>
            <div class="card-site" dir="ltr">{t('cards.sharedWith', current.target.origins.map((o) => new URL(o).host).join(', '))}</div>
          </Show>
          <Show when={current.kind === 'choose' && current.cards}>{(rows) => <>
            <div class="list"><For each={rows()}>{(card) =>
              <button type="button" class="row" on:click={(e) => e.isTrusted && void act(current.target, card, 'fill')}>
                <svg width="24" height="18" viewBox="0 0 24 18" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">
                  <rect x="1" y="1" width="22" height="16" rx="3" /><path d="M1 6h22M5 12h4" />
                </svg>
                <span class="name" dir="ltr">{cardLabel(card)}
                  <Show when={card.lastUsed}><span class="card-last-used">{t('cards.lastUsed')}</span></Show>
                </span>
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
