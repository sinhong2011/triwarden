/** What the Triwarden app answers (see CLIBridge.swift); the extension never decides anything itself. */
/**
 * `totpPeriod` is set when the login has a one-time code: its period in seconds, enough to draw a countdown.
 * `icon` is the site's icon as base64 PNG, when the app has it. `code` is the current one-time code, only when asked
 * for (`codes` on the request, sent by code fields).
 */
export type Row = {
  id: string;
  name: string;
  detail?: string;
  totpPeriod?: number;
  icon?: string;
  code?: string;
  /** The login's address is exactly this site (sorted first by the app). */
  exact?: boolean;
  /** Passkeys are selected in macOS AutoFill. A login may also have a password. */
  passkey?: boolean;
  /** Whether the app has a nonempty password to fill. Older helpers omit this. */
  hasPassword?: boolean;
  /** `pending`: display label, including the server for accounts with the same email. */
  account?: string;
  /** `pending`: the destination ID is stable even if its label changes. */
  accountID?: string;
  /** `pending`: a previous save attempt's folder. Its name requires approval. */
  folderID?: string;
  /** `pending`: present when several logins matched. Only currently available choices are listed. */
  loginChoices?: Row[];
  /** An explicitly attempted choice. An empty string means Save as New. */
  loginChoice?: string;
  /** `match` / `pending`: the login is a "Sign in with <provider>" login, not a password (canonical id: `google`, `apple`, …). */
  provider?: string;
};

/** Keep older password logins working, but don't infer a password from a passkey. */
export function canFillPassword(row: Row): boolean {
  return !row.provider && (row.hasPassword ?? !row.passkey);
}

/** Options echoed by `generate` (and accepted on the request) — same keys as the app Generator prefs. */
export type GeneratorOptions = {
  /** Password character count, or passphrase word count. */
  length?: number;
  uppercase?: boolean;
  lowercase?: boolean;
  digits?: boolean;
  symbols?: boolean;
  avoidAmbiguous?: boolean;
  minNumbers?: number;
  minSpecial?: number;
  separator?: string;
  capitalize?: boolean;
  includeNumber?: boolean;
  /** Entropy estimate in bits for the strength meter. */
  entropyBits?: number;
};

/** The app issues opaque IDs. Only an approved fill returns CardData, which never holds the security code. */
export type CardSummary = {
  id: string;
  lastUsed?: boolean;
  brand: string;
  last4: string;
  expired: boolean;
  hasCode: boolean;
  hasExpiry: boolean;
};
export type CardData = { number: string; cardholderName?: string; expMonth?: string; expYear?: string };
export type CardAction = 'fill' | 'number' | 'expiry' | 'cvv';
export type Reply = {
  ok: boolean;
  cards?: CardSummary[];
  canFillCardFrames?: boolean;
  card?: CardData;
  error?: string;
  /** Machine-readable failure: `app_not_running`, `connection_disabled`, `vault_locked`, … */
  code?: string;
  rows?: Row[];
  /** `match`: the Browser setting "Show suggestions when a field is focused". */
  autoShow?: boolean;
  /** `match`: this app answers `search` (the extension updates separately, and an older app doesn't). */
  canSearch?: boolean;
  /** `pending`: the app supports "folders" for this account and saving a new login to a folder. */
  canChooseFolder?: boolean;
  /** `pending`: unlocked destinations (`id`, `name` = display label), when there's a choice. */
  accounts?: Row[];
  /** `pending`: the app understands "shown" without treating it as Not Now. */
  canReportShown?: boolean;
  username?: string;
  password?: string;
  /** `fill` only: the current one-time code, how many seconds it has left, and its period. */
  totp?: string;
  totpRemaining?: number;
  totpPeriod?: number;
  /** `fill`: the app also put the one-time code on the clipboard (same approval as the fill). */
  totpCopied?: boolean;
  /** `generate`: the fresh password or passphrase. `fillCardCode`: the separately requested security code. `pending` save: done or saved_pending_sync. */
  value?: string;
} & GeneratorOptions;

/** `pending`: logins waiting to be saved for this site (rows: `name` = login it updates, `detail` = username); with
 *  `query` (a row id) with "save" or "never" answers it. "shown" acknowledges the card when canReportShown is set. */
// `search`: logins for any site, by `query`. `remember`: add this site to the login a `fill` + `remember` was approved for.
export const CARD_COMMANDS = ['cards', 'fillCard', 'fillCardCode', 'copyCard', 'cardUsed'] as const;
export type CardCommand = typeof CARD_COMMANDS[number];
export type Command = 'match' | 'fill' | 'save' | 'copy' | 'generate' | 'pending' | 'search' | 'remember' | CardCommand;
export const COMMANDS: ReadonlySet<string> = new Set<Command>([
  'match', 'fill', 'save', 'copy', 'generate', 'pending', 'search', 'remember', ...CARD_COMMANDS,
]);

export type Request = {
  command: Command;
  /** Cards only. Fresh for each checkout, scoped to the sending tab by the background script. */
  checkout?: string;
  /** Additional verified HTTPS origins shown to the user on approval. */
  cardOrigins?: string[];
  query?: string;
  /** `pending` Save or folders: the unlocked account (an `accounts` id) to save a new login to. */
  account?: string;
  /** `pending` Save: omit to keep the destination, send '' to clear a previous folder. */
  folder?: string;
  /** Required on ambiguous saves. Use an opaque loginChoices ID to update or '' to create. */
  loginChoice?: string;
  username?: string;
  password?: string;
  /** `save`: the old password on a change-password form (current, new, confirm). It names the login to update. */
  currentPassword?: string;
  /** `save`: the sign-in provider used instead of a password (canonical id: `google`, `apple`, …). */
  provider?: string;
  /** `get` / `copy` / `generate`: for generate, `passphrase` asks for a passphrase instead of a password. */
  field?: string;
  /** A code field: only match, search or fill logins with a one-time code. */
  codes?: boolean;
  /** The background menu can copy codes from entries that have no password. Never requests digits. */
  includeCodeOnly?: boolean;
  /** `match`: this extension can guide passkey-only logins to macOS AutoFill. */
  includePasskeys?: boolean;
  /** The person asked (icon or shortcut). With `codes`, also return the digits. A field that only took focus never sets this. */
  reveal?: boolean;
  /**
   * `match`: the person asked to fill (icon or shortcut). The app brings its window forward when the
   * vault is locked. Omit on background match (right-click menu rebuild).
   */
  foreground?: boolean;
  /** `match`: rebuilding the right-click menu — do not open unlock while locked. */
  silent?: boolean;
  /**
   * `fill`: `false` when this page has a one-time-code field (the code goes in the form). `true` asks
   * the app to copy the code with this fill's approval when the Browser setting is on. Omit it and
   * the app still copies if the setting is on (older content scripts). The value never goes through
   * the extension's clipboard.
   */
  copyTotp?: boolean;
  /** `fill`: picked from a search, so the login may be for another site. The app always asks, naming this one. */
  anySite?: boolean;
  /** `fill` with `anySite`: that approval also covers the `remember` that follows. */
  remember?: boolean;
  /** `generate` password: optional length override (passphrase: word count). */
  length?: number;
  /** `generate` password charset / rules — persisted into the app's `generator` prefs when sent. */
  uppercase?: boolean;
  lowercase?: boolean;
  digits?: boolean;
  symbols?: boolean;
  avoidAmbiguous?: boolean;
  minNumbers?: number;
  minSpecial?: number;
  /** `generate` passphrase options — persisted into `passphraseGenerator` when sent. */
  separator?: string;
  capitalize?: boolean;
  includeNumber?: boolean;
};
