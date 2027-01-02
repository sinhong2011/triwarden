// Offer to save what you typed when a login form is submitted. Passwords are never stored by the extension.
//
// Only a real login or sign-up attempt counts: a form's submit, a click on its submit button (some pages handle that
// click themselves and never fire submit), a button that reads like logging in or registering when the form has no
// submit button of its own (single-page apps often use type="button" for "Register"), or, on pages with no form,
// Enter in the password field or such a button. Other clicks (show password, menus, anything outside the form) never
// offer to save.
//
// A SPA can replace a form after a login, Cancel, Back or a switch to a provider. Only an explicit
// attempt authorizes reading a password, never navigation or removing fields from the document.
// The app keeps the login in its bell until you answer and only posts a notification if the card doesn't appear.
import { send } from './send';
import { detectProvider } from './sign-in-with';
import { isPaymentField, passwordFields, textLike, usernameFor, visible } from './dom';

const LOGIN_LABEL =
  /\b(log ?in|log ?on|sign ?in|sign ?on|sign ?up|register|create (?:an? |your |new )?account|join|get started|continue|next|submit|save|update|change password|anmelden|registrieren|zaloguj|zarejestruj)\b|увійти|зареєструватися|登入|登[錄录]|註冊|注册|建立帳號|创建账号|ログイン|登録|로그인|가입/i;

/** Exclude controls that leave the form or switch to another sign-in method, even default submit buttons. */
const OTHER_ACTION = /\b(show|hide|reveal|toggle|generate|copy|forgot|cancel|back|close|return|switch|instead|another|different|abbrechen|zurück|anuluj|wstecz)\b|скасувати|назад|取消|返回|上一步|切換|切换|改用|キャンセル|戻る|취소|뒤로/i;
const OTHER_METHOD = /\b(passkeys?|sso|security key|magic link|with (?:a |an )?(?:one[ -]time )?code)\b|密碼匙|通行密[鑰钥]|驗證碼登入|验证码登录|パスキー/i;

const labelOf = (b: Element): string =>
  `${b.textContent || ''} ${(b as HTMLInputElement).value || ''} ${b.getAttribute('aria-label') || ''}`;

const otherAction = (b: Element): boolean => {
  const label = labelOf(b);
  return OTHER_ACTION.test(label) || OTHER_METHOD.test(label) || !!detectProvider(b);
};

/** A form whose own submit control is missing or hidden: the page submits it from script. */
const scriptSubmitted = (form: HTMLFormElement): boolean =>
  ![...form.querySelectorAll<HTMLElement>('button, input[type="submit"], input[type="image"]')].some(
    (b) => (b as HTMLButtonElement).type !== 'button' && (b as HTMLButtonElement).type !== 'reset' && visible(b) && !otherAction(b),
  );

/** What a submitted form offers to save. `currentPassword` only on a change-password form. */
type Creds = { username: string; password: string; currentPassword?: string };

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
  const user = usernameFor(pw);
  const username = user && !editedPaymentFields.has(user) ? user.value.trim() : '';
  const creds: Creds = { username, password: pw.value };
  const current = currentPasswordOf(filled, pw);
  if (current) creds.currentPassword = current;
  return creds;
}

// A click, Enter and the resulting submit can all belong to a single attempt.
// A failure can be retried immediately. After success also coalesce a script
// that dispatches submit in a microtask following the click.
const pending = new WeakMap<ParentNode, Creds>();

function offerSave(scope: ParentNode): void {
  const creds = credsFrom(scope);
  if (!creds) return;
  const previous = pending.get(scope);
  if (previous?.username === creds.username && previous.password === creds.password &&
      previous.currentPassword === creds.currentPassword) return;

  pending.set(scope, creds);
  const release = () => {
    // An older response cannot release a newer attempt on the same form.
    if (pending.get(scope) === creds) pending.delete(scope);
  };
  void send({ command: 'save', ...creds }).then((reply) => {
    if (reply.ok) setTimeout(release, 0);
    else release();
  }, release);
}

export function watchForSubmits(): void {
  document.addEventListener('input', trackPaymentField, true);
  document.addEventListener('change', trackPaymentField, true);
  document.addEventListener('submit', (e) => {
    if (e.submitter && otherAction(e.submitter)) return;
    if (e.target instanceof HTMLFormElement) offerSave(e.target);
  }, true);

  document.addEventListener(
    'click',
    (e) => {
      const b = (e.target as Element | null)?.closest?.<HTMLButtonElement>(
        'button, input[type="submit"], input[type="button"], [role="button"]',
      );
      if (!b || b.disabled || b.getAttribute('aria-disabled') === 'true' || otherAction(b)) return;
      const form = b.form ?? b.closest('form');
      if (form) {
        // Inside a form its submit button counts. Other controls (type="button", [role=button]) count only when the
        // form has no visible submit button and they read like one ("Register", "Create account"): show password and
        // the like never do, and a form with a real submit button is covered by that button and the submit event.
        if (b.type === 'submit' && b.form) offerSave(form);
        else if (scriptSubmitted(form) && LOGIN_LABEL.test(labelOf(b))) offerSave(form);
        return;
      }
      if (LOGIN_LABEL.test(labelOf(b))) offerSave(document);
    },
    true,
  );

  document.addEventListener(
    'keydown',
    (e) => {
      const t = e.target;
      if (e.key !== 'Enter' || e.isComposing || e.repeat || !(t instanceof HTMLInputElement)) return;
      if (t.type === 'password' ? isPaymentField(t) : !textLike(t)) return;
      // With a submit button the browser fires submit; without one (script-submitted forms) Enter is the attempt.
      if (!t.form) offerSave(document);
      else if (scriptSubmitted(t.form)) offerSave(t.form);
    },
    true,
  );
}
