import assert from "node:assert/strict";
import test from "node:test";
import { detectImapCapabilities } from "../src/mail/imapCapabilities.js";

test("detects IMAP capabilities from the CAPABILITY set", () => {
  const now = new Date("2026-11-22T00:00:00.000Z");
  const result = detectImapCapabilities(
    new Map<string, unknown>([["IMAP4REV1", true], ["IDLE", true], ["MOVE", true]]),
    now
  );
  assert.deepEqual(result, {
    idle: true,
    move: true,
    specialUse: false,
    condstore: false,
    checkedAt: now.toISOString()
  });
});

test("reports no IDLE when the server does not advertise it", () => {
  const result = detectImapCapabilities(new Map([["IMAP4REV1", true]]));
  assert.equal(result.idle, false);
});

test("ImapReceiver records what the server reports, whatever the registry guessed", async () => {
  const { ImapReceiver } = await import("../src/mail/ImapReceiver.js");
  const receiver = new ImapReceiver({} as never, {} as never) as unknown as {
    recordCapabilities(account: unknown, client: unknown): void;
  };
  const client = { capabilities: new Map([["IDLE", true]]) };
  const custom: { providerId: string; incomingProtocol: string; incomingCapabilities?: { idle: boolean } } = {
    providerId: "custom",
    incomingProtocol: "imap"
  };
  const gmail: typeof custom = { providerId: "gmail", incomingProtocol: "imap" };
  receiver.recordCapabilities(custom, client);
  receiver.recordCapabilities(gmail, client);
  // The custom entry assumes no IDLE, but this server has it: it is watched.
  assert.equal(custom.incomingCapabilities?.idle, true);
  assert.equal(gmail.incomingCapabilities?.idle, true);
});

test("an explicit override wins, then the measured CAPABILITY, then the registry", async () => {
  const { supportsImapIdle } = await import("../src/providers/resolveConnectionSettings.js");
  const base = { providerId: "naver", incomingProtocol: "imap" } as never as import("../src/domain/types.js").MailAccount;
  assert.equal(supportsImapIdle(base), true); // registry guess for Naver
  const measured = { ...base, incomingCapabilities: { idle: false, move: true, specialUse: true, condstore: false, checkedAt: "" } };
  assert.equal(supportsImapIdle(measured), false);
  const overridden = {
    ...measured,
    connectionOverride: { incoming: { host: "h", port: 993, secure: true, supportsIdle: true } }
  };
  assert.equal(supportsImapIdle(overridden), true);
});
