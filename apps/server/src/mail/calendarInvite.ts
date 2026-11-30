import type { CalendarInvite } from "../domain/types.js";

interface Prop {
  name: string;
  params: Record<string, string>;
  value: string;
}

interface FirstEvent {
  calendarProps: Prop[];
  eventProps: Prop[];
  /** Unfolded property lines of the event, as written. */
  eventLines: string[];
}

// The first VEVENT's own properties (nested VALARM etc. skipped).
function readFirstEvent(ics: string): FirstEvent | null {
  const lines = ics.replace(/\r?\n[ \t]/g, "").split(/\r?\n/);
  const calendarProps: Prop[] = [];
  const eventProps: Prop[] = [];
  const eventLines: string[] = [];
  let inEvent = false;
  let seenEvent = false;
  // Depth of components nested below VCALENDAR/VEVENT (VALARM, VTIMEZONE, ...); their properties are skipped.
  let nested = 0;

  for (const line of lines) {
    const upper = line.trim().toUpperCase();
    if (upper === "BEGIN:VEVENT" && nested === 0) {
      if (seenEvent) break;
      inEvent = true;
      seenEvent = true;
      continue;
    }
    if (upper === "END:VEVENT" && nested === 0) {
      inEvent = false;
      continue;
    }
    if (upper.startsWith("BEGIN:") && upper !== "BEGIN:VCALENDAR") {
      nested += 1;
      continue;
    }
    if (upper.startsWith("END:") && upper !== "END:VCALENDAR") {
      nested = Math.max(0, nested - 1);
      continue;
    }
    if (nested > 0) continue;
    const prop = parseLine(line);
    if (!prop) continue;
    if (inEvent) {
      eventProps.push(prop);
      eventLines.push(line);
    } else if (!seenEvent) calendarProps.push(prop);
  }
  return seenEvent ? { calendarProps, eventProps, eventLines } : null;
}

/** Parses the first VEVENT of an iCalendar (RFC 5545) body. Returns null when unusable. */
export function parseCalendarInvite(ics: string): CalendarInvite | null {
  const event = readFirstEvent(ics);
  if (!event) return null;
  const { calendarProps, eventProps } = event;

  const find = (name: string) => eventProps.find((p) => p.name === name);
  const dtstart = find("DTSTART");
  if (!dtstart) return null;
  const start = parseDateTime(dtstart);
  if (!start) return null;
  const dtend = find("DTEND");
  const duration = find("DURATION");
  const end = dtend ? parseDateTime(dtend) : duration ? endFromDuration(dtstart, duration.value) : null;

  const organizer = find("ORGANIZER");
  const organizerName = organizer?.params.CN;
  const organizerAddress = organizer?.value.replace(/^mailto:/i, "").trim();

  return {
    method: calendarProps.find((p) => p.name === "METHOD")?.value.trim().toUpperCase() || null,
    summary: unescapeText(find("SUMMARY")?.value ?? ""),
    start: start.value,
    end: end?.value ?? null,
    allDay: start.allDay,
    location: unescapeText(find("LOCATION")?.value ?? "") || null,
    organizer: organizerName || organizerAddress || null,
    recurring: find("RRULE") !== undefined || find("RDATE") !== undefined
  };
}

function parseLine(line: string): Prop | null {
  // Property values may contain ":" so split at the first one outside quotes.
  let quoted = false;
  let colon = -1;
  for (let i = 0; i < line.length; i += 1) {
    if (line[i] === '"') quoted = !quoted;
    else if (line[i] === ":" && !quoted) {
      colon = i;
      break;
    }
  }
  if (colon <= 0) return null;

  const [name, ...rawParams] = splitOutsideQuotes(line.slice(0, colon), ";");
  const params: Record<string, string> = {};
  for (const raw of rawParams) {
    const eq = raw.indexOf("=");
    if (eq > 0) {
      params[raw.slice(0, eq).toUpperCase()] = raw.slice(eq + 1).replace(/^"|"$/g, "");
    }
  }
  return { name: name.trim().toUpperCase(), params, value: line.slice(colon + 1) };
}

function splitOutsideQuotes(value: string, separator: string): string[] {
  const parts: string[] = [];
  let quoted = false;
  let current = "";
  for (const char of value) {
    if (char === '"') quoted = !quoted;
    if (char === separator && !quoted) {
      parts.push(current);
      current = "";
    } else {
      current += char;
    }
  }
  parts.push(current);
  return parts;
}

function parseDateTime(prop: Prop): { value: string; allDay: boolean } | null {
  const match = /^(\d{4})(\d{2})(\d{2})(?:T(\d{2})(\d{2})(\d{2})(Z)?)?$/.exec(prop.value.trim());
  if (!match) return null;
  const [, y, mo, d, h, mi, s, z] = match;
  if (h === undefined) {
    return { value: `${y}-${mo}-${d}`, allDay: true };
  }
  const local = `${y}-${mo}-${d}T${h}:${mi}:${s}`;
  if (z) return { value: `${local}Z`, allDay: false };

  const tzid = prop.params.TZID;
  const utc = tzid ? zonedToUtc(local, tzid) : null;
  // Unknown or missing zone: keep the wall-clock time without an offset.
  return { value: utc ?? local, allDay: false };
}

/** RFC 5545 §3.3.6: day/week parts are nominal (wall clock), hour/minute/second parts are exact. */
function endFromDuration(dtstart: Prop, duration: string): { value: string; allDay: boolean } | null {
  const match = /^([+-])?P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$/.exec(
    duration.trim().toUpperCase()
  );
  if (!match || !/\d/.test(match[0])) return null;
  const [, sign, w, d, h, mi, s] = match.map((part) => part ?? "0");
  const dir = sign === "-" ? -1 : 1;
  const days = dir * (Number(w) * 7 + Number(d));
  const exactMs = dir * (Number(h) * 3600 + Number(mi) * 60 + Number(s)) * 1000;

  const raw = /^(\d{4})(\d{2})(\d{2})(.*)$/.exec(dtstart.value.trim());
  if (!raw) return null;
  const shifted = new Date(Date.UTC(Number(raw[1]), Number(raw[2]) - 1, Number(raw[3]) + days));
  const date = shifted.toISOString().slice(0, 10).replace(/-/g, "");
  const nominal = parseDateTime({ ...dtstart, value: `${date}${raw[4]}` });
  if (!nominal || nominal.allDay || exactMs === 0) return nominal;

  const utc = nominal.value.endsWith("Z");
  const instant = new Date(Date.parse(utc ? nominal.value : `${nominal.value}Z`) + exactMs);
  const iso = instant.toISOString().replace(".000Z", "Z");
  return { value: utc ? iso : iso.slice(0, -1), allDay: false };
}

function zonedToUtc(local: string, timeZone: string): string | null {
  try {
    const asUtc = Date.parse(`${local}Z`);
    const formatter = new Intl.DateTimeFormat("en-US", {
      timeZone,
      hourCycle: "h23",
      year: "numeric",
      month: "numeric",
      day: "numeric",
      hour: "numeric",
      minute: "numeric",
      second: "numeric"
    });
    const offsetAt = (instant: number): number => {
      const p = Object.fromEntries(
        formatter.formatToParts(instant).map((part) => [part.type, Number(part.value)])
      );
      return Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second) - instant;
    };
    // RFC 5545 §3.3.5: in an overlap take the first occurrence; in a gap use the offset
    // before the gap. Assumes at most one transition within a day of the given time.
    const before = asUtc - offsetAt(asUtc - 86_400_000);
    const after = asUtc - offsetAt(asUtc + 86_400_000);
    const valid = [before, after].filter((instant) => offsetAt(instant) === asUtc - instant);
    const instant = valid.length > 0 ? Math.min(...valid) : before;
    return new Date(instant).toISOString().replace(".000Z", "Z");
  } catch {
    return null;
  }
}

function unescapeText(value: string): string {
  return value.replace(/\\([nN,;\\])/g, (_, c: string) => (c === "n" || c === "N" ? "\n" : c)).trim();
}

export type InviteResponse = "accepted" | "tentative" | "declined";

/**
 * iTIP (RFC 5546 §3.2.3) REPLY to a REQUEST: the event's identifying
 * properties, its organizer and one ATTENDEE (the replying account) with the
 * chosen PARTSTAT. Null when the invite cannot be answered.
 */
export function buildInviteReply(
  ics: string,
  attendee: string,
  response: InviteResponse,
  now = new Date()
): { ics: string; organizer: string; summary: string } | null {
  const event = readFirstEvent(ics);
  if (!event) return null;
  const method = event.calendarProps.find((p) => p.name === "METHOD")?.value.trim().toUpperCase();
  if (method !== "REQUEST") return null;
  const organizer = event.eventProps.find((p) => p.name === "ORGANIZER");
  const organizerAddress = organizer?.value.replace(/^mailto:/i, "").trim();
  const uid = event.eventProps.find((p) => p.name === "UID");
  if (!organizerAddress || !uid?.value.trim()) return null;

  const keep = new Set(["UID", "RECURRENCE-ID", "SEQUENCE", "ORGANIZER", "SUMMARY"]);
  const copiedIndexes = event.eventProps.flatMap((prop, index) => (keep.has(prop.name) ? [index] : []));
  const copied = copiedIndexes.map((index) => event.eventLines[index]);
  // RFC 5546 §3.2.3: a TZID the reply refers to needs its VTIMEZONE.
  const zones = new Set(copiedIndexes.flatMap((index) => event.eventProps[index].params.TZID ?? []));
  const timezones = [...zones].flatMap((tzid) => timezoneBlock(ics, tzid));
  const stamp = now.toISOString().replace(/[-:]/g, "").replace(/\.\d{3}/, "");
  const lines = [
    "BEGIN:VCALENDAR",
    "PRODID:-//DailyPostBox//Invite reply//EN",
    "VERSION:2.0",
    "METHOD:REPLY",
    ...timezones,
    "BEGIN:VEVENT",
    ...copied,
    `ATTENDEE;PARTSTAT=${response.toUpperCase()}:mailto:${attendee}`,
    `DTSTAMP:${stamp}`,
    "END:VEVENT",
    "END:VCALENDAR"
  ];
  return {
    ics: lines.map(fold).join("\r\n") + "\r\n",
    organizer: organizerAddress,
    summary: unescapeText(event.eventProps.find((p) => p.name === "SUMMARY")?.value ?? "")
  };
}

/** The invite as a plain event (METHOD:PUBLISH), for adding to a calendar app without replying. */
export function inviteAsPublish(ics: string): string {
  // The property may be folded over several lines; replace all of them.
  return /^METHOD:/im.test(ics)
    ? ics.replace(/^METHOD:[^\r\n]*(?:\r?\n[ \t][^\r\n]*)*/im, "METHOD:PUBLISH")
    : ics.replace(/^BEGIN:VCALENDAR(?=\r?\n)/im, "$&\r\nMETHOD:PUBLISH");
}

// The unfolded lines of the VTIMEZONE with [tzid], or none.
function timezoneBlock(ics: string, tzid: string): string[] {
  const lines = ics.replace(/\r?\n[ \t]/g, "").split(/\r?\n/);
  let block: string[] | null = null;
  let depth = 0;
  for (const line of lines) {
    const upper = line.trim().toUpperCase();
    if (upper === "BEGIN:VTIMEZONE" && block === null) {
      block = [line];
      depth = 1;
      continue;
    }
    if (block === null) continue;
    block.push(line);
    if (upper.startsWith("BEGIN:")) depth += 1;
    if (upper.startsWith("END:")) depth -= 1;
    if (depth === 0) {
      if (block.some((item) => item.trim() === `TZID:${tzid}`)) return block;
      block = null;
    }
  }
  return [];
}

// RFC 5545 §3.1: lines longer than 75 octets are folded, never inside a UTF-8 character.
function fold(line: string): string {
  const parts: string[] = [];
  let current = "";
  let size = 0;
  for (const char of line) {
    const bytes = Buffer.byteLength(char);
    const limit = parts.length === 0 ? 75 : 74;
    if (size + bytes > limit) {
      parts.push(current);
      current = "";
      size = 0;
    }
    current += char;
    size += bytes;
  }
  parts.push(current);
  return parts.join("\r\n ");
}
