import { replyErrorMessage } from './bridge-status';
import { secureOrigin } from './card-frame-bridge';
import { t } from './i18n';
import { CARD_COMMANDS, type CardAction, type CardSummary, type Reply, type Request } from './protocol';

export type CardMenu = { page: string; cards: CardSummary[] };
export type CardPick = { trigger: 'card'; page: string; action: CardAction; id: string; frame?: number };

export const cardLabel = (card: CardSummary) => `${card.brand || t('cards.card')} •••• ${card.last4}`;
export const cardActions = {
  fill: 'cards.fill',
  number: 'cards.copyNumber',
  expiry: 'cards.copyExpiry',
  cvv: 'cards.copyCode',
} as const;

/** All card requests use the top document's browser-supplied address. Never forward the path,
 * page-supplied URLs, or the login protocol's more permissive fallback to the tab's URL. */
export function cardRequest(message: Request, tabId: number, frameId?: number, url?: string, incognito = false) {
  if (frameId !== 0 || !url || !message.checkout || !/^[0-9a-f-]{36}$/i.test(message.checkout)) return null;
  const site = secureOrigin(url);
  if (!site) return null;
  const { command, query, field } = message;
  if (incognito && command === 'cardUsed') return null;
  if (!CARD_COMMANDS.some((c) => c === command)) return null;
  const origins = message.cardOrigins;
  if (origins && (!Array.isArray(origins) || origins.length > 4 || origins.some((raw) => {
    return typeof raw !== 'string' || !raw || raw !== secureOrigin(raw) || raw === site;
  }))) return null;
  const base = { command, url: site, checkout: `${tabId}:${message.checkout}`,
    ...(origins?.length && { cardOrigins: [...new Set(origins)].sort() }) };
  if (command === 'cards') return { ...base, foreground: message.foreground === true, silent: message.silent === true };
  if (!query) return null;
  if (command === 'copyCard') {
    if (field !== 'number' && field !== 'expiry' && field !== 'cvv') return null;
    return { ...base, query, field };
  }
  return { ...base, query };
}

export function cardError(reply: Reply): string {
  switch (reply.code) {
    case 'vault_locked': return t('cards.unlock');
    case 'card_reprompt': return t('cards.reprompt');
    case 'card_unavailable': return t('cards.unavailable');
    case 'card_denied': return t('cards.denied');
    case 'card_changed': return t('cards.changed');
  }
  if (reply.ok || /unsupported request/i.test(reply.error ?? '')) return t('cards.update');
  return replyErrorMessage(reply);
}
