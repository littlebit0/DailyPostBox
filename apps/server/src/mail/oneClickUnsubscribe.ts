import { lookup as dnsLookup, type LookupAddress } from "node:dns";
import { request } from "node:https";
import { isIP } from "node:net";

/**
 * Addresses a URL taken from a mail header must never reach: loopback,
 * private, link-local, CGNAT, unique-local, multicast and unspecified.
 */
export function isPublicAddress(address: string): boolean {
  const family = isIP(address);
  if (family === 4) {
    const [a, b] = address.split(".").map(Number);
    return !(
      a === 0 || a === 10 || a === 127 ||
      (a === 100 && b >= 64 && b <= 127) ||
      (a === 169 && b === 254) ||
      (a === 172 && b >= 16 && b <= 31) ||
      (a === 192 && b === 168) ||
      a >= 224
    );
  }
  if (family === 6) {
    let lower = address.toLowerCase();
    try {
      // WHATWG URL writes every IPv6 spelling in one canonical form, so
      // ::ffff:127.0.0.1, ::ffff:7f00:1 and 0:0:0:0:0:ffff:7f00:1 all match.
      lower = new URL(`http://[${lower}]/`).hostname.slice(1, -1);
    } catch {
      return false;
    }
    const mapped = /^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/.exec(lower);
    if (mapped) {
      const high = parseInt(mapped[1], 16);
      const low = parseInt(mapped[2], 16);
      return isPublicAddress(`${high >> 8}.${high & 255}.${low >> 8}.${low & 255}`);
    }
    return !(
      lower === "::" || lower === "::1" ||
      lower.startsWith("fe8") || lower.startsWith("fe9") || lower.startsWith("fea") || lower.startsWith("feb") ||
      lower.startsWith("fc") || lower.startsWith("fd") ||
      lower.startsWith("ff")
    );
  }
  return false;
}

type Lookup = typeof dnsLookup;

/**
 * Resolves like dns.lookup but fails when any address is not public. Used as
 * the request's own lookup, so the address checked is the one connected to
 * (no DNS-rebinding gap between checking and connecting).
 */
export function publicOnlyLookup(lookup: Lookup = dnsLookup): Lookup {
  return ((hostname: string, options: unknown, callback: unknown) => {
    const done = (typeof options === "function" ? options : callback) as (
      error: NodeJS.ErrnoException | null,
      address: string | LookupAddress[],
      family?: number
    ) => void;
    const wanted = typeof options === "object" && options !== null ? options as { all?: boolean } : {};
    lookup(hostname, { all: true }, (error, addresses) => {
      if (error) return done(error, "");
      const list = addresses as LookupAddress[];
      if (list.length === 0 || !list.every((item) => isPublicAddress(item.address))) {
        const blocked = Object.assign(new Error(`Refusing non-public address for ${hostname}`), {
          code: "EADDRNOTPUBLIC"
        });
        return done(blocked, "");
      }
      if (wanted.all) return done(null, list);
      done(null, list[0].address, list[0].family);
    });
  }) as Lookup;
}

export class OneClickError extends Error {}

/**
 * RFC 8058 one-click unsubscribe: one POST of `List-Unsubscribe=One-Click`
 * to the https URL from the message's own header. No redirects are
 * followed, no cookies or credentials are sent, and only public addresses
 * are contacted.
 */
export function postOneClickUnsubscribe(
  url: string,
  options: { lookup?: Lookup; timeoutMs?: number } = {}
): Promise<number> {
  let target: URL;
  try {
    target = new URL(url);
  } catch {
    return Promise.reject(new OneClickError("Invalid unsubscribe URL"));
  }
  if (target.protocol !== "https:" || target.username || target.password) {
    return Promise.reject(new OneClickError("One-click unsubscribe needs a plain https URL"));
  }
  if (isIP(target.hostname.replace(/^\[|\]$/g, "")) && !isPublicAddress(target.hostname.replace(/^\[|\]$/g, ""))) {
    return Promise.reject(new OneClickError("Refusing non-public address"));
  }
  const body = "List-Unsubscribe=One-Click";
  const timeoutMs = options.timeoutMs ?? 10_000;
  return new Promise<number>((resolve, reject) => {
    // `timeout` below only counts idle time; a server trickling headers would
    // keep resetting it. This deadline holds regardless of activity.
    const deadline = setTimeout(
      () => req.destroy(new OneClickError("Unsubscribe server timed out")),
      timeoutMs
    );
    const req = request(target, {
      method: "POST",
      lookup: publicOnlyLookup(options.lookup),
      headers: {
        "content-type": "application/x-www-form-urlencoded",
        "content-length": Buffer.byteLength(body),
        "user-agent": "DailyPostBox"
      },
      timeout: timeoutMs
    }, (response) => {
      const status = response.statusCode ?? 0;
      // The body is not needed: close now so a server that keeps sending
      // cannot hold the socket (timeout only counts idle time).
      req.destroy();
      if (status >= 200 && status < 300) resolve(status);
      else reject(new OneClickError(`Unsubscribe server answered ${status}`));
    });
    req.on("timeout", () => req.destroy(new OneClickError("Unsubscribe server timed out")));
    req.on("error", (error) => reject(error instanceof OneClickError ? error : new OneClickError(error.message)));
    req.on("close", () => clearTimeout(deadline));
    req.end(body);
  });
}
