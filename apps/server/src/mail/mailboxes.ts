export type MailboxRole = "inbox" | "sent" | "drafts" | "trash" | "junk" | "archive" | "all";

export interface MailboxInfo {
  path: string;
  name: string;
  delimiter?: string;
  role: MailboxRole | null;
  /** Where the role came from: the server's SPECIAL-USE flag or a name guess. */
  roleSource?: "server" | "name";
}

/** What imapflow's `list()` returns per mailbox, limited to what is used here. */
export interface ListedMailbox {
  path: string;
  name: string;
  delimiter?: string;
  flags?: Set<string>;
  specialUse?: string;
  specialUseSource?: string;
}

const specialUseRoles: Record<string, MailboxRole> = {
  "\\inbox": "inbox",
  "\\sent": "sent",
  "\\drafts": "drafts",
  "\\trash": "trash",
  "\\junk": "junk",
  "\\archive": "archive",
  "\\all": "all"
};

// Folder names of servers without SPECIAL-USE (RFC 6154), matched after
// lowercasing and removing spaces. Korean names follow Naver/Daum/Nate webmail.
const nameRoles: [MailboxRole, string[]][] = [
  ["sent", ["sent", "sentitems", "sentmessages", "sentmail", "보낸메일함", "보낸편지함", "보낸메일"]],
  ["drafts", ["drafts", "draft", "임시보관함", "임시저장함"]],
  ["trash", ["trash", "deleted", "deleteditems", "deletedmessages", "휴지통", "지운편지함", "지운메일함"]],
  ["junk", ["junk", "spam", "junkemail", "bulkmail", "스팸메일함", "스팸편지함", "스팸함", "스팸"]],
  ["archive", ["archive", "archives", "보관함", "보관메일함"]]
];

export function guessRoleFromName(name: string): MailboxRole | null {
  const key = name.toLowerCase().replace(/\s+/g, "");
  if (key === "inbox") return "inbox";
  for (const [role, names] of nameRoles) {
    if (names.includes(key)) return role;
  }
  return null;
}

export function toMailboxInfo(listed: ListedMailbox[]): MailboxInfo[] {
  const result: MailboxInfo[] = [];
  for (const item of listed) {
    // Folders that only group others cannot hold or open messages.
    if (item.flags?.has("\\Noselect") || item.flags?.has("\\NonExistent")) continue;
    // imapflow already picks one folder per role: the SPECIAL-USE flag first,
    // then its own name table ("name").
    const role = item.path.toUpperCase() === "INBOX"
      ? "inbox"
      : item.specialUse ? specialUseRoles[item.specialUse.toLowerCase()] ?? null : null;
    result.push({
      path: item.path,
      name: item.name,
      delimiter: item.delimiter,
      role,
      roleSource: role === null
        ? undefined
        : item.specialUseSource === "name" || role === "inbox" ? "name" : "server"
    });
  }
  // Names imapflow does not know (e.g. 스팸메일함), only for roles still free.
  for (const info of result) {
    if (info.role !== null) continue;
    const guess = guessRoleFromName(info.name);
    if (guess && !result.some((other) => other.role === guess)) {
      info.role = guess;
      info.roleSource = "name";
    }
  }
  return result;
}

/**
 * The mailbox an action moves mail into. Archive uses a dedicated archive
 * folder, or Gmail's All Mail (moving there only drops the Inbox label).
 */
export function targetMailbox(
  mailboxes: MailboxInfo[],
  action: "archive" | "trash"
): MailboxInfo | undefined {
  const byRole = (role: MailboxRole) => mailboxes.find((item) => item.role === role);
  return action === "trash" ? byRole("trash") : byRole("archive") ?? byRole("all");
}

/** Mailbox roles with user overrides applied, for display. */
export function applyRoleOverrides(
  mailboxes: MailboxInfo[],
  overrides?: Partial<Record<MailboxRole, string>>
): MailboxInfo[] {
  if (!overrides) return mailboxes;
  const overridden = new Set(Object.keys(overrides) as MailboxRole[]);
  return mailboxes.map((item) => {
    const role = (Object.entries(overrides) as [MailboxRole, string][])
      .find(([, path]) => path === item.path)?.[0];
    if (role) return { ...item, role, roleSource: undefined };
    if (item.role && item.role !== "inbox" && overridden.has(item.role)) {
      return { ...item, role: null, roleSource: undefined };
    }
    return item;
  });
}
