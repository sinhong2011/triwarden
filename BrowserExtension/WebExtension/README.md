# Triwarden browser extension

WXT + Solid content/background scripts for Chrome, Firefox and Safari. The native app decides matches, Touch ID and saves; this package is the page UI and bridge relay.

## Payment cards

Save a card in Triwarden and open a checkout on an HTTPS page. Use the icon next to the card number
to choose a card. On browsers with context menus, right-click and open **Triwarden › Payment cards**
to fill a card or copy a field. The card last filled successfully on this exact HTTPS site appears
first with **Last used here**. You still choose and approve a card each time. The app keeps this
preference encrypted on this device. Private windows skip recording it.

Payment fields can be on the merchant's page or in one or more visible HTTPS frames embedded
directly by the merchant. The picker and app prompt identify the merchant and any separate payment
provider. Check both before approving. Each frame receives only its own fields. For nested frames,
ambiguous fields or a provider the extension cannot verify, copy individual fields from Triwarden.

The picker and context menu use masked summaries. The background supplies the origin and tab ID.
The app asks for approval before returning a card, and the initial response omits the security code.
One separate security-code action for this checkout and the same recipients can reuse the approval within 60 seconds.
Copy commands use the app's protected clipboard and never return the copied value.

## Localization

User-visible strings live in `locales/` (`en` is the source of truth). `@wxt-dev/i18n` builds Chrome/Firefox `_locales/*/messages.json` at prepare/build. The UI follows the **browser UI language** — there is no in-extension language setting.

First locales: `en`, `zh_TW` (Traditional Chinese / zh-Hant), `zh_CN` (Simplified / zh-Hans), `ja`. More app locales (ko, fr, es, th) can reuse the same files later.

Call `t('overlay.noLogins')` from `lib/i18n.ts` (falls back to English in Vitest when `browser.i18n` is absent).

### Bridge errors

When Triwarden is unreachable, the native host returns stable `code` values (`app_not_running`, `connection_disabled`) plus an English `error` string for logs. The extension **translates from `code`** so the Safari banner and overlay notes match the browser language. Other failures still show the app's `error` text (already localized to the app locale). See `lib/bridge-status.ts`.

Store listing copy for Chrome Web Store / Firefox Add-ons can reuse the same locale set in a separate upload step.
