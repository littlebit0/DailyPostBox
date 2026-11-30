import { effectiveMessage, type MailRulesStore } from "../mail/MailRules.js";
import type { PushNotifier } from "../notifications/PushNotifier.js";
import type { AccountRepository } from "./AccountRepository.js";
import type { SnoozeEntry } from "./SnoozeStore.js";

/** Pushes a woken snooze again, unless something since says it must stay quiet. */
export async function notifyWokenMessage(
  deps: { accounts: AccountRepository; push: PushNotifier; rules?: MailRulesStore },
  entry: SnoozeEntry
): Promise<void> {
  const message = (await deps.accounts.listInbox("demo-user")).find(
    (item) => item.accountId === entry.accountId &&
      item.providerMessageId === entry.messageKey
  );
  // The message may have been removed since it was snoozed.
  if (!message) return;
  // A sender blocked while the mail slept stays hidden and silent.
  if (deps.rules && !effectiveMessage(deps.rules.get(), message)) return;
  // Respects the per-account notification switch (#63).
  const account = await deps.accounts.getAccount(entry.accountId);
  if (!account || account.notificationsEnabled === false) return;
  await deps.push.notifyNewMessage(await deps.accounts.listPushTargets("demo-user"), message);
}
