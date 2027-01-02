import { cardGroups, cardRoles, fillCard, targetForField, writeCardGroup, writeGroupCode, type CardGroup, type CardRole } from './card-fields';
import { sameGroup } from './card-frame';
import { requestFrame, secureOrigin, type FrameSource } from './card-frame-bridge';
import { fieldScope, visible } from './dom';
import type { CardData } from './protocol';

type Embedded = { source: FrameSource; element: HTMLIFrameElement };
type Part = { scope: ParentNode; roles: CardRole[] } & ({ local: CardGroup } | Embedded);
export type CardPlan = {
  number: HTMLInputElement | HTMLIFrameElement;
  code?: HTMLInputElement | HTMLIFrameElement;
  parts: Part[];
  origins: string[];
  blocked: boolean;
};

function embedded(element: HTMLIFrameElement, source: FrameSource) {
  if (!element.isConnected || element.contentWindow !== window.frames[source.index] ||
      !source.origin || source.origin !== secureOrigin(element.src) || element.hasAttribute('srcdoc') ||
      (element.hasAttribute('sandbox') && !element.getAttribute('sandbox')?.split(/\s+/).includes('allow-same-origin')) ||
      element.closest('[hidden], [inert], [aria-hidden=true]') || !visible(element)) return false;
  const box = element.getBoundingClientRect();
  if (box.bottom <= 0 || box.right <= 0 || box.top >= innerHeight || box.left >= innerWidth) return false;
  // The edge of a tall payment widget may be on screen while the actual control is far below it.
  for (const field of [source.number, source.code]) {
    if (!field) continue;
    const left = box.left + element.clientLeft + field.left;
    const top = box.top + element.clientTop + field.top;
    if (left + field.width <= 0 || top + field.height <= 0 || left >= innerWidth || top >= innerHeight) return false;
  }
  for (let el: HTMLElement | null = element; el; el = el.parentElement) {
    const style = getComputedStyle(el);
    if (style.display === 'none' || Number.parseFloat(style.opacity) < 0.1) return false;
  }
  return true;
}

/** Bind a report to an actual direct child. Never follow its slot to a replacement iframe. */
export class CardFrames {
  private readonly frames = new Map<number, Embedded>();

  update(source: FrameSource) {
    if (!source.roles.length) return this.frames.delete(source.frameId);
    const child = window.frames[source.index];
    const element = child && [...document.querySelectorAll('iframe')].find((el) => el.contentWindow === child);
    if (element && secureOrigin(element.src) === source.origin) this.frames.set(source.frameId, { element, source });
    else this.frames.delete(source.frameId);
  }

  plans(): CardPlan[] {
    const parts: Part[] = cardGroups().map((local) => ({ local, roles: cardRoles(local), scope: local.scope }));
    for (const [id, entry] of this.frames) {
      const { source, element } = entry;
      if (!element.isConnected) this.frames.delete(id);
      else if (embedded(element, source)) {
        const scope = element.closest('form, fieldset, section, [role=group]') ?? fieldScope(element);
        parts.push({ ...entry, roles: source.roles, scope });
      }
    }
    return parts.filter((part) => part.roles.includes('number')).map((primary) => makePlan(primary, parts));
  }

  valid(plan: CardPlan) {
    return this.plans().some((p) => samePlan(plan, p));
  }

  bounds(element: HTMLElement, role: 'number' | 'code') {
    const box = element.getBoundingClientRect();
    if (element instanceof HTMLIFrameElement) {
      for (const frame of this.frames.values()) {
        const inner = frame.source[role];
        if (frame.element === element && inner) {
          return new DOMRect(box.left + element.clientLeft + inner.left, box.top + element.clientTop + inner.top, inner.width, inner.height);
        }
      }
    }
    return box;
  }
}

/** Only join split fields within one checkout. Never choose between duplicate roles, or silently send
 * optional fields to an additional payment processor alongside the one collecting the number. */
function makePlan(primary: Part, all: Part[]): CardPlan {
  const number = 'local' in primary ? primary.local.number! : primary.element;
  const scope = all.filter((p) => p.scope === primary.scope);
  const sections = new Set(scope.flatMap((p) => 'local' in p ? [p.local.section] : []));
  const parts = [primary];
  let blocked = false;
  if (scope.filter((p) => p.roles.includes('number')).length === 1) {
    for (const part of scope) {
      if (part === primary || ('local' in part && ('local' in primary || sections.size > 1))) continue;
      if ('source' in primary && 'source' in part && primary.source.origin !== location.origin &&
          part.source.origin !== primary.source.origin && part.source.origin !== location.origin) continue;
      if (part.roles.some((r) => scope.some((p) => p !== part && p.roles.includes(r)))) continue;
      parts.push(part);
    }
  }
  const origins = [...new Set(parts.flatMap((p) => 'source' in p && p.source.origin !== location.origin ? [p.source.origin] : []))].sort();
  const cvv = parts.find((p) => p.roles.includes('code'));
  const code = cvv && ('local' in cvv ? cvv.local.code : cvv.element);
  const roles = parts.flatMap((p) => p.roles);
  if (origins.length > 1 || (roles.includes('expiry') && (roles.includes('month') || roles.includes('year')))) blocked = true;
  return { number, code, parts, origins, blocked };
}

export function samePlan(a: CardPlan, b: CardPlan) {
  return a.number === b.number && a.code === b.code && a.blocked === b.blocked && a.parts.length === b.parts.length &&
    a.parts.every((part, i) => {
      const other = b.parts[i]!;
      if (part.scope !== other.scope) return false;
      if ('local' in part) return 'local' in other && sameGroup(part.local, other.local);
      return 'source' in other && part.element === other.element && part.source.key === other.source.key &&
        part.source.frameId === other.source.frameId && part.source.index === other.source.index && part.source.origin === other.source.origin;
    });
}

export function matchesClick(plan: CardPlan, field: Element | null, frame?: number) {
  if (frame) return plan.parts.some((part) => 'source' in part && part.source.frameId === frame);
  return plan.parts.some((part) => 'local' in part ? targetForField(part.local, field) : field === part.element);
}

/** No unrelated field, including the CVV, may travel to a document. */
export function dataFor(roles: CardRole[], data: CardData): Partial<CardData> {
  const out: Partial<CardData> = {};
  if (roles.includes('number')) out.number = data.number;
  if (roles.includes('name') && data.cardholderName) out.cardholderName = data.cardholderName;
  if (data.expYear && data.expMonth) {
    if (roles.includes('expiry') || roles.includes('month')) out.expMonth = data.expMonth;
    if (roles.includes('expiry') || roles.includes('year')) out.expYear = data.expYear;
  }
  return out;
}

export async function ready(plan: CardPlan) {
  if (plan.blocked) return false;
  const checked = await Promise.all(plan.parts.map((p) => 'local' in p || requestFrame(p.source, { check: true })));
  return checked.every(Boolean);
}

export async function fillPlan(plan: CardPlan, data: CardData, current: () => boolean) {
  if (!await ready(plan) || !current()) return false;
  // Number first. If the site refuses it, stop before disclosing any other fields.
  for (const part of plan.parts) {
    const fields = dataFor(part.roles, data);
    if (!Object.keys(fields).length) continue;
    if (!current()) return false;
    if ('local' in part) {
      if (part.local.number) {
        if (!fillCard({ ...part.local, number: part.local.number }, data)) return false;
      } else if (!writeCardGroup(part.local, fields)) return false;
    } else if (!await requestFrame(part.source, { data: fields })) return false;
  }
  return current();
}

export async function fillPlanCode(plan: CardPlan, code: string, current: () => boolean | Promise<boolean>) {
  const part = plan.parts.find((p) => p.roles.includes('code'));
  if (!part || !await ready(plan) || !await current()) return false;
  return 'local' in part ? writeGroupCode(part.local, code) : requestFrame(part.source, { code });
}
