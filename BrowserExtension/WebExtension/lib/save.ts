// Offer to save what you typed when a login form is submitted. Passwords are never stored by the extension.
//
// Only a real login or sign-up attempt counts: a form's submit, a click on its submit button (some pages handle that
// click themselves and never fire submit), a button that reads like logging in or registering when the form has no
// submit button of its own (single-page apps often use type="button" for "Register"), or, on pages with no form,
// Enter in the password field or such a button. Other clicks (show password, menus, anything outside the form) never
// offer to save.
//
// SPAs often navigate (or unmount the form) after a successful Register without a second submit we can hear. We stage
// the typed login on the attempt, then offer again when the password fields disappear or the history URL changes —
// the same moment Apple's "Save Password" sheet typically appears. Deduped with the immediate offer so you are not
// asked twice.
// The app keeps the login in its bell until you answer and only posts a notification if the card doesn't appear.
import { send } from './send';
import { isPaymentField, passwordFields, textLike, usernameFor, visible } from './dom';

const LOGIN_LABEL =
  /\b(log ?in|log ?on|sign ?in|sign ?on|sign ?up|register|create (?:an? |your |new )?account|join|get started|continue|next|submit|save|update|change password)\b/i;

/** Buttons that act on a field, not the form: they never submit, whatever else they say. */
const FIELD_ACTION = /show|hide|reveal|toggle|generate|copy|forgot|cancel|back|close/i;

/** How long a staged login stays eligible for an SPA success offer after the attempt. */
const STAGE_MS = 60_000;

const labelOf = (b: Element): string =>
  `${b.textContent || ''} ${(b as HTMLInputElement).value || ''} ${b.getAttribute('aria-label') || ''}`;

/** A form whose own submit control is missing or hidden: the page submits it from script. */
const scriptSubmitted = (form: HTMLFormElement): boolean =>
  ![...form.querySelectorAll<HTMLElement>('button, input[type="submit"], input[type="image"]')].some(
    (b) => (b as HTMLButtonElement).type !== 'button' && (b as HTMLButtonElement).type !== 'reset' && visible(b),
  );

const readsLikeSubmit = (b: Element): boolean => {
  const label = labelOf(b);
  return LOGIN_LABEL.test(label) && !FIELD_ACTION.test(label);
};

let lastOffer = '';

/** What a submitted form offers to save. `currentPassword` only on a change-password form. */
type Creds = { username: string; password: string; currentPassword?: string };

/** Typed login waiting for SPA success (form unmount / history change) if the immediate offer was missed. */
let staged: (Creds & { at: number }) | null = null;

/** The password worth saving among filled password fields: the new one on a change-password form, else the last. */
const newPassword = (filled: HTMLInputElement[]): HTMLInputElement | undefined =>
  filled.find((p) => /new-password/.test(p.autocomplete || '')) || filled[filled.length - 1];

/**
 * The old password on a change-password form (current, new, confirm): the field marked current-password, or else
 * the first one that differs from the new password. A sign-up form's password and its confirmation match, so it has
 * none. The app uses it to tell which saved login is changing, since these forms rarely show a username.
 */
function currentPasswordOf(filled: HTMLInputElement[], next: HTMLInputElement): string | undefined {
  if (filled.length < 2) return undefined;
  const marked = filled.find((p) => p !== next && /current-password/.test(p.autocomplete || ''));
  const old = marked ?? filled.find((p) => p !== next && p.value !== next.value);
  return old && old.value !== next.value ? old.value : undefined;
}

// An input removed by itself loses its label and nearby card fields. Remember only the
// element's classification when edited, so that losing those hints can't turn it into a login.
const editedPaymentFields = new WeakSet<HTMLInputElement>();
function trackPaymentField(event: Event): void {
  const input = event.target;
  if (!(input instanceof HTMLInputElement)) return;
  if (isPaymentField(input)) editedPaymentFields.add(input);
  else editedPaymentFields.delete(input);
}

function credsFrom(scope: ParentNode): Creds | null {
  const filled = passwordFields(scope).filter((p) => !editedPaymentFields.has(p) && p.value);
  const pw = newPassword(filled);
  if (!pw) return null;
  // Removed inputs no longer have layout. Prefer the detached subtree, then the live document.
  const local = !pw.isConnected && [...scope.querySelectorAll('input')].reverse().find(
    (i) => i !== pw && !editedPaymentFields.has(i) && textLike(i) && i.value,
  );
  const user = local || usernameFor(pw);
  const username = user && !editedPaymentFields.has(user) ? user.value.trim() : '';
  const creds: Creds = { username, password: pw.value };
  const current = currentPasswordOf(filled, pw);
  if (current) creds.currentPassword = current;
  return creds;
}

function stage(creds: Creds | null): void {
  if (!creds) return;
  staged = { ...creds, at: Date.now() };
}

function offerCreds(creds: Creds | null): void {
  if (!creds) return;
  const key = `${creds.username}\u0000${creds.password}`;
  if (key === lastOffer) {
    staged = null;
    return;
  }
  lastOffer = key;
  staged = null;
  void send({
    command: 'save',
    username: creds.username,
    password: creds.password,
    ...(creds.currentPassword ? { currentPassword: creds.currentPassword } : {}),
  });
}

function offerSave(scope: ParentNode): void {
  const creds = credsFrom(scope);
  stage(creds);
  offerCreds(creds);
}

/** After SPA success: flush a recent staged login once (deduped against the immediate offer). */
function flushStaged(): void {
  if (!staged) return;
  if (Date.now() - staged.at > STAGE_MS) {
    staged = null;
    return;
  }
  offerCreds({ username: staged.username, password: staged.password, currentPassword: staged.currentPassword });
}

function watchSpaSuccess(): void {
  // Form unmount after Register: Apple's save sheet appears around then; harvest values from the removed tree.
  const observer = new MutationObserver((records) => {
    for (const record of records) {
      for (const node of record.removedNodes) {
        if (!(node instanceof Element)) continue;
        const fromNode = credsFrom(node);
        if (fromNode) {
          stage(fromNode);
          flushStaged();
          return;
        }
      }
    }
    // Soft success: attempt happened, then password fields vanished (replaced without carrying values on the node).
    if (staged && !passwordFields().length) flushStaged();
  });
  observer.observe(document.documentElement, { childList: true, subtree: true });

  const onNavigate = () => flushStaged();
  window.addEventListener('popstate', onNavigate);
  window.addEventListener('hashchange', onNavigate);
  // pushState / replaceState do not fire popstate; wrap them so client-side routers still flush.
  const wrap = <T extends typeof history.pushState>(fn: T): T =>
    function (this: History, ...args: Parameters<T>) {
      const ret = fn.apply(this, args);
      onNavigate();
      return ret;
    } as T;
  history.pushState = wrap(history.pushState.bind(history));
  history.replaceState = wrap(history.replaceState.bind(history));
}

export function watchForSubmits(): void {
  document.addEventListener('input', trackPaymentField, true);
  document.addEventListener('change', trackPaymentField, true);
  document.addEventListener('submit', (e) => offerSave(e.target as HTMLFormElement), true);

  document.addEventListener(
    'click',
    (e) => {
      const b = (e.target as Element | null)?.closest?.<HTMLButtonElement>(
        'button, input[type="submit"], input[type="button"], [role="button"]',
      );
      if (!b || b.disabled || b.getAttribute('aria-disabled') === 'true') return;
      const form = b.form ?? b.closest('form');
      if (form) {
        // Inside a form its submit button counts. Other controls (type="button", [role=button]) count only when the
        // form has no visible submit button and they read like one ("Register", "Create account"): show password and
        // the like never do, and a form with a real submit button is covered by that button and the submit event.
        if (b.type === 'submit' && b.form) offerSave(form);
        else if (scriptSubmitted(form) && readsLikeSubmit(b)) offerSave(form);
        return;
      }
      if (readsLikeSubmit(b)) offerSave(document);
    },
    true,
  );

  document.addEventListener(
    'keydown',
    (e) => {
      const t = e.target;
      if (e.key !== 'Enter' || !(t instanceof HTMLInputElement)) return;
      if (t.type === 'password' ? isPaymentField(t) : !textLike(t)) return;
      // With a submit button the browser fires submit; without one (script-submitted forms) Enter is the attempt.
      if (!t.form) offerSave(document);
      else if (scriptSubmitted(t.form)) offerSave(t.form);
    },
    true,
  );

  watchSpaSuccess();
}
