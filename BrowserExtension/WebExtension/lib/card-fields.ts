import { cardFieldRole, fieldScope, visible, type CardRole } from './dom';
import type { CardData } from './protocol';

export type { CardRole };
export type CardInput = HTMLInputElement | HTMLSelectElement;
type Group = { form: HTMLFormElement | null; scope: ParentNode; section: string };
export type CardGroup = Group & {
  number?: HTMLInputElement;
  name?: HTMLInputElement;
  code?: HTMLInputElement;
  expiry?: HTMLInputElement;
  month?: CardInput;
  year?: CardInput;
};

export type CardTarget = CardGroup & { number: HTMLInputElement };

const roles: CardRole[] = ['number', 'name', 'expiry', 'month', 'year', 'code'];

/** A frame can describe its controls without sending values or page-supplied labels. */
export const cardRoles = (group: CardGroup): CardRole[] => roles.filter((role) => group[role]);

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

/** A frame can hold just one field. Never pair optional controls with two possible numbers. */
export function cardGroups(): CardGroup[] {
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
  const result: CardGroup[] = [];
  for (const { form, scope, section, numbers, fields } of groups) {
    const group: CardGroup = { form, scope, section };
    if (numbers.length > 1) {
      for (const number of numbers) result.push({ ...group, number });
      continue;
    }
    if (numbers.length) group.number = numbers[0];
    for (const [role, field] of fields) {
      if (!field || (!group.number && cardFieldRole(field, true) !== role)) continue;
      if (role === 'month' || role === 'year') group[role] = field;
      else if (field instanceof HTMLInputElement) group[role] = field;
    }
    // Mixed date representations are ambiguous in a separate frame.
    if (!group.number && group.expiry && (group.month || group.year)) continue;
    if (cardRoles(group).length) result.push(group);
  }
  return result;
}

/** The ordinary same-document picker always requires a visible card number. */
export function cardTargets(): CardTarget[] {
  return cardGroups().filter((group): group is CardTarget => !!group.number);
}

/** The app can take time to approve. Never retarget to a replacement input, even one with the same ID. */
export function targetForField(target: CardGroup, field: Element | null): boolean {
  if (!(field instanceof HTMLInputElement || field instanceof HTMLSelectElement)) return false;
  const role = cardFieldRole(field, !target.number);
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

/** Reject a duplicate, replacement or removed field, even if a sibling still looks usable. */
function unchanged(group: CardGroup): boolean {
  const current = cardGroups().filter((live) => together(live, group));
  return current.length === 1 && roles.every((role) => current[0]![role] === group[role]);
}

/** Native setters bypass framework value trackers. Focus handlers can change the page, so check again after focus. */
function write(target: CardGroup, role: CardRole, value: string, strict: boolean): boolean {
  const field = target[role];
  if (!field || !value) return false;
  const valid = () => strict
    ? unchanged(target)
    : targetForField(target, field) && (role === 'number' || (!!target.number && targetForField(target, target.number)));
  if (!valid()) return false;
  // A focus handler can swap the number in place without firing an input event.
  const number = role === 'code' ? target.number?.value.replace(/[\s-]/g, '') : undefined;
  field.focus();
  if (!valid()) return false;
  if (number !== undefined && number !== target.number?.value.replace(/[\s-]/g, '')) return false;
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
  return !strict || (valid() && !!field.value);
}

/** Each hosted group gets only the data for the fields it advertised. Never deliver a CVV here. */
function writeData(target: CardGroup, data: Partial<CardData>, strict: boolean): boolean {
  const plan: [CardRole, string][] = [];
  if (data.number != null) {
    const number = data.number.replace(/[\s-]/g, '');
    if (!/^\d{12,19}$/.test(number)) return false;
    plan.push(['number', number]);
  }
  if (data.cardholderName != null) plan.push(['name', data.cardholderName]);
  const rawMonth = data.expMonth?.trim().padStart(2, '0');
  const rawYear = data.expYear?.trim();
  const month = rawMonth && /^(0[1-9]|1[0-2])$/.test(rawMonth) ? rawMonth : undefined;
  const fullYear = rawYear?.length === 2 ? '20' + rawYear : rawYear;
  const year = fullYear && /^\d{4}$/.test(fullYear) ? fullYear : undefined;
  if (strict && ((rawMonth != null && !month) || (rawYear != null && !year))) return false;
  if (target.expiry && (month || year)) {
    if (month && year) plan.push(['expiry', expiryFor(target.expiry, month, year)]);
    else if (strict) return false;
  } else if (strict || (month && year)) {
    if (month) plan.push(['month', month]);
    if (year) {
      const short = target.year instanceof HTMLInputElement &&
        (target.year.maxLength === 2 || /^YY$/i.test(target.year.placeholder.trim()));
      plan.push(['year', short ? year.slice(-2) : year]);
    }
  }
  if (!plan.length || (strict && plan.some(([role, value]) => !target[role] || !value))) return false;
  for (const [role, value] of plan) {
    if (!write(target, role, value, strict) && (strict || role === 'number')) return false;
  }
  return true;
}

/** Success means the number was filled. Optional fields stay untouched when missing or ambiguous. */
export function fillCard(target: CardTarget, data: CardData): boolean {
  return !!data.number && writeData(target, data, false);
}

/** A separate user action and app approval. The ordinary card payload contains no security code. */
export function fillCardCode(target: CardTarget, value: string): boolean {
  return /^\d{3,4}$/.test(value) && write(target, 'code', value, false);
}

/** Recheck the whole approved group at every step, including changes made by focus handlers. */
export function writeCardGroup(group: CardGroup, data: Partial<CardData>): boolean {
  return writeData(group, data, true);
}

export function writeGroupCode(group: CardGroup, value: string): boolean {
  return /^\d{3,4}$/.test(value) && write(group, 'code', value, true);
}
