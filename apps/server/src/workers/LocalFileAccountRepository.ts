import { dirname } from "node:path";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import type { IncomingMessageSummary, MailAccount, MessageFlagChange } from "../domain/types.js";
import type { PushTarget } from "../notifications/PushNotifier.js";
import {
  addSentRecipients,
  applyChangesTo,
  type AccountRepository,
  type MessageChanges,
  type SentRecipient
} from "./AccountRepository.js";

type StoredAccount = Omit<MailAccount, "createdAt" | "updatedAt" | "lastSyncedAt"> & {
  createdAt: string;
  updatedAt: string;
  lastSyncedAt?: string;
};

type StoredMessage = Omit<IncomingMessageSummary, "receivedAt" | "arrivedAt"> & {
  receivedAt: string;
  arrivedAt?: string;
};

type StoredSentRecipient = Omit<SentRecipient, "lastSentAt"> & { lastSentAt: string };

interface StoredState {
  accounts: StoredAccount[];
  messages: StoredMessage[];
  pushTargets: PushTarget[];
  sentRecipients?: StoredSentRecipient[];
}

export class LocalFileAccountRepository implements AccountRepository {
  private accounts: MailAccount[] = [];
  private readonly messages = new Map<string, IncomingMessageSummary>();
  private pushTargets: PushTarget[] = [];
  private readonly sentRecipients = new Map<string, SentRecipient>();
  private loadPromise?: Promise<void>;
  private persistPromise?: Promise<void>;
  private dirty = false;

  constructor(private readonly filePath: string) {}

  async listActiveAccounts(): Promise<MailAccount[]> {
    await this.ensureLoaded();
    return this.accounts;
  }

  async getAccount(accountId: string): Promise<MailAccount | undefined> {
    await this.ensureLoaded();
    return this.accounts.find((account) => account.id === accountId);
  }

  async addAccount(account: MailAccount): Promise<void> {
    await this.ensureLoaded();
    if (this.hasDuplicate(account)) {
      throw new Error("이미 연결된 이메일 계정입니다.");
    }

    this.accounts.push(account);
    await this.persist();
  }

  async updateAccount(account: MailAccount): Promise<void> {
    await this.ensureLoaded();
    const index = this.accounts.findIndex((item) => item.id === account.id);
    if (index >= 0) {
      this.accounts[index] = account;
      await this.persist();
    }
  }

  async deleteAccount(accountId: string): Promise<void> {
    await this.ensureLoaded();
    const index = this.accounts.findIndex((account) => account.id === accountId);
    if (index >= 0) this.accounts.splice(index, 1);

    for (const [key, message] of this.messages) {
      if (message.accountId === accountId) this.messages.delete(key);
    }
    for (const [key, item] of this.sentRecipients) {
      if (item.accountId === accountId) this.sentRecipients.delete(key);
    }
    await this.persist();
  }

  async deleteMessages(accountId: string): Promise<void> {
    await this.ensureLoaded();
    for (const [key, message] of this.messages) {
      if (message.accountId === accountId) this.messages.delete(key);
    }
    await this.persist();
  }

  async listPushTargets(userId: string): Promise<PushTarget[]> {
    await this.ensureLoaded();
    return this.pushTargets.filter((target) => target.userId === userId);
  }

  async savePushTarget(target: PushTarget): Promise<void> {
    await this.ensureLoaded();
    const index = this.pushTargets.findIndex(
      (item) => item.userId === target.userId && item.deviceToken === target.deviceToken
    );
    if (index >= 0) {
      this.pushTargets[index] = target;
    } else {
      this.pushTargets.push(target);
    }
    await this.persist();
  }

  async deletePushTarget(target: PushTarget): Promise<void> {
    await this.ensureLoaded();
    const index = this.pushTargets.findIndex(
      (item) => item.userId === target.userId && item.deviceToken === target.deviceToken
    );
    if (index < 0) return;
    this.pushTargets.splice(index, 1);
    await this.persist();
  }

  async listInbox(userId: string): Promise<IncomingMessageSummary[]> {
    await this.ensureLoaded();
    const accountIds = new Set(
      this.accounts.filter((account) => account.userId === userId).map((account) => account.id)
    );
    return [...this.messages.values()]
      .filter((message) => accountIds.has(message.accountId))
      .sort((a, b) => b.receivedAt.getTime() - a.receivedAt.getTime());
  }

  async saveIncomingMessage(message: IncomingMessageSummary): Promise<boolean> {
    await this.ensureLoaded();
    // A sync still running for a deleted account must not leave mail behind.
    if (!this.accounts.some((account) => account.id === message.accountId)) {
      return false;
    }
    const key = messageKey(message);
    const isNew = !this.messages.has(key);
    this.messages.set(key, message);
    await this.persist();
    return isNew;
  }

  async recordSentRecipients(accountId: string, addresses: string[], sentAt: Date): Promise<void> {
    await this.ensureLoaded();
    // A send finishing after its account was deleted must not keep its recipients.
    if (!this.accounts.some((account) => account.id === accountId)) return;
    addSentRecipients(this.sentRecipients, accountId, addresses, sentAt);
    await this.persist();
  }

  async listSentRecipients(userId: string): Promise<SentRecipient[]> {
    await this.ensureLoaded();
    const accountIds = new Set(
      this.accounts.filter((account) => account.userId === userId).map((account) => account.id)
    );
    return [...this.sentRecipients.values()].filter((item) => accountIds.has(item.accountId));
  }

  async updateMessageFlags(
    accountId: string,
    providerMessageId: string,
    change: MessageFlagChange
  ): Promise<void> {
    await this.ensureLoaded();
    const key = `${accountId}:${providerMessageId}`;
    const message = this.messages.get(key);
    if (!message) return;
    this.messages.set(key, { ...message, ...change });
    await this.persist();
  }

  async deleteMessage(accountId: string, providerMessageId: string): Promise<void> {
    await this.ensureLoaded();
    if (!this.messages.delete(`${accountId}:${providerMessageId}`)) return;
    await this.persist();
  }

  async applyMessageChanges(accountId: string, changes: MessageChanges): Promise<void> {
    await this.ensureLoaded();
    if (applyChangesTo(this.messages, accountId, changes)) await this.persist();
  }

  private async ensureLoaded(): Promise<void> {
    this.loadPromise ??= this.load();
    await this.loadPromise;
  }

  private async load(): Promise<void> {
    try {
      const raw = await readFile(this.filePath, "utf8");
      const state = JSON.parse(raw) as StoredState;
      this.accounts = (state.accounts ?? []).map((account) => ({
        ...account,
        createdAt: new Date(account.createdAt),
        updatedAt: new Date(account.updatedAt),
        lastSyncedAt: account.lastSyncedAt ? new Date(account.lastSyncedAt) : undefined
      }));
      this.pushTargets = state.pushTargets ?? [];
      for (const item of state.sentRecipients ?? []) {
        this.sentRecipients.set(`${item.accountId}:${item.address}`, {
          ...item,
          lastSentAt: new Date(item.lastSentAt)
        });
      }
      for (const message of state.messages ?? []) {
        if (message.providerMessageId === `welcome-${message.accountId}`) {
          continue;
        }
        const hydrated: IncomingMessageSummary = {
          ...message,
          receivedAt: new Date(message.receivedAt),
          arrivedAt: message.arrivedAt ? new Date(message.arrivedAt) : undefined
        };
        this.messages.set(messageKey(hydrated), hydrated);
      }
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
    }
  }

  private hasDuplicate(candidate: MailAccount): boolean {
    return this.accounts.some(
      (account) => account.userId === candidate.userId &&
        account.providerId === candidate.providerId &&
        account.emailAddress.toLowerCase() === candidate.emailAddress.toLowerCase()
    );
  }

  private persist(): Promise<void> {
    this.dirty = true;
    this.persistPromise ??= this.flush().finally(() => {
      this.persistPromise = undefined;
    });
    return this.persistPromise;
  }

  private async flush(): Promise<void> {
    await new Promise((resolve) => setTimeout(resolve, 10));
    while (this.dirty) {
      this.dirty = false;
      const state: StoredState = {
        accounts: this.accounts.map((account) => ({
          ...account,
          createdAt: account.createdAt.toISOString(),
          updatedAt: account.updatedAt.toISOString(),
          lastSyncedAt: account.lastSyncedAt?.toISOString()
        })),
        messages: [...this.messages.values()].map((message) => ({
          ...message,
          receivedAt: message.receivedAt.toISOString(),
          arrivedAt: message.arrivedAt?.toISOString()
        })),
        pushTargets: this.pushTargets,
        sentRecipients: [...this.sentRecipients.values()].map((item) => ({
          ...item,
          lastSentAt: item.lastSentAt.toISOString()
        }))
      };

      await mkdir(dirname(this.filePath), { recursive: true, mode: 0o700 });
      const temporaryPath = `${this.filePath}.tmp`;
      await writeFile(temporaryPath, JSON.stringify(state), { mode: 0o600 });
      await rename(temporaryPath, this.filePath);
    }
  }
}

function messageKey(message: IncomingMessageSummary): string {
  return `${message.accountId}:${message.providerMessageId}`;
}
