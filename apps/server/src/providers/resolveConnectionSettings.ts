import type { MailAccount } from "../domain/types.js";
import { getProvider } from "./providerRegistry.js";

export function resolveIncomingSettings(account: MailAccount) {
  const provider = getProvider(account.providerId);
  return {
    ...provider.incoming,
    ...account.connectionOverride?.incoming
  };
}

export function resolveOutgoingSettings(account: MailAccount) {
  const provider = getProvider(account.providerId);
  return {
    ...provider.outgoing,
    ...account.connectionOverride?.outgoing
  };
}

// An explicit account override wins (a custom server set up by the user),
// then what the server itself reported at login (CAPABILITY), and only then
// the provider registry's guess.
export function supportsImapIdle(account: MailAccount): boolean {
  if (account.incomingProtocol !== "imap") return false;
  const override = account.connectionOverride?.incoming?.supportsIdle;
  if (override !== undefined) return override;
  const measured = account.incomingCapabilities?.idle;
  if (measured !== undefined) return measured;
  return getProvider(account.providerId).incoming.supportsIdle === true;
}
