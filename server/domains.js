// Turns whatever someone pastes ("https://www.Reddit.com/r/x?y=1") into a bare domain
// ("reddit.com"). The Windows app adds www./m. variants and sister domains itself.
const DOMAIN_RE = /^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}$/;

export function normalizeDomain(input) {
  let s = String(input ?? "").trim().toLowerCase();
  if (!s || s.startsWith("#")) return null;
  s = s.replace(/^[a-z][a-z0-9+.-]*:\/\//, "");
  s = s.replace(/^[^@/]*@/, "");
  s = s.split(/[/?#]/)[0];
  s = s.replace(/:\d+$/, "");
  s = s.replace(/^\.+|\.+$/g, "");
  s = s.replace(/^\*\./, "");
  s = s.replace(/^www\d*\./, "");
  return DOMAIN_RE.test(s) ? s : null;
}

// Accepts an array or newline/comma/space separated text. Returns { domains, invalid }.
export function parseDomains(input, max = 1000) {
  const items = Array.isArray(input)
    ? input
    : String(input ?? "")
        .split(/\r?\n/)
        .filter((line) => !line.trim().startsWith("#"))
        .flatMap((line) => line.split(/[\s,]+/));
  const set = new Set();
  const invalid = [];
  for (const raw of items) {
    const t = String(raw).trim();
    if (!t) continue;
    const d = normalizeDomain(t);
    if (d) set.add(d);
    else if (!t.startsWith("#")) invalid.push(t);
  }
  return { domains: [...set].sort().slice(0, max), invalid };
}

export const PRESET_LISTS = [
  {
    name: "Social media",
    domains: ["facebook.com", "instagram.com", "x.com", "threads.net", "tiktok.com", "snapchat.com", "linkedin.com", "pinterest.com", "bsky.app"],
  },
  {
    name: "News",
    domains: ["cnn.com", "foxnews.com", "nytimes.com", "washingtonpost.com", "wsj.com", "bbc.com", "theguardian.com", "news.google.com", "drudgereport.com", "dailywire.com"],
  },
  {
    name: "Video & streaming",
    domains: ["youtube.com", "netflix.com", "twitch.tv", "hulu.com", "disneyplus.com", "max.com", "primevideo.com", "rumble.com", "kick.com"],
  },
  {
    name: "Forums",
    domains: ["reddit.com", "news.ycombinator.com", "4chan.org", "quora.com", "discord.com"],
  },
  {
    name: "Shopping",
    domains: ["amazon.com", "ebay.com", "etsy.com", "walmart.com", "target.com", "temu.com", "shein.com", "aliexpress.com"],
  },
];
