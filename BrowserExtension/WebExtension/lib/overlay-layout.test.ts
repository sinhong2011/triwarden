// @vitest-environment jsdom
import { describe, expect, it, vi } from 'vitest';
import {
  adoptShadowStyles,
  applyMenuDrag,
  generateMenuPlace,
  ICON_OUTSIDE_GAP,
  iconPosition,
  menuLeft,
  menuLeftNearIcon,
  menuVertical,
  menuVerticalGenerate,
  pinOverlayHost,
  pinToTopLayer,
  SYSTEM_AUTOFILL_ICON_CLEARANCE,
} from './overlay-layout';

const field = { left: 100, right: 300, top: 40, height: 42 } as DOMRect;

describe('overlay placement', () => {
  it('places every icon just outside the trailing edge of the field', () => {
    // LTR: past the right edge with a gap. RTL: the 22px icon ends ICON_OUTSIDE_GAP before the left edge.
    expect(iconPosition(field, false)).toMatchObject({ left: `${300 + ICON_OUTSIDE_GAP}px`, top: '50px' });
    expect(iconPosition(field, true)).toMatchObject({ left: `${100 - 22 - ICON_OUTSIDE_GAP}px`, top: '50px' });
  });

  it('keeps the icon outside the value when the viewport has room beside the field', () => {
    const box = { left: 100, right: 400, top: 10, height: 32 } as DOMRect;
    const ltr = Number.parseFloat(iconPosition(box, false, 1200).left);
    const rtl = Number.parseFloat(iconPosition(box, true, 1200).left);
    expect(ltr).toBeGreaterThanOrEqual(box.right + ICON_OUTSIDE_GAP);
    expect(rtl + 22).toBeLessThanOrEqual(box.left - ICON_OUTSIDE_GAP);
  });

  it('pulls a left-to-right icon back inside the viewport without covering the native decoration', () => {
    const viewport = 1600;
    // Preferred 1576 needs a gap; the viewport margin shrinks it to flush (1570) and keeps it outside.
    const shrink = { left: 100, right: 1570, top: 40, height: 42 } as DOMRect;
    expect(iconPosition(shrink, false, viewport).left).toBe('1570px');

    // No room outside: sit clear of the trailing ~28px native control (1572 - 28 - 22).
    const flush = { left: 100, right: 1572, top: 40, height: 42 } as DOMRect;
    expect(iconPosition(flush, false, viewport).left).toBe(`${1572 - SYSTEM_AUTOFILL_ICON_CLEARANCE - 22}px`);

    // Field runs past the viewport, so the decoration is off-screen. Keep the icon clickable.
    const past = { left: 100, right: 2000, top: 40, height: 42 } as DOMRect;
    expect(iconPosition(past, false, viewport).left).toBe(`${viewport - 22 - 8}px`);
  });

  it('mirrors viewport clamping for right-to-left fields', () => {
    const viewport = 1600;
    // Preferred is 4px with the gap; the 8px margin still leaves the icon outside the field.
    const shrink = { left: 32, right: 300, top: 40, height: 42 } as DOMRect;
    expect(iconPosition(shrink, true, viewport).left).toBe('8px');

    // No room outside: start just after the native control on the trailing (left) edge.
    const flush = { left: 10, right: 200, top: 40, height: 42 } as DOMRect;
    expect(iconPosition(flush, true, viewport).left).toBe(`${10 + SYSTEM_AUTOFILL_ICON_CLEARANCE}px`);
  });

  it('aligns the menu to the field start in either direction', () => {
    const wideField = { left: 500, right: 800 };
    expect(menuLeft(wideField, 332, false, 1440)).toBe('500px');
    expect(menuLeft(wideField, 332, true, 1440)).toBe('468px');
  });

  it('keeps the menu inside the viewport', () => {
    expect(menuLeft({ left: -20, right: 100 }, 332, false, 800)).toBe('8px');
    expect(menuLeft({ left: 700, right: 900 }, 332, true, 800)).toBe('460px');
  });


  it('prefers the menu above the field when there is room (system AutoFill owns below)', () => {
    const mid = { top: 400, bottom: 442 };
    // top = 400 - 6 - 200 = 194
    expect(menuVertical(mid, 200, 900)).toEqual({ top: '194px', above: true });
  });

  it('falls back below when the space above is too tight', () => {
    const nearTop = { top: 40, bottom: 82 };
    expect(menuVertical(nearTop, 200, 900)).toEqual({ top: '88px', above: false });
  });

  it('picks the larger side when neither fits the full menu height', () => {
    const cramped = { top: 80, bottom: 120 };
    // aboveRoom = 68, belowRoom = 200 - 120 - 12 = 68 → above preferred when tied via >=
    expect(menuVertical(cramped, 200, 200)).toEqual({ top: '8px', above: true }); // clamped
    expect(menuVertical(cramped, 200, 400)).toEqual({ top: '126px', above: false });
  });
});

describe('generateMenuPlace', () => {
  const viewport = { width: 1200, height: 800 };
  const field = { left: 100, right: 400, top: 300, bottom: 340 };
  const confirm = { left: 100, right: 400, top: 360, bottom: 400 };

  it('sits above the new password when it fits, ending at the outside icon', () => {
    const p = generateMenuPlace(field, confirm, 280, 110, viewport, false);
    expect(p.vertical).toEqual({ top: `${300 - 6 - 110}px`, above: true });
    const iconLeft = 400 + ICON_OUTSIDE_GAP;
    expect(p.left).toBe(menuLeftNearIcon(iconLeft, 280, false, 1200));
  });

  it('anchors the menu to the icon after the viewport pulls that icon inward', () => {
    const narrow = { width: 500, height: 800 };
    const edge = { left: 400, right: 490, top: 300, bottom: 340 };
    const iconLeft = 490 - SYSTEM_AUTOFILL_ICON_CLEARANCE - 22;
    const p = generateMenuPlace(edge, null, 200, 110, narrow, false);
    expect(p.left).toBe(menuLeftNearIcon(iconLeft, 200, false, narrow.width));
  });

  it('goes below the confirm field, never over it, when there is no room above', () => {
    const high = { ...field, top: 40, bottom: 80 };
    const below = { ...confirm, top: 100, bottom: 140 };
    const p = generateMenuPlace(high, below, 280, 110, viewport, false);
    expect(p.vertical).toEqual({ top: `${140 + 6}px`, above: false });
  });

  it('stays inside the viewport', () => {
    const p = generateMenuPlace({ left: 0, right: 120, top: 300, bottom: 340 }, null, 280, 110, viewport, false);
    expect(p.left).toBe('8px');
  });

  it('menuVerticalGenerate matches generateMenuPlace vertical', () => {
    expect(menuVerticalGenerate(field, confirm, 110, 800)).toEqual({ top: '184px', above: true });
  });
});

describe('pinOverlayHost', () => {
  it('forces a viewport-sized host so absolute menus are not stuck at the origin', () => {
    const host = document.createElement('div');
    const box = document.createElement('div');
    // Simulate WXT's overlay defaults that Safari mishandles.
    host.style.position = 'relative';
    host.style.width = '0';
    host.style.height = '0';
    pinOverlayHost(host, box);
    expect(host.style.getPropertyValue('position')).toBe('fixed');
    expect(host.style.getPropertyPriority('position')).toBe('important');
    expect(host.style.getPropertyValue('pointer-events')).toBe('none');
    expect(host.style.getPropertyValue('top')).toBe('0px');
    expect(host.style.getPropertyValue('background')).toBe('transparent');
    expect(host.style.getPropertyPriority('background')).toBe('important');
    expect(host.style.getPropertyValue('color')).toBe('inherit');
    expect(host.style.getPropertyPriority('color')).toBe('important');
    expect(host.style.getPropertyValue('outline')).toBe('none');
    expect(host.style.getPropertyPriority('outline')).toBe('important');
    expect(host.style.getPropertyValue('box-shadow')).toBe('none');
    expect(host.style.getPropertyPriority('box-shadow')).toBe('important');
    expect(box.style.getPropertyValue('position')).toBe('absolute');
    expect(box.style.getPropertyValue('pointer-events')).toBe('none');
    expect(box.style.getPropertyPriority('top')).toBe('important');
  });
});

describe('applyMenuDrag', () => {
  const vp = { width: 1000, height: 800 };

  it('shifts from the anchored place by the drag delta', () => {
    expect(applyMenuDrag(100, 200, 40, -30, 300, 140, vp)).toEqual({ left: '140px', top: '170px' });
  });

  it('keeps the dragged menu inside the viewport', () => {
    expect(applyMenuDrag(100, 200, 900, 900, 300, 140, vp)).toEqual({ left: '692px', top: '652px' });
    expect(applyMenuDrag(100, 200, -500, -500, 300, 140, vp)).toEqual({ left: '8px', top: '8px' });
  });
});

describe('pinToTopLayer', () => {
  /** jsdom has no Popover API: a host that records show/hide stands in for it. */
  function fakeHost() {
    const host = document.createElement('div') as unknown as HTMLElement & { open: boolean };
    host.open = false;
    host.showPopover = vi.fn(() => void (host.open = true));
    host.hidePopover = vi.fn(() => void (host.open = false));
    host.matches = ((sel: string) => (sel === ':popover-open' ? host.open : false)) as typeof host.matches;
    return host;
  }
  const frame = () => new Promise((r) => requestAnimationFrame(() => r(null)));

  it('does nothing where the Popover API is missing', () => {
    const host = document.createElement('div');
    expect(() => pinToTopLayer(host)()).not.toThrow();
    expect(host.hasAttribute('popover')).toBe(false);
  });

  it('shows the host as a manual popover and raises it again when the page opens a popover or dialog', async () => {
    const host = fakeHost();
    const unpin = pinToTopLayer(host);
    expect(host.getAttribute('popover')).toBe('manual');
    expect(host.showPopover).toHaveBeenCalledTimes(1);

    const page = document.createElement('div');
    document.body.append(page);
    const toggle = new Event('toggle');
    Object.assign(toggle, { newState: 'open' });
    page.dispatchEvent(toggle); // toggle does not bubble but the listener is a capture one on document
    await frame();
    expect(host.hidePopover).toHaveBeenCalledTimes(1);
    expect(host.showPopover).toHaveBeenCalledTimes(2);

    const dialog = document.createElement('dialog');
    document.body.append(dialog);
    dialog.setAttribute('open', '');
    await new Promise((r) => setTimeout(r, 0));
    await frame();
    expect(host.showPopover).toHaveBeenCalledTimes(3);

    unpin();
    page.dispatchEvent(toggle);
    await frame();
    expect(host.showPopover).toHaveBeenCalledTimes(3);
  });

  it('ignores its own toggle', async () => {
    const host = fakeHost();
    document.body.append(host);
    const unpin = pinToTopLayer(host);
    const toggle = new Event('toggle');
    Object.assign(toggle, { newState: 'open' });
    host.dispatchEvent(toggle);
    await frame();
    expect(host.showPopover).toHaveBeenCalledTimes(1);
    unpin();
  });
});

describe('adoptShadowStyles', () => {
  function makeShadow(cssBlocks: string[]) {
    const host = document.createElement('div');
    const shadow = host.attachShadow({ mode: 'open' });
    for (const css of cssBlocks) {
      const style = document.createElement('style');
      style.textContent = css;
      shadow.appendChild(style);
    }
    return shadow;
  }

  it('moves <style> rules into adoptedStyleSheets and removes <style>', () => {
    const shadow = makeShadow([':host { all: initial !important; }', '.menu { color: red; }']);
    const existing = { css: 'existing' } as unknown as CSSStyleSheet;
    let adopted: CSSStyleSheet[] = [existing];
    Object.defineProperty(shadow, 'adoptedStyleSheets', {
      configurable: true,
      get: () => adopted,
      set: (v: CSSStyleSheet[]) => {
        adopted = v;
      },
    });
    const replaced: string[] = [];
    class FakeSheet {
      replaceSync(text: string) {
        replaced.push(text);
      }
    }
    vi.stubGlobal('CSSStyleSheet', FakeSheet);
    try {
      expect(adoptShadowStyles(shadow)).toBe(true);
      expect(shadow.querySelectorAll('style')).toHaveLength(0);
      expect(adopted).toHaveLength(2);
      expect(adopted[0]).toBe(existing);
      expect(adopted[1]).toBeInstanceOf(FakeSheet);
      expect(replaced).toEqual([':host { all: initial !important; }\n.menu { color: red; }']);
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it('keeps <style> intact when adoptedStyleSheets throws (e.g. Firefox Xray wrapper)', () => {
    const shadow = makeShadow([':host { background: transparent; }']);
    Object.defineProperty(shadow, 'adoptedStyleSheets', {
      configurable: true,
      get: () => {
        throw new Error('Accessing from Xray wrapper is not supported.');
      },
      set: () => {
        throw new Error('Accessing from Xray wrapper is not supported.');
      },
    });
    class FakeSheet {
      replaceSync() {}
    }
    vi.stubGlobal('CSSStyleSheet', FakeSheet);
    try {
      expect(adoptShadowStyles(shadow)).toBe(false);
      expect(shadow.querySelectorAll('style')).toHaveLength(1);
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it('returns false when there are no <style> elements', () => {
    const shadow = makeShadow([]);
    expect(adoptShadowStyles(shadow)).toBe(false);
  });
});
