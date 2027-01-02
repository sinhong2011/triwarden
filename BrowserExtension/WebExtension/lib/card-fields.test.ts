// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import { cardTargets, fillCard, fillCardCode, targetForField } from './card-fields';
import { generateTargets, isPaymentField, otpTargets, passwordFields, usernameFor } from './dom';

HTMLElement.prototype.getBoundingClientRect = () => new DOMRect(0, 0, 220, 40);
afterEach(() => { document.body.innerHTML = ''; });
const input = (id: string) => document.getElementById(id) as HTMLInputElement;
const card = { number: '4111 1111-1111 1111', cardholderName: 'Sam Lee', expMonth: '8', expYear: '2031' };
const digits = '4111111111111111';
const fields = `<input type=tel id=n autocomplete=cc-number>
  <input id=holder autocomplete=cc-name><input id=exp autocomplete=cc-exp>
  <input id=code type=password autocomplete=cc-csc>`;
function checkout(html = fields) {
  document.body.innerHTML = '<form>' + html + '</form>';
  return cardTargets()[0]!;
}

describe('cardTargets', () => {
  it('uses the card autocomplete token ahead of labels and leaves login, address and OTP fields alone', () => {
    const target = checkout(`<input autocomplete=username name=cardNumber><input autocomplete=current-password type=password>
      <input autocomplete="billing name" aria-label="Name on card"><input id=n name=expiry autocomplete="billing CC-NUMBER">
      <input autocomplete=cc-csc id=code aria-label="Security code">
      <input id=otp autocomplete=one-time-code aria-label="Security code">`);
    expect(cardTargets()).toHaveLength(1);
    expect(target.number).toBe(input('n'));
    expect(target.code).toBe(input('code'));
    expect(target.name).toBeUndefined();
    expect(targetForField(target, input('code'))).toBe(true);
    expect(targetForField(target, input('otp'))).toBe(false);
    expect(otpTargets()).toEqual([[input('otp')]]);
  });

  it('handles checkout names, labels and placeholders without treating masked CVC as a login', () => {
    const target = checkout(`<input id=email type=email><input id=holder name="payment[cardholder_name]">
      <input id=n name="creditCard[number]" autocomplete=off><input id=exp placeholder="MM / YYYY">
      <label>CVC2<input id=code type=password></label>
      <input type=password id=pw autocomplete=current-password>`);
    expect(target.number).toBe(input('n'));
    expect(target.name).toBe(input('holder'));
    expect(target.expiry).toBe(input('exp'));
    expect(target.code).toBe(input('code'));
    expect(passwordFields()).toEqual([input('pw')]);
    expect(usernameFor(input('pw'))).toBe(input('email'));
    expect(generateTargets()).toEqual([]);
    for (const id of ['holder', 'n', 'exp', 'code']) expect(isPaymentField(input(id))).toBe(true);
  });

  it.each(['Card number', '卡號', 'カード番号', 'Kartennummer', 'Numer karty', 'Номер картки'])(
    'recognizes a number labelled %s', (label) => {
      const target = checkout(`<span id=label>${label}</span><input id=n aria-labelledby=label>`);
      expect(target.number).toBe(input('n'));
      expect(isPaymentField(input('n'))).toBe(true);
    },
  );

  it('does not guess from a generic number, a gift card, a lone security code or an unrelated password', () => {
    checkout(`<input name=number><input name=giftCardNumber><input aria-label="Security code">
      <input type=password maxlength=3><input name=cvv><input autocomplete=cc-exp>`);
    expect(cardTargets()).toEqual([]);
    const target = checkout('<input autocomplete=cc-number><input aria-label="Security code"><input type=password>');
    expect(target.code).toBeUndefined();
  });

  it.each(['hidden', 'type=hidden', 'disabled', 'readonly', 'type=email', 'maxlength=4',
    'style="display:none"', 'style="visibility:hidden"', 'style="opacity:0"', 'aria-hidden=true'])(
    'requires a writable, visible number (%s)', (attr) => {
      checkout(`<input autocomplete=cc-number ${attr}><input autocomplete=cc-csc>`);
      expect(cardTargets()).toEqual([]);
    },
  );

  it('requires corroboration for a security code and never chooses an OTP as CVV', () => {
    const target = checkout(`<input name=cardNumber><input name=otp maxlength=4 aria-label="Security code">
      <input type=tel id=code maxlength=3 aria-label="Security code">`);
    expect(target.code).toBe(input('code'));
    expect(fillCardCode(target, '123')).toBe(true);
    expect(input('code').value).toBe('123');
  });

  it('skips inert, disabled and transparent containers', () => {
    checkout(`<fieldset disabled>${fields}</fieldset><section inert>${fields}</section>
      <div style="opacity:0">${fields}</div>`);
    expect(cardTargets()).toEqual([]);
  });

  it('keeps the selected form, fieldset and autocomplete section separate', () => {
    document.body.innerHTML = `<form><input autocomplete=cc-number><input autocomplete=cc-csc></form>
      <form><fieldset><input autocomplete="section-a cc-number"><input autocomplete="section-a cc-csc">
        <input id=n autocomplete="section-b billing cc-number"><input id=code autocomplete="section-B billing cc-csc">
        <input autocomplete=cc-name></fieldset>
        <fieldset><input autocomplete="section-b cc-number"><input autocomplete="section-b cc-csc"></fieldset>
      </form>`;
    const targets = cardTargets();
    expect(targets).toHaveLength(4);
    const selected = targets[2]!;
    expect(selected.number).toBe(input('n'));
    expect(selected.code).toBe(input('code'));
    expect(selected.name).toBeUndefined();
    expect(targetForField(selected, targets[0]!.number)).toBe(false);
    expect(fillCard(selected, card)).toBe(true);
    expect(fillCardCode(selected, '123')).toBe(true);
    expect([...document.querySelectorAll('input')].filter((el) => el.value)).toEqual([input('n'), input('code')]);
  });

  it('isolates formless sections and skips ambiguous optional fields', () => {
    document.body.innerHTML = `<section>${fields}</section>
      <section><input name=ccNumber><input name=cvc><input name=cvv></section>`;
    const [first, second] = cardTargets();
    expect(first?.code).toBe(input('code'));
    expect(second?.code).toBeUndefined();
    expect(second?.expiry).toBeUndefined();
    expect(fillCardCode(second!, '123')).toBe(false);
  });

  it('never pairs one security code with two possible card numbers', () => {
    checkout(fields + '<input autocomplete=cc-number>');
    expect(cardTargets().map((t) => t.code)).toEqual([undefined, undefined]);
  });
});

describe('filling', () => {
  it('uses native setters and bubbling framework events, with no submit, button click or implicit CVV', () => {
    const target = checkout(fields + '<button type=submit>Pay</button>');
    const events: string[] = [];
    const form = document.querySelector('form')!;
    for (const event of ['input', 'change', 'submit', 'click']) {
      form.addEventListener(event, (e) => events.push(event + ':' + (e.target as HTMLElement).id));
    }
    const tracker = vi.fn();
    Object.defineProperty(input('n'), 'value', {
      get: Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.get, set: tracker,
    });
    input('code').value = '987';
    expect(fillCard(target, card)).toBe(true);
    expect(tracker).not.toHaveBeenCalled();
    expect(input('n').value).toBe(digits);
    expect(input('holder').value).toBe('Sam Lee');
    expect(input('exp').value).toBe('08/31');
    expect(input('code').value).toBe('987');
    expect(events).toEqual(['input:n', 'change:n', 'input:holder', 'change:holder', 'input:exp', 'change:exp']);
    events.length = 0;
    expect(fillCardCode(target, '0712')).toBe(true);
    expect(input('code').value).toBe('0712');
    expect(events).toEqual(['input:code', 'change:code']);
  });

  it.each([
    ['placeholder="MM / YYYY"', '08/2031'], ['placeholder="MM/YY"', '08/31'], ['maxlength=7', '08/2031'],
    ['placeholder="MM-YY"', '08-31'], ['maxlength=4', '0831'], ['maxlength=6', '082031'], ['type=month', '2031-08'],
  ])('formats combined expiry (%s)', (attrs, result) => {
    const target = checkout(`<input name=cardNumber><input id=exp autocomplete=cc-exp ${attrs}>`);
    expect(fillCard(target, { ...card, expYear: '31' })).toBe(true);
    expect(input('exp').value).toBe(result);
  });

  it('handles separate month and short year inputs', () => {
    const target = checkout(`<input name=cc_number><input id=m name=expirationMonth>
      <input id=y name=exp_year maxlength=2>`);
    expect(fillCard(target, card)).toBe(true);
    expect(input('m').value).toBe('08');
    expect(input('y').value).toBe('31');
  });

  it('selects a displayed month ahead of an index and matches a two-digit year to a full one', () => {
    const target = checkout(`<input autocomplete=cc-number>
      <select id=m autocomplete=cc-exp-month><option>Month</option>
        <option value=7>08 - August</option><option value=8>09 - September</option></select>
      <select id=y autocomplete=cc-exp-year><option>Year</option><option value=x>31</option></select>`);
    const onChange = vi.fn();
    document.querySelector('form')!.addEventListener('change', onChange);
    expect(fillCard(target, card)).toBe(true);
    expect(input('m').value).toBe('7');
    expect(input('y').value).toBe('x');
    expect(onChange).toHaveBeenCalledTimes(3);
  });

  it('handles textual month labels and zero-based option values', () => {
    const options = Array.from({ length: 12 }, (_, i) => {
      const label = new Date(2027, i, 1).toLocaleString('de', { month: 'long' });
      return `<option value="${i}">${label}</option>`;
    }).join('');
    const target = checkout(`<input name=card_number><select id=m name=ccMonth>${options}</select>
      <select id=y name=ccYear><option value="">Year</option><option value=31>2031</option></select>`);
    expect(fillCard(target, card)).toBe(true);
    expect(input('m').value).toBe('7');
    expect(input('y').value).toBe('31');
  });

  it('preserves missing and disabled choices', () => {
    const target = checkout(`<input autocomplete=cc-number>
      <select id=m name=expMonth><option value="">Month</option><option value=8 disabled>August</option></select>
      <select id=y name=expYear><option value="">Year</option><option>2034</option></select>`);
    expect(fillCard(target, card)).toBe(true);
    expect(input('m').value).toBe('');
    expect(input('y').value).toBe('');
  });

  it('does not write invalid numbers, malformed codes or incomplete dates', () => {
    const target = checkout();
    expect(fillCard(target, { ...card, number: '**** 1111' })).toBe(false);
    expect(input('holder').value).toBe('');
    expect(fillCardCode(target, 'abc')).toBe(false);
    expect(fillCardCode(target, '123456')).toBe(false);
    expect(input('code').value).toBe('');
    expect(fillCard(target, { number: digits, expMonth: '17', expYear: '31' })).toBe(true);
    expect(input('exp').value).toBe('');
  });
});

describe('approval and changes to the checkout', () => {
  it('never switches to a replacement form or writes to a detached target', () => {
    const old = checkout();
    const replacement = checkout();
    expect(fillCard(old, card)).toBe(false);
    expect(fillCardCode(old, '123')).toBe(false);
    expect(replacement.number.value).toBe('');
    expect(old.number.value).toBe('');
  });

  it('stops if the original group moves or the number changes role during focus', () => {
    const moved = checkout();
    const other = document.createElement('form');
    document.body.append(other);
    other.append(moved.number, moved.code!);
    expect(fillCard(moved, card)).toBe(false);
    expect(fillCardCode(moved, '123')).toBe(false);
    const target = checkout();
    target.number.addEventListener('focus', () => target.number.setAttribute('autocomplete', 'username'));
    expect(fillCard(target, card)).toBe(false);
    expect(target.number.value).toBe('');
  });

  it('does not follow optional fields that switch form or autocomplete section', () => {
    const target = checkout();
    const other = document.createElement('form');
    document.body.append(other);
    other.append(input('holder'));
    input('code').setAttribute('autocomplete', 'section-another cc-csc');
    expect(fillCard(target, card)).toBe(true);
    expect(input('holder').value).toBe('');
    expect(fillCardCode(target, '123')).toBe(false);
  });

  it('accepts formatted numbers but stops when the site rejects a number or security code', () => {
    const target = checkout();
    target.number.addEventListener('input', () => { target.number.value = ''; }, { once: true });
    expect(fillCard(target, card)).toBe(false);
    expect(input('exp').value).toBe('');
    expect(input('holder').value).toBe('');
    target.number.addEventListener('input', () => { target.number.value = card.number; });
    expect(fillCard(target, card)).toBe(true);
    input('code').addEventListener('change', () => { input('code').value = ''; });
    expect(fillCardCode(target, '123')).toBe(false);
  });

  it.each(['', '4000000000001111'])('keeps CVV blank if focus changes the selected card number to "%s"', (value) => {
    const target = checkout();
    expect(fillCard(target, card)).toBe(true);
    input('code').addEventListener('focus', () => { target.number.value = value; });
    expect(fillCardCode(target, '123')).toBe(false);
    expect(input('code').value).toBe('');
  });

  it('allows sites to reformat the selected card number on CVV focus', () => {
    const target = checkout();
    expect(fillCard(target, card)).toBe(true);
    input('code').addEventListener('focus', () => { target.number.value = card.number; });
    expect(fillCardCode(target, '123')).toBe(true);
    expect(input('code').value).toBe('123');
  });

  it('revalidates optional fields after a framework handles number input and after focusing CVV', () => {
    const target = checkout();
    target.number.addEventListener('input', () => {
      input('exp').readOnly = true;
      input('holder').hidden = true;
    });
    input('code').addEventListener('focus', () => input('code').setAttribute('autocomplete', 'one-time-code'));
    expect(fillCard(target, card)).toBe(true);
    expect(input('exp').value).toBe('');
    expect(input('holder').value).toBe('');
    expect(fillCardCode(target, '123')).toBe(false);
    expect(input('code').value).toBe('');
  });
});
