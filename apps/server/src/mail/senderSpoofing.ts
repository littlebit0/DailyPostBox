/** Why a sender looks like someone else; shown as warnings, never blocks. */
export type SpoofWarning = "display_name_address" | "brand_impersonation";

// Brands phishing mail commonly pretends to be, with the domains they really
// send from. A name mentioning the brand from another domain is suspicious.
const brands: Array<{ names: string[]; domains: string[] }> = [
  { names: ["naver", "네이버"], domains: ["naver.com", "navercorp.com"] },
  { names: ["kakao", "카카오", "daum", "다음"], domains: ["kakao.com", "kakaocorp.com", "daum.net", "kakaobank.com"] },
  { names: ["google", "구글", "gmail"], domains: ["google.com", "googlemail.com"] },
  { names: ["apple", "애플", "icloud"], domains: ["apple.com", "icloud.com", "email.apple.com"] },
  { names: ["microsoft", "마이크로소프트", "outlook"], domains: ["microsoft.com", "outlook.com", "office.com"] },
  { names: ["paypal", "페이팔"], domains: ["paypal.com"] },
  { names: ["amazon", "아마존"], domains: ["amazon.com", "amazon.co.kr", "amazon.co.jp"] },
  { names: ["coupang", "쿠팡"], domains: ["coupang.com"] },
  { names: ["toss", "토스"], domains: ["toss.im", "tossbank.com"] },
  { names: ["우체국", "epost"], domains: ["epost.go.kr", "koreapost.go.kr"] },
  { names: ["cj대한통운", "대한통운"], domains: ["cjlogistics.com"] },
  { names: ["국세청", "홈택스"], domains: ["nts.go.kr", "hometax.go.kr"] },
  { names: ["국민은행", "kb국민"], domains: ["kbstar.com", "kbcard.com", "kbfg.com"] },
  { names: ["신한은행", "신한카드"], domains: ["shinhan.com", "shinhancard.com"] },
  { names: ["우리은행"], domains: ["wooribank.com", "wooricard.com"] },
  { names: ["하나은행"], domains: ["hanabank.com", "hanacard.co.kr"] }
];

const emailInName = /[^\s<>"'(),;:]+@[^\s<>"'(),;:]+\.[a-z]{2,}/gi;

function domainOf(address: string): string {
  return address.slice(address.lastIndexOf("@") + 1).toLowerCase();
}

function sameOrSub(domain: string, base: string): boolean {
  return domain === base || domain.endsWith(`.${base}`);
}

/**
 * Warnings for a message whose display name ([name]) does not match its
 * real [address]. [knownSender]: mail from this address was seen before,
 * which makes a brand mention more likely genuine.
 */
export function spoofWarnings(
  name: string | undefined,
  address: string,
  knownSender: boolean
): SpoofWarning[] {
  if (!name || !address.includes("@")) return [];
  const warnings: SpoofWarning[] = [];
  const actual = address.trim().toLowerCase();
  const shown = name.match(emailInName) ?? [];
  if (shown.some((item) => item.toLowerCase() !== actual)) warnings.push("display_name_address");

  const lowerName = name.toLowerCase().replace(/\s+/g, "");
  const domain = domainOf(actual);
  const pretends = brands.some((brand) =>
    brand.names.some((brandName) => lowerName.includes(brandName)) &&
    !brand.domains.some((base) => sameOrSub(domain, base))
  );
  if (pretends && !knownSender) warnings.push("brand_impersonation");
  return warnings;
}

// arrivedAt is when the mail server stored it; receivedAt is the sender-set
// Date header, which a sender can backdate.
type StoredMail = { accountId: string; from: string; receivedAt: Date; arrivedAt?: Date };

const arrival = (mail: StoredMail) => (mail.arrivedAt ?? mail.receivedAt).getTime();

/**
 * Mail from the same address received before this one. Only earlier mail
 * counts: two new look-alike messages must not vouch for each other, and a
 * later one must not clear the first one's warning.
 */
export function hasEarlierMail(message: StoredMail, stored: StoredMail[]): boolean {
  const addressOf = (from: string) => from.split(",")[0]?.trim().toLowerCase();
  const address = addressOf(message.from);
  if (!address) return false;
  return stored.some(
    (item) =>
      item.accountId === message.accountId &&
      arrival(item) < arrival(message) &&
      addressOf(item.from) === address
  );
}
