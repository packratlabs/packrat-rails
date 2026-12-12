import { test } from "node:test";
import assert from "node:assert/strict";
import { scrubStrings, textRedactor, urlRedactor } from "./scrub.mjs";

test("an email address in a click's name is redacted", () => {
  const event = { type: "action", action: { target: { name: "supah.kawaii@yahoo.com" } }, view: { name: "/admin/people/:id" } };
  scrubStrings(event, textRedactor({ redact: {} }));

  assert.equal(event.action.target.name, "[email]");
  assert.equal(event.view.name, "/admin/people/:id");
});

test("strings nested in arrays and objects are redacted", () => {
  const event = { error: { message: "No user a.b@example.co.uk", causes: [ { message: "for c@d.io" } ] }, count: 3 };
  scrubStrings(event, textRedactor({ redact: {} }));

  assert.equal(event.error.message, "No user [email]");
  assert.equal(event.error.causes[0].message, "for [email]");
  assert.equal(event.count, 3);
});

test("PACKRAT_REDACT=-email leaves addresses alone", () => {
  assert.equal(textRedactor({ redact: { email: false } })("a@b.com"), "a@b.com");
});

test("the app's patterns are redacted, and one JavaScript cannot compile is skipped", () => {
  const scrub = textRedactor({ redact: { patterns: [ { source: "acct-\\d+", flags: "i" }, { source: "(?<x", flags: "" } ] } });

  assert.equal(scrub("ACCT-123 paid"), "[redacted] paid");
});

test("a credential in a URL's query is redacted, and strict drops the query", () => {
  const config = { redact: { segments: [ "token" ], keys: [], filters: [] } };

  assert.equal(urlRedactor(config)("/a?token=x&page=2"), "/a?token=[redacted]&page=2");
  assert.equal(urlRedactor({ ...config, strict: true })("/a?token=x&page=2"), "/a");
});
