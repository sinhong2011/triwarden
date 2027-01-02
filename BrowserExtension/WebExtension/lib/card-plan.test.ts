// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CardRole } from './card-fields';
import type { FrameAction, FrameSource } from './card-frame-bridge';

type Delivery = Pick<FrameSource, 'frameId' | 'key' | 'index' | 'origin'> & { action: FrameAction };
const send = vi.fn(async (_message: { cardDelivery: Delivery }) => true);
vi.mock('wxt/browser', () => ({ browser: { runtime: { sendMessage: send } } }));
const { CardFrames, dataFor, fillPlan, fillPlanCode, matchesClick, ready } = await import('./card-plan');

const card = { number: '4111111111111111', cardholderName: 'Sam Lee', expMonth: '08', expYear: '2031' };
const processor = 'https://pay.example';
const frame = `<iframe src="${processor}/field"></iframe>`;
const other = '<iframe src="https://other.example/field"></iframe>';
const calls = () => send.mock.calls.map(([message]) => message.cardDelivery);
const writes = () => calls().filter(({ action }) => !('check' in action));

HTMLElement.prototype.getBoundingClientRect = () => new DOMRect(20, 30, 220, 40);
beforeEach(() => { send.mockReset().mockResolvedValue(true); });
afterEach(() => { document.body.innerHTML = ''; });

function checkout(html: string, ...roles: CardRole[][]) {
  document.body.innerHTML = html;
  const frames = new CardFrames();
  const elements = [...document.querySelectorAll('iframe')];
  const sources: FrameSource[] = elements.map((element, index) => ({
    key: 'document-' + index, frameId: index + 10, index, roles: roles[index]!,
    origin: new URL(element.src).origin,
  }));
  sources.forEach((source) => frames.update(source));
  return { frames, elements, sources };
}

describe('routing across checkout fields', () => {
  it('sends only the requested date parts and never includes unrelated fields', () => {
    const data = { ...card, code: '123' };
    expect(dataFor(['number', 'code'], data)).toEqual({ number: card.number });
    expect(dataFor(['name'], data)).toEqual({ cardholderName: card.cardholderName });
    expect(dataFor(['month'], data)).toEqual({ expMonth: '08' });
    expect(dataFor(['year'], data)).toEqual({ expYear: '2031' });
    expect(dataFor(['expiry'], data)).toEqual({ expMonth: '08', expYear: '2031' });
    expect(dataFor(['code'], data)).toEqual({});
    expect(dataFor(['expiry'], { number: card.number, expMonth: '08' })).toEqual({});
  });

  it('checks each document, fills the number first and reserves CVV for a separate action', async () => {
    const { frames, elements } = checkout(`<form><input autocomplete=cc-name>${frame.repeat(4)}</form>`,
      ['month'], ['number'], ['year'], ['code']);
    const plan = frames.plans()[0]!;
    const current = () => frames.valid(plan);
    expect(plan.origins).toEqual([processor]);
    expect(plan.number).toBe(elements[1]);
    expect(plan.code).toBe(elements[3]);
    expect(await fillPlan(plan, card, current)).toBe(true);
    expect(calls().slice(0, 4).map((d) => d.action)).toEqual(Array(4).fill({ check: true }));
    expect(writes()).toEqual([
      { key: 'document-1', frameId: 11, index: 1, origin: processor, action: { data: { number: card.number } } },
      { key: 'document-0', frameId: 10, index: 0, origin: processor, action: { data: { expMonth: '08' } } },
      { key: 'document-2', frameId: 12, index: 2, origin: processor, action: { data: { expYear: '2031' } } },
    ]);
    expect(document.querySelector('input')!.value).toBe(card.cardholderName);
    send.mockClear();
    expect(await fillPlanCode(plan, '052', current)).toBe(true);
    expect(writes()).toEqual([
      { key: 'document-3', frameId: 13, index: 3, origin: processor, action: { code: '052' } },
    ]);
  });

  it('keeps separate forms isolated and identifies a right click by field or browser frame ID', async () => {
    const { frames, elements } = checkout(`
      <form><input id=a autocomplete=cc-name>${frame}${frame}</form>
      <form><input id=b autocomplete=cc-number>${frame}<input id=c autocomplete=cc-csc></form>`,
      ['number'], ['code'], ['expiry']);
    const plans = frames.plans();
    expect(plans).toHaveLength(2);
    const first = plans.find((p) => p.number === elements[0])!;
    const second = plans.find((p) => p.number === document.getElementById('b'))!;
    expect(matchesClick(first, null, 11)).toBe(true);
    expect(matchesClick(first, document.getElementById('a'))).toBe(true);
    expect(matchesClick(second, null, 11)).toBe(false);
    expect(matchesClick(second, elements[2]!)).toBe(true);
    expect(matchesClick(second, document.getElementById('a'))).toBe(false);
    expect(await fillPlan(second, card, () => frames.valid(second))).toBe(true);
    expect(writes()).toMatchObject([{ frameId: 12, action: { data: { expMonth: '08', expYear: '2031' } } }]);
    expect((document.getElementById('a') as HTMLInputElement).value).toBe('');
    expect((document.getElementById('b') as HTMLInputElement).value).toBe(card.number);
    expect(await fillPlanCode(second, '123', () => frames.valid(second))).toBe(true);
    expect((document.getElementById('c') as HTMLInputElement).value).toBe('123');
    expect(calls().every((d) => d.frameId === 12)).toBe(true);
  });

  it('never joins separate autocomplete sections through a shared iframe', async () => {
    const { frames } = checkout(`<form><input autocomplete="section-a cc-name">${frame}
      <input autocomplete="section-b cc-csc"></form>`, ['number']);
    const plan = frames.plans()[0]!;
    expect(plan.code).toBeUndefined();
    expect(await fillPlan(plan, card, () => frames.valid(plan))).toBe(true);
    expect(document.querySelector('input')!.value).toBe('');
  });

  it('does not send any part of a hosted card to a second provider', async () => {
    const { frames } = checkout(`<form>${frame}${other}${frame}</form>`, ['number'], ['expiry'], ['code']);
    const plan = frames.plans()[0]!;
    expect(plan.origins).toEqual([processor]);
    expect(await fillPlan(plan, card, () => frames.valid(plan))).toBe(true);
    expect(calls().every((d) => d.origin === processor)).toBe(true);
    expect(writes()).toMatchObject([{ frameId: 10, action: { data: { number: card.number } } }]);
  });

  it('blocks two external recipients for a local number and conflicting expiry formats', async () => {
    for (const [frame2, roles] of [[other, ['code']], [frame, ['year']]] as const) {
      const { frames } = checkout(`<form><input autocomplete=cc-number>${frame}${frame2}</form>`, ['expiry'], [...roles]);
      const plan = frames.plans()[0]!;
      expect(plan.blocked).toBe(true);
      expect(await fillPlan(plan, card, () => frames.valid(plan))).toBe(false);
      expect(await fillPlanCode(plan, '123', () => frames.valid(plan))).toBe(false);
      expect(document.querySelector('input')!.value).toBe('');
    }
    expect(send).not.toHaveBeenCalled();
  });

  it('does not choose between duplicate CVV fields or attach a code to one of two number frames', async () => {
    const duplicates = checkout(frame.repeat(3), ['number'], ['code'], ['code']);
    const plan = duplicates.frames.plans()[0]!;
    expect(plan.code).toBeUndefined();
    expect(await fillPlanCode(plan, '123', () => duplicates.frames.valid(plan))).toBe(false);
    const cards = checkout(frame.repeat(3), ['number'], ['code'], ['number']);
    expect(cards.frames.plans().map((p) => p.code)).toEqual([undefined, undefined]);
    expect(send).not.toHaveBeenCalled();
  });
});

describe('document identity and readiness', () => {
  it('invalidates a changed document, removed frame and replacement at the same index', async () => {
    const { frames, elements, sources } = checkout(frame, ['number']);
    const original = frames.plans()[0]!;
    frames.update({ ...sources[0]!, key: 'new-document' });
    expect(frames.valid(original)).toBe(false);
    const changed = frames.plans()[0]!;
    elements[0]!.replaceWith(elements[0]!.cloneNode());
    expect(frames.valid(changed)).toBe(false);
    expect(frames.plans()).toEqual([]);
    expect(await fillPlan(changed, card, () => frames.valid(changed))).toBe(false);
    expect(writes()).toEqual([]);
  });

  it('does not invalidate an approval on a repeated report for the same fields', () => {
    const { frames, sources } = checkout(frame.repeat(3), ['number'], ['expiry'], ['code']);
    const plan = frames.plans()[0]!;
    frames.update({ ...sources[1]! });
    expect(frames.valid(plan)).toBe(true);
    frames.update({ ...sources[1]!, roles: [] });
    expect(frames.valid(plan)).toBe(false);
  });

  it('stops before any write when even one document fails the preflight check', async () => {
    const { frames } = checkout(frame.repeat(2), ['number'], ['expiry']);
    const plan = frames.plans()[0]!;
    send.mockImplementation(async ({ cardDelivery }) => cardDelivery.frameId !== 11);
    expect(await ready(plan)).toBe(false);
    expect(await fillPlan(plan, card, () => frames.valid(plan))).toBe(false);
    expect(writes()).toEqual([]);
  });

  it('does not release optional fields after a number is rejected', async () => {
    const { frames } = checkout(`<form>${frame}${frame}<input autocomplete=cc-name></form>`, ['number'], ['expiry']);
    const plan = frames.plans()[0]!;
    send.mockImplementation(async ({ cardDelivery }) => 'check' in cardDelivery.action);
    expect(await fillPlan(plan, card, () => frames.valid(plan))).toBe(false);
    expect(writes()).toMatchObject([{ action: { data: { number: card.number } } }]);
    expect(document.querySelector('input')!.value).toBe('');
  });

  it('rechecks the approved document between deliveries', async () => {
    const { frames, sources } = checkout(frame.repeat(2), ['number'], ['expiry']);
    const plan = frames.plans()[0]!;
    send.mockImplementation(async ({ cardDelivery }) => {
      if ('data' in cardDelivery.action) frames.update({ ...sources[1]!, key: 'new-expiry' });
      return true;
    });
    expect(await fillPlan(plan, card, () => frames.valid(plan))).toBe(false);
    expect(writes()).toMatchObject([{ frameId: 10, action: { data: { number: card.number } } }]);
  });

  it.each(['hidden', 'aria-hidden=true', 'sandbox="allow-scripts"', 'srcdoc="ignored"', 'style="opacity:0"'])(
    'excludes inaccessible frames (%s)', (attr) => {
      const { frames } = checkout(frame.replace('<iframe', '<iframe ' + attr), ['number']);
      expect(frames.plans()).toEqual([]);
    },
  );

  it('rejects offscreen frames and reports for an unexpected origin', () => {
    const { frames, elements, sources } = checkout(frame, ['number']);
    frames.update({ ...sources[0]!, origin: 'https://other.example' });
    expect(frames.plans()).toEqual([]);
    elements[0]!.getBoundingClientRect = () => new DOMRect(-500, -200, 40, 20);
    frames.update(sources[0]!);
    expect(frames.plans()).toEqual([]);
  });

  it('does not offer a field below the viewport when only the iframe edge is visible', () => {
    const { frames, elements, sources } = checkout(frame, ['number']);
    elements[0]!.getBoundingClientRect = () => new DOMRect(10, innerHeight - 15, 300, 500);
    frames.update({ ...sources[0]!, number: { left: 10, top: 60, width: 270, height: 40 } });
    expect(frames.plans()).toEqual([]);
  });
});
