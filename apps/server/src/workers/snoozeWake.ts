import { effectiveMessage, type MailRulesStore } from "../mail/MailRules.js";
import { accountLevel, type NotificationCenter } from "../notifications/NotificationCenter.js";
import type { AccountRepository } from "./AccountRepository.js";
import type { SnoozeEntry } from "./SnoozeStore.js";

/** Pushes a woken snooze again, unless something since says it must stay quiet. */
export async function notifyWokenMessage(
  deps: {
    accounts: AccountRepository;
    notifications: Pick<NotificationCenter, "notifyOne">;
    rules?: MailRulesStore;
  },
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
  // Respects the per-account notification switch (#63); the user asked for
  // this reminder, so VIP-only and quiet hours do not hold it back.
  const account = await deps.accounts.getAccount(entry.accountId);
  if (!account || accountLevel(account) === "off") return;
  await deps.notifications.notifyOne("demo-user", message);
}
