// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

// `send` talks to the extension runtime; the tests only care what would be sent.
const sent: Array<Record<string, unknown>> = [];
vi.mock('wxt/browser', () => ({ browser: {} }));
vi.mock('./send', () => ({
  send: vi.fn(async (request: Record<string, unknown>) => {
    sent.push(request);
    return { ok: true };
  }),
}));

const { watchForSubmits } = await import('./save');
const { send } = await import('./send');

// jsdom has no layout, so every box measures 0 x 0 and the real `visible()` (which picks the username field) would call
// every field hidden. Give them a size instead of replacing `visible()`, which `usernameFor` uses from inside dom.ts.
HTMLElement.prototype.getBoundingClientRect = () => new DOMRect(0, 0, 200, 40);

let installed = false;
const mount = (html: string) => {
  document.body.innerHTML = html;
  if (!installed) {
    watchForSubmits(); // the listeners live on the document and survive across tests
    installed = true;
  }
};
const saves = () => sent.filter((r) => r.command === 'save');
const click = (el: Element) => el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
const press = (el: Element, key: string) => el.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true }));
const fill = (el: Element | null, value: string) => ((el as HTMLInputElement).value = value);

let n = 0;
const creds = () => ({ user: ` user${++n}@example.com `, pw: `pw-${n}-secret` });

beforeEach(() => {
  sent.length = 0;
});
afterEach(() => {
  document.body.innerHTML = '';
});

describe('offering to save a login', () => {
  it('offers on a form submit, with the username trimmed', () => {
    const { user, pw } = creds();
    // type=text: a browser already strips the spaces around an email field's value, so only text keeps them.
    mount('<form id=f><input name=u type=text><input name=p type=password><button type=submit>Go</button></form>');
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    document.getElementById('f')!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    expect(saves()).toEqual([{ command: 'save', username: user.trim(), password: pw }]);
  });

  it('offers when the form’s submit button is clicked', () => {
    const { user, pw } = creds();
    mount('<form><input name=u type=email><input name=p type=password><button type=submit id=go>Go</button></form>');
    document.querySelector('form')!.addEventListener('submit', (e) => e.preventDefault());
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    click(document.getElementById('go')!);
    expect(saves()).toHaveLength(1);
  });

  it('ignores a type="button" control inside a form, such as show password', () => {
    const { user, pw } = creds();
    mount('<form><input name=u type=email><input name=p type=password><button type=button id=eye>Show</button></form>');
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    click(document.getElementById('eye')!);
    expect(saves()).toHaveLength(0);
  });

  it('ignores a click on a [role=button] inside a form: the form’s own submit covers it', () => {
    const { user, pw } = creds();
    mount(
      '<form><input name=u type=email><input name=p type=password><div role=button id=fake>Sign in</div>' +
        '<button type=submit>Go</button></form>',
    );
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    click(document.getElementById('fake')!);
    expect(saves()).toHaveLength(0);
  });

  it('ignores a disabled button', () => {
    const { user, pw } = creds();
    mount('<form><input name=u type=email><input name=p type=password><button type=submit id=go disabled>Go</button></form>');
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    click(document.getElementById('go')!);
    expect(saves()).toHaveLength(0);
  });

  it('offers nothing when no password was typed', () => {
    mount('<form id=f><input name=u type=email><input name=p type=password><button type=submit>Go</button></form>');
    fill(document.querySelector('[name=u]'), creds().user);
    document.getElementById('f')!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    expect(saves()).toHaveLength(0);
  });

  it('coalesces repeated submits while the app is answering', () => {
    const { user, pw } = creds();
    mount('<form id=f><input name=u type=email><input name=p type=password></form>');
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    const form = document.getElementById('f')!;
    form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    expect(saves()).toHaveLength(1);
  });

  it.each(['vault_locked', 'app_not_running', 'connection_disabled'])(
    'retries the same credentials on the same page after %s',
    async (code) => {
      mount('<form><input name=u value=alex><input type=password value=example><button>Log in</button></form>');
      const form = document.querySelector('form')!;
      form.addEventListener('submit', (e) => e.preventDefault());
      const button = form.querySelector('button')!;
      vi.mocked(send).mockResolvedValueOnce({ ok: false, code });
      const start = vi.mocked(send).mock.calls.length;
      click(button); // submit control click followed by a submit event
      await Promise.resolve();
      expect(vi.mocked(send).mock.calls.length - start).toBe(1);
      click(button);
      expect(vi.mocked(send).mock.calls.length - start).toBe(2);
      expect(saves()).toEqual([{ command: 'save', username: 'alex', password: 'example' }]);
    },
  );

  it('keeps a corrected retry in flight when the previous answer arrives late', async () => {
    mount('<form><input name=u value=alex><input type=password value=typo></form>');
    const form = document.querySelector('form')!;
    const submit = () => form.dispatchEvent(new Event('submit', { bubbles: true }));
    let failed!: () => void;
    let accepted!: () => void;
    vi.mocked(send)
      .mockImplementationOnce(() => new Promise((done) => { failed = () => done({ ok: false }); }))
      .mockImplementationOnce(() => new Promise((done) => { accepted = () => done({ ok: true }); }));
    const start = vi.mocked(send).mock.calls.length;
    submit();
    fill(form.querySelector('[type=password]'), 'correct');
    submit();
    failed();
    await Promise.resolve();
    submit();
    expect(vi.mocked(send).mock.calls.slice(start).map(([r]) => r.password)).toEqual(['typo', 'correct']);
    accepted();
  });

  it('on a change-password form saves the new password, not the old one', () => {
    const { user, pw } = creds();
    // The new password comes first: "the last one filled" would pick the old one, so only a preference for
    // new-password gives the right answer.
    mount(
      '<form id=f><input name=u type=email><input name=new type=password autocomplete=new-password>' +
        '<input name=old type=password autocomplete=current-password></form>',
    );
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=old]'), 'old-password-value');
    fill(document.querySelector('[name=new]'), pw);
    document.getElementById('f')!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    expect(saves().map((r) => r.password)).toEqual([pw]);
  });
});

describe.each(['submit', 'submit then SPA removal', 'SPA removal'])('checkout form on %s', (action) => {
  const finish = async () => {
    const form = document.querySelector('form')!;
    if (action !== 'SPA removal') form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    if (action !== 'submit') form.remove();
    await Promise.resolve();
  };
  const number = '<input autocomplete=cc-number value=4111111111111111>';

  it.each([
    ['cc-csc', number + '<input type=password autocomplete="section-pay billing cc-csc">'],
    ['cvv', '<input type=password name=cvv>'],
    ['cvc', '<input type=password id=cvc>'],
    ['ccCvv', '<input type=password name=ccCvv>'],
    ['short security code', '<input type=password maxlength=3 aria-label="Security code">'],
    ['securityCode', '<input name="card[number]"><input type=password name=securityCode>'],
  ])('never offers a masked %s as a password', async (_, fields) => {
    mount(`<form>${fields}</form>`);
    fill(document.querySelector('[type=password]'), String(100 + ++n)); // Distinct codes bypass login deduplication.
    await finish();
    expect(saves()).toEqual([]);
  });

  it('only sends account credentials when checkout was explicitly submitted', async () => {
    const { user, pw } = creds();
    mount(
      `<form><input type=email>${number}<input type=password autocomplete=new-password>` +
        '<input type=password autocomplete=cc-csc value=123></form>',
    );
    fill(document.querySelector('[type=email]'), user);
    fill(document.querySelector('[autocomplete=new-password]'), pw);
    await finish();
    if (action === 'SPA removal') return expect(saves()).toEqual([]);
    expect(saves()).toEqual([{ command: 'save', username: user.trim(), password: pw }]);
  });
});

it('remembers the payment context when an SPA removes only the edited security code', async () => {
  mount('<form><input name=billing_cc_number><input type=password id=securityCode></form>');
  const code = document.querySelector<HTMLInputElement>('#securityCode')!;
  code.value = '987';
  code.dispatchEvent(new Event('input', { bubbles: true }));
  code.remove();
  await Promise.resolve();
  expect(saves()).toEqual([]);
});

describe('sign-up forms submitted from script', () => {
  const reg =
    '<form><input name=u type=email><input name=p type=password autocomplete=new-password>' +
    '<input name=c type=password autocomplete=new-password>';

  it('offers on a type="button" Register when the form has no submit button', () => {
    const { user, pw } = creds();
    mount(reg + '<button type=button id=eye>Show password</button><button type=button id=go>Register</button></form>');
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    fill(document.querySelector('[name=c]'), pw);
    click(document.getElementById('eye')!);
    expect(saves()).toHaveLength(0);
    click(document.getElementById('go')!);
    expect(saves()).toEqual([{ command: 'save', username: user.trim(), password: pw }]);
  });

  it('offers on a [role=button] Create an account', () => {
    const { user, pw } = creds();
    mount(reg + '<div role=button id=go><span>Create an account</span></div></form>');
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    fill(document.querySelector('[name=c]'), pw);
    click(document.querySelector('#go span')!);
    expect(saves()).toHaveLength(1);
  });

  it('offers on Enter in the confirm field', () => {
    const { user, pw } = creds();
    mount(reg + '<button type=button>Sign up</button></form>');
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    fill(document.querySelector('[name=c]'), pw);
    press(document.querySelector('[name=c]')!, 'Enter');
    expect(saves()).toHaveLength(1);
  });

  it('ignores a type="button" that does not read like submitting', () => {
    const { user, pw } = creds();
    mount(reg + '<button type=button id=gen>Generate password</button></form>');
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    click(document.getElementById('gen')!);
    expect(saves()).toHaveLength(0);
  });
});

describe('pages with no form', () => {
  const page = '<input name=u type=email><input name=p type=password>';

  it('offers when a button that reads like logging in is clicked', () => {
    const { user, pw } = creds();
    mount(page + '<button id=go>Sign in</button>');
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    click(document.getElementById('go')!);
    expect(saves()).toHaveLength(1);
  });

  it('ignores a button that does not read like logging in', () => {
    const { user, pw } = creds();
    mount(page + '<button id=menu>Open menu</button>');
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    click(document.getElementById('menu')!);
    expect(saves()).toHaveLength(0);
  });

  it('reads an aria-label too', () => {
    const { user, pw } = creds();
    mount(page + '<div role=button id=go aria-label="Log in"></div>');
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    click(document.getElementById('go')!);
    expect(saves()).toHaveLength(1);
  });

  it('offers on Enter in the password field', () => {
    const { user, pw } = creds();
    mount(page);
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    press(document.querySelector('[name=p]')!, 'Enter');
    expect(saves()).toHaveLength(1);
  });

  it('ignores other keys', () => {
    const { user, pw } = creds();
    mount(page);
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    press(document.querySelector('[name=p]')!, 'a');
    expect(saves()).toHaveLength(0);
  });
});

describe('SPA success after register', () => {
  it('never treats removal of a filled form alone as a submission', async () => {
    const { user, pw } = creds();
    mount(
      '<div id=app><form><input name=u type=email><input name=p type=password autocomplete=new-password>' +
        '<button type=button id=go>Register</button></form></div>',
    );
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    document.getElementById('app')!.innerHTML = '<p>Welcome</p>';
    await Promise.resolve();
    expect(saves()).toEqual([]);
  });

  it.each(['Cancel', 'Back', 'Sign in another way', 'Continue with Google', 'Sign in with a passkey', 'Sign in with a code', '切換登入方式', '取消'])(
    'ignores %s even when a default submit button removes the form or changes routes',
    async (label) => {
      mount(`<form><input name=u value=alex><input type=password value=example><button>${label}</button></form>`);
      const form = document.querySelector('form')!;
      form.addEventListener('submit', (e) => e.preventDefault());
      click(form.querySelector('button')!);
      form.remove();
      history.replaceState({}, '', '/sign-in');
      window.dispatchEvent(new PopStateEvent('popstate'));
      await Promise.resolve();
      expect(saves()).toEqual([]);
    },
  );

  it('offers exactly once for a script registration that removes its form and navigates', async () => {
    const { user, pw } = creds();
    mount('<form><input name=u><input type=password autocomplete=new-password><button type=button>註冊</button></form>');
    const form = document.querySelector('form')!;
    fill(form.querySelector('[name=u]'), user);
    fill(form.querySelector('[type=password]'), pw);
    const button = form.querySelector('button')!;
    button.addEventListener('click', async () => {
      await Promise.resolve();
      form.dispatchEvent(new Event('submit', { bubbles: true }));
      form.remove();
      history.pushState({}, '', '/welcome');
    });
    click(button);
    await Promise.resolve();
    expect(form.isConnected).toBe(false);
    expect(saves()).toEqual([{ command: 'save', username: user.trim(), password: pw }]);
  });

  it('does not offer again on pushState after Register already saved', () => {
    const { user, pw } = creds();
    mount(
      '<form id=f><input name=u type=email><input name=p type=password autocomplete=new-password>' +
        '<button type=button id=go>Create an account</button></form>',
    );
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    click(document.getElementById('go')!);
    expect(saves()).toHaveLength(1);
    history.pushState({}, '', '/welcome-' + Math.random());
    expect(saves()).toHaveLength(1);
  });

  it('offers on pushState after a submit-like click when the form was cleared first', () => {
    const { user, pw } = creds();
    mount(
      '<form><input name=u type=email><input name=p type=password autocomplete=new-password>' +
        '<button type=button id=go>Register</button></form>',
    );
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    click(document.getElementById('go')!);
    expect(saves()).toHaveLength(1);
    // Simulate a page that cleared fields then navigated; already offered once.
    fill(document.querySelector('[name=u]'), '');
    fill(document.querySelector('[name=p]'), '');
    history.pushState({}, '', '/done-' + Math.random());
    expect(saves()).toHaveLength(1);
  });
});

describe('change-password forms', () => {
  const submit = (id: string) =>
    document.getElementById(id)!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));

  // Amazon's form: current, new and confirm, no username, and no autocomplete hints.
  it('sends the old password alongside the new one when no username is shown', () => {
    const { pw } = creds();
    mount(
      '<form id=f><input name=old type=password><input name=new type=password><input name=again type=password>' +
        '<button type=submit>Save changes</button></form>',
    );
    fill(document.querySelector('[name=old]'), 'old-' + pw);
    fill(document.querySelector('[name=new]'), pw);
    fill(document.querySelector('[name=again]'), pw);
    submit('f');
    expect(saves()).toEqual([{ command: 'save', username: '', password: pw, currentPassword: 'old-' + pw }]);
  });

  it('uses the autocomplete hints when the page gives them', () => {
    const { user, pw } = creds();
    mount(
      '<form id=f><input name=u type=email><input name=new type=password autocomplete=new-password>' +
        '<input name=old type=password autocomplete=current-password><button type=submit>Update</button></form>',
    );
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=new]'), pw);
    fill(document.querySelector('[name=old]'), 'old-' + pw);
    submit('f');
    expect(saves()).toEqual([{ command: 'save', username: user.trim(), password: pw, currentPassword: 'old-' + pw }]);
  });

  it('sends no old password for a sign-up form whose confirmation matches', () => {
    const { user, pw } = creds();
    mount(
      '<form id=f><input name=u type=email><input name=p type=password><input name=again type=password>' +
        '<button type=submit>Create account</button></form>',
    );
    fill(document.querySelector('[name=u]'), user);
    fill(document.querySelector('[name=p]'), pw);
    fill(document.querySelector('[name=again]'), pw);
    submit('f');
    expect(saves()).toEqual([{ command: 'save', username: user.trim(), password: pw }]);
  });
});
