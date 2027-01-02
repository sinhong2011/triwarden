import { cardFieldRole, fieldScope, visible, type CardRole } from './dom';
import type { CardData } from './protocol';

export type CardInput = HTMLInputElement | HTMLSelectElement;
type Group = { form: HTMLFormElement | null; scope: ParentNode; section: string };
export type CardTarget = Group & {
  number: HTMLInputElement;
  name?: HTMLInputElement;
  code?: HTMLInputElement;
  expiry?: HTMLInputElement;
  month?: CardInput;
  year?: CardInput;
};

function groupOf(field: CardInput): Group {
  const tokens = (field.getAttribute('autocomplete') ?? '').toLowerCase().split(/\s+/);
  return {
    form: field.form,
    scope: field.closest('form, fieldset, section, [role=group]') ?? fieldScope(field),
    section: tokens.find((t) => t.startsWith('section-')) ?? '',
  };
}

const together = (a: Group, b: Group) => a.form === b.form && a.scope === b.scope && a.section === b.section;

function writable(field: CardInput, role: CardRole): boolean {
  if (!field.isConnected || field.ownerDocument !== document || field.matches(':disabled')) return false;
  if (field instanceof HTMLSelectElement) {
    if (field.multiple || (role !== 'month' && role !== 'year')) return false;
  } else {
    if (field.readOnly) return false;
    if (!['text', 'tel', 'number'].includes(field.type) &&
        !(role === 'expiry' && field.type === 'month') && !(role === 'code' && field.type === 'password')) return false;
    if (role === 'number' && field.maxLength >= 0 && field.maxLength < 12) return false;
  }
  if (!visible(field) || field.closest('[hidden], [inert], [aria-hidden=true]')) return false;
  if (field.checkVisibility) return field.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true });
  for (let el: HTMLElement | null = field; el; el = el.parentElement) {
    const style = getComputedStyle(el);
    if (style.display === 'none' || style.opacity === '0') return false;
  }
  return true;
}

/** One offer per visible card number in this document. Never guess between two cards in one group. */
export function cardTargets(): CardTarget[] {
  const groups: (Group & { numbers: HTMLInputElement[]; fields: Map<CardRole, CardInput | null> })[] = [];
  for (const field of document.querySelectorAll<CardInput>('input:not([type=hidden]), select')) {
    const role = cardFieldRole(field);
    if (!role || !writable(field, role)) continue;
    const context = groupOf(field);
    let group = groups.find((g) => together(g, context));
    if (!group) {
      group = { ...context, numbers: [], fields: new Map() };
      groups.push(group);
    }
    if (role === 'number' && field instanceof HTMLInputElement) group.numbers.push(field);
    else group.fields.set(role, group.fields.has(role) ? null : field);
  }
  return groups.flatMap(({ form, scope, section, numbers, fields }) => numbers.map((number) => {
    const target: CardTarget = { form, scope, section, number };
    if (numbers.length === 1) {
      for (const [role, field] of fields) {
        if (!field) continue;
        if (role === 'month' || role === 'year') target[role] = field;
        else if (field instanceof HTMLInputElement) target[role] = field;
      }
    }
    return target;
  }));
}

/** The app can take time to approve. Never retarget to a replacement input, even one with the same ID. */
export function targetForField(target: CardTarget, field: Element | null): boolean {
  if (!(field instanceof HTMLInputElement || field instanceof HTMLSelectElement)) return false;
  const role = cardFieldRole(field);
  return !!role && target[role] === field && together(target, groupOf(field)) && writable(field, role);
}

function optionFor(select: HTMLSelectElement, value: string, role: 'month' | 'year'): HTMLOptionElement | undefined {
  // Prefer the displayed month/year: a site's option values can be zero-based indices or opaque IDs.
  const choices = [...select.options].filter((o) => !o.disabled && !o.closest('optgroup[disabled]') && o.value !== '');
  if (role === 'year') {
    const matches = (text: string) => text === value || text === value.slice(-2);
    return choices.find((o) => matches(o.label.trim())) ?? choices.find((o) => matches(o.value.trim()));
  }
  const month = Number(value);
  const labels = choices.map((o) => Number(o.label.match(/\b\d{1,2}\b/)?.[0]));
  if (labels.includes(month)) return choices[labels.indexOf(month)];
  const zeroBased = choices.length === 12 && choices.every((o, i) => Number(o.value) === i);
  return choices.find((o, i) => !labels[i] && Number(o.value) === (zeroBased ? month - 1 : month));
}

function expiryFor(field: HTMLInputElement, month: string, year: string): string {
  if (field.type === 'month') return year + '-' + month;
  const hint = field.placeholder.match(/MM\s*([/.-]?)\s*(YYYY|YY)/i);
  const compact = field.type === 'number' || [4, 6].includes(field.maxLength);
  const separator = compact ? '' : hint?.[1] ?? '/';
  const longYear = hint ? hint[2]!.length === 4 : [6, 7].includes(field.maxLength);
  return month + separator + (longYear ? year : year.slice(-2));
}

/** Native setters bypass framework value trackers. Focus handlers can change the page, so check again after focus. */
function write(target: CardTarget, role: CardRole, value?: string): boolean {
  const field = target[role];
  if (!field || !value) return false;
  const valid = () => targetForField(target, field) && (role === 'number' || targetForField(target, target.number));
  if (!valid()) return false;
  // A focus handler can swap the number in place without firing an input event.
  const number = role === 'code' ? target.number.value.replace(/[\s-]/g, '') : undefined;
  field.focus();
  if (!valid()) return false;
  if (number !== undefined && number !== target.number.value.replace(/[\s-]/g, '')) return false;
  if (field instanceof HTMLSelectElement) {
    if (role !== 'month' && role !== 'year') return false;
    const option = optionFor(field, value, role);
    if (!option) return false;
    Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'selectedIndex')!.set!.call(field, option.index);
  } else {
    if (field.maxLength >= 0 && value.length > field.maxLength) return false;
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(field, value);
  }
  field.dispatchEvent(new Event('input', { bubbles: true }));
  field.dispatchEvent(new Event('change', { bubbles: true }));
  // A checkout may reformat the number or reject the update synchronously.
  if (role === 'number' || role === 'code') return valid() && field.value.replace(/[\s-]/g, '') === value;
  return true;
}

/** Success means the number was filled. Optional fields stay untouched when missing or ambiguous. */
export function fillCard(target: CardTarget, data: CardData): boolean {
  const number = data.number.replace(/[\s-]/g, '');
  if (!/^\d{12,19}$/.test(number) || !write(target, 'number', number)) return false;
  write(target, 'name', data.cardholderName);
  const month = data.expMonth?.trim().padStart(2, '0');
  const year = data.expYear?.trim();
  if (!month || !/^(0[1-9]|1[0-2])$/.test(month) || !year || !/^(?:\d{2}|\d{4})$/.test(year)) return true;
  const fullYear = year.length === 2 ? '20' + year : year;
  if (target.expiry) {
    write(target, 'expiry', expiryFor(target.expiry, month, fullYear));
  } else {
    write(target, 'month', month);
    const short = target.year instanceof HTMLInputElement &&
      (target.year.maxLength === 2 || /^YY$/i.test(target.year.placeholder.trim()));
    write(target, 'year', short ? fullYear.slice(-2) : fullYear);
  }
  return true;
}

/** A separate user action and app approval. The ordinary card payload contains no security code. */
export function fillCardCode(target: CardTarget, value: string): boolean {
  return /^\d{3,4}$/.test(value) && write(target, 'code', value);
}
