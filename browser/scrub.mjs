// What the page script removes from an event before it leaves the browser. index.js bundles it; scrub.test.mjs tests it.

export const REDACTED = "[redacted]";
// The browser has no key to hash an address with, as the server does, so it says only that one was there.
export const EMAIL_REDACTED = "[email]";
const EMAIL = /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/g;
const DEPTH = 6;

const decode = (text) => {
  try {
    return decodeURIComponent(text.replace(/\+/g, " "));
  } catch {
    return text;
  }
};

// The same names the gem redacts from server URLs: a credential-named parameter, config.redact_keys
// whole, and filter_parameters anywhere in the name.
export const urlRedactor = ({ strict, redact = {} }) => {
  const segments = redact.segments ?? [];
  const keys = (redact.keys ?? []).map((key) => key.toLowerCase());
  const filters = (redact.filters ?? []).map((filter) => filter.toLowerCase());
  const credential = new RegExp(`^(?:[a-z0-9]+_)*(?:${segments.join("|")})(?:_[a-z0-9]+)*$`, "i");
  const sensitive = (name) => {
    const lower = name.toLowerCase();
    return (segments.length > 0 && credential.test(name)) || keys.includes(lower) || filters.some((filter) => lower.includes(filter));
  };

  return (url) => {
    if (typeof url !== "string") return url;
    const start = url.indexOf("?");
    if (start < 0) return url;
    if (strict) return url.slice(0, start);

    const end = url.indexOf("#", start);
    const query = url.slice(start + 1, end < 0 ? undefined : end);
    const pairs = query.split("&").map((pair) => {
      const at = pair.indexOf("=");
      return at >= 0 && sensitive(decode(pair.slice(0, at))) ? `${pair.slice(0, at)}=${REDACTED}` : pair;
    });
    return url.slice(0, start + 1) + pairs.join("&") + (end < 0 ? "" : url.slice(end));
  };
};

// config.redact_patterns and email addresses, in every string of the event: a click is named by the text it
// clicked, and an error's message by whatever the code put in it. A pattern JavaScript cannot compile is skipped.
export const textRedactor = ({ redact = {} }) => {
  const patterns = (redact.patterns ?? []).flatMap(({ source, flags = "" }) => {
    try {
      return [ new RegExp(source, `${flags.replace(/g/g, "")}g`) ];
    } catch {
      return [];
    }
  });
  const email = redact.email !== false;

  return (text) => {
    let scrubbed = text;
    for (const pattern of patterns) scrubbed = scrubbed.replace(pattern, REDACTED);
    if (email && scrubbed.includes("@")) scrubbed = scrubbed.replace(EMAIL, EMAIL_REDACTED);
    return scrubbed;
  };
};

export const scrubStrings = (value, scrub, depth = 0) => {
  if (typeof value === "string") return scrub(value);
  if (depth > DEPTH || value === null || typeof value !== "object") return value;
  if (Array.isArray(value)) {
    value.forEach((item, index) => {
      value[index] = scrubStrings(item, scrub, depth + 1);
    });
  } else {
    for (const key of Object.keys(value)) value[key] = scrubStrings(value[key], scrub, depth + 1);
  }
  return value;
};
