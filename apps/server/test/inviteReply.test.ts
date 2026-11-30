import { ServerMetrics } from "../src/metrics/ServerMetrics.js";
import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import nodemailer from "nodemailer";
import type { IncomingMessageSummary, MailAccount, OutgoingMessageDraft } from "../src/domain/types.js";
import { registerRoutes } from "../src/api/routes.js";
import { buildInviteReply, inviteAsPublish } from "../src/mail/calendarInvite.js";
import { mailOptions } from "../src/mail/SmtpSender.js";

const request = [
  "BEGIN:VCALENDAR",
  "METHOD:REQUEST",
  "BEGIN:VTIMEZONE",
  "TZID:Asia/Seoul",
  "END:VTIMEZONE",
  "BEGIN:VEVENT",
  "UID:evt-1@example.test",
  "SEQUENCE:2",
  "SUMMARY:주간 회의",
  "DTSTART;TZID=Asia/Seoul:20261201T090000",
  "ORGANIZER;CN=Kim:mailto:boss@example.test",
  "ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:me@example.test",
  "DESCRIPTION:secret agenda",
  "BEGIN:VALARM",
  "TRIGGER:-PT10M",
  "END:VALARM",
  "END:VEVENT",
  "END:VCALENDAR",
  ""
].join("\r\n");

test("REPLY keeps the event identity and carries only the replying attendee", () => {
  const answer = buildInviteReply(request, "me@example.test", "accepted", new Date("2026-11-29T01:02:03Z"));
  assert.ok(answer);
  assert.equal(answer.organizer, "boss@example.test");
  assert.equal(answer.summary, "주간 회의");
  const lines = answer.ics.replace(/\r\n /g, "").split("\r\n");
  assert.ok(lines.includes("METHOD:REPLY"));
  assert.ok(lines.includes("UID:evt-1@example.test"));
  assert.ok(lines.includes("SEQUENCE:2"));
  assert.ok(lines.includes("ORGANIZER;CN=Kim:mailto:boss@example.test"));
  assert.ok(lines.includes("ATTENDEE;PARTSTAT=ACCEPTED:mailto:me@example.test"));
  assert.ok(lines.includes("DTSTAMP:20261129T010203Z"));
  // Not copied: other attendees' states, the description, alarms.
  assert.ok(!answer.ics.includes("NEEDS-ACTION"));
  assert.ok(!answer.ics.includes("secret agenda"));
  assert.ok(!answer.ics.includes("VALARM"));
});

test("only a REQUEST with an organizer and UID can be answered; long lines fold by octets", () => {
  assert.equal(buildInviteReply(request.replace("METHOD:REQUEST", "METHOD:CANCEL"), "me@example.test", "declined"), null);
  assert.equal(buildInviteReply(request.replace(/^ORGANIZER.*\r\n/m, ""), "me@example.test", "declined"), null);
  assert.equal(buildInviteReply(request.replace(/^UID.*\r\n/m, ""), "me@example.test", "declined"), null);

  const long = request.replace("SUMMARY:주간 회의", `SUMMARY:${"회의".repeat(40)}`);
  const answer = buildInviteReply(long, "me@example.test", "tentative");
  assert.ok(answer);
  for (const line of answer.ics.split("\r\n")) assert.ok(Buffer.byteLength(line) <= 75, line);
  assert.equal(answer.summary, "회의".repeat(40));
});

test("an invite becomes PUBLISH for adding to a calendar", () => {
  assert.match(inviteAsPublish(request), /^METHOD:PUBLISH\r$/m);
  assert.doesNotMatch(inviteAsPublish(request), /METHOD:REQUEST/);
  assert.match(inviteAsPublish(request.replace("METHOD:REQUEST\r\n", "")), /^BEGIN:VCALENDAR\r\nMETHOD:PUBLISH/);
});

test("the reply goes out as a text/calendar METHOD=REPLY part", async () => {
  const transport = nodemailer.createTransport({ streamTransport: true, buffer: true } as never);
  const answer = buildInviteReply(request, "me@example.test", "declined")!;
  const info = (await transport.sendMail(
    mailOptions({ emailAddress: "me@example.test" }, {
      accountId: "a1",
      to: [answer.organizer],
      subject: "Declined: x",
      text: "t",
      calendarReply: answer.ics
    })
  )) as unknown as { message: Buffer };
  assert.match(info.message.toString(), /Content-Type: text\/calendar; charset=utf-8; method=REPLY/i);
});

test("invite-reply mails the organizer; invite.ics serves PUBLISH locally only", async () => {
  const account: MailAccount = {
    id: "a1",
    userId: "demo-user",
    providerId: "custom",
    emailAddress: "me@example.test",
    authMode: "app-password",
    incomingProtocol: "imap",
    encryptedSecretRef: "x",
    createdAt: new Date(),
    updatedAt: new Date()
  } as MailAccount;
  const message = {
    accountId: "a1",
    providerMessageId: "7",
    mailbox: "INBOX",
    from: "boss@example.test",
    subject: "Invitation",
    receivedAt: new Date(),
    hasAttachments: false,
    messageId: "<inv@example.test>"
  } as IncomingMessageSummary;
  const sent: OutgoingMessageDraft[] = [];
  const metrics = new ServerMetrics();
  const folderLookups: Array<[string, string | undefined]> = [];
  const app = Fastify();
  await registerRoutes(app, {
    accounts: {
      getAccount: async (id: string) => (id === "a1" ? account : null),
      listInbox: async () => [message]
    } as never,
    snoozes: {} as never,
    sender: {
      send: async (_account: MailAccount, draft: OutgoingMessageDraft) => {
        sent.push(draft);
        return { messageId: "<r>", accepted: draft.to };
      }
    } as never,
    validateAccount: async () => undefined,
    fetchMessageContent: async () => ({ inviteSource: request }) as never,
    fetchMessageSummary: async (_account: MailAccount, id: string, mailbox?: string) => {
      folderLookups.push([id, mailbox]);
      return id === "8" || mailbox === "Archive" ? { ...message, providerMessageId: id, mailbox: mailbox ?? "INBOX" } : null;
    },
    startAccountSync: async () => undefined,
    resumeAccountSync: async () => undefined,
    stopAccountSync: async () => undefined,
    metrics
  } as never);

  const response = await app.inject({
    method: "POST",
    url: "/accounts/a1/messages/7/invite-reply",
    payload: { response: "accepted" }
  });
  assert.equal(response.statusCode, 200);
  assert.deepEqual(sent.map((draft) => [draft.to, draft.subject, draft.inReplyTo]), [
    [["boss@example.test"], "Accepted: 주간 회의", "<inv@example.test>"]
  ]);
  assert.match(sent[0].calendarReply ?? "", /PARTSTAT=ACCEPTED/);
  // An accepted invite reply is a send like any other (cost measurement).
  assert.equal(metrics.sends, 1);

  const bad = await app.inject({
    method: "POST",
    url: "/accounts/a1/messages/7/invite-reply",
    payload: { response: "maybe" }
  });
  assert.equal(bad.statusCode, 400);
  // Message 8 is a search result never imported: read from IMAP locally.
  const searched = await app.inject({
    method: "POST",
    url: "/accounts/a1/messages/8/invite-reply",
    payload: { response: "declined" }
  });
  assert.equal(searched.statusCode, 200);
  assert.match(sent[1].calendarReply ?? "", /PARTSTAT=DECLINED/);
  const missing = await app.inject({
    method: "POST",
    url: "/accounts/a1/messages/9/invite-reply",
    payload: { response: "accepted" }
  });
  assert.equal(missing.statusCode, 404);
  // UID 7 in another folder is another mail than INBOX 7: read from that folder.
  const archived = await app.inject({
    method: "POST",
    url: "/accounts/a1/messages/7/invite-reply?mailbox=Archive",
    payload: { response: "tentative" }
  });
  assert.equal(archived.statusCode, 200);
  assert.deepEqual(folderLookups.at(-1), ["7", "Archive"]);

  const ics = await app.inject({ method: "GET", url: "/accounts/a1/messages/7/invite.ics" });
  assert.equal(ics.statusCode, 200);
  assert.match(ics.headers["content-type"] as string, /text\/calendar/);
  assert.match(ics.body, /METHOD:PUBLISH/);
  const remote = await app.inject({
    method: "GET",
    url: "/accounts/a1/messages/7/invite.ics",
    remoteAddress: "203.0.113.5"
  });
  assert.equal(remote.statusCode, 403);
});

test("a reply to one occurrence carries the VTIMEZONE its RECURRENCE-ID uses", () => {
  const occurrence = [
    "BEGIN:VCALENDAR",
    "METHOD:REQUEST",
    "BEGIN:VTIMEZONE",
    "TZID:Custom/Zone",
    "BEGIN:STANDARD",
    "DTSTART:19700101T000000",
    "TZOFFSETFROM:+0900",
    "TZOFFSETTO:+0900",
    "END:STANDARD",
    "END:VTIMEZONE",
    "BEGIN:VTIMEZONE",
    "TZID:Unused/Zone",
    "END:VTIMEZONE",
    "BEGIN:VEVENT",
    "UID:evt-2@example.test",
    "RECURRENCE-ID;TZID=Custom/Zone:20261208T090000",
    "DTSTART;TZID=Custom/Zone:20261208T090000",
    "ORGANIZER:mailto:boss@example.test",
    "END:VEVENT",
    "END:VCALENDAR",
    ""
  ].join("\r\n");
  const answer = buildInviteReply(occurrence, "me@example.test", "accepted")!;
  const lines = answer.ics.split("\r\n");
  assert.ok(lines.includes("TZID:Custom/Zone"));
  assert.ok(lines.includes("TZOFFSETTO:+0900"));
  assert.ok(!lines.includes("TZID:Unused/Zone"));
  assert.ok(lines.indexOf("END:VTIMEZONE") < lines.indexOf("BEGIN:VEVENT"));
  assert.ok(lines.includes("RECURRENCE-ID;TZID=Custom/Zone:20261208T090000"));
  // No TZID referenced: no VTIMEZONE.
  assert.ok(!buildInviteReply(request, "me@example.test", "accepted")!.ics.includes("VTIMEZONE"));
});

test("a folded METHOD line becomes exactly METHOD:PUBLISH", () => {
  const folded = request.replace("METHOD:REQUEST", "METHOD:RE\r\n QUEST");
  const unfolded = inviteAsPublish(folded).replace(/\r?\n[ \t]/g, "");
  assert.match(unfolded, /^METHOD:PUBLISH\r$/m);
  assert.doesNotMatch(unfolded, /PUBLISHQUEST/);
});
