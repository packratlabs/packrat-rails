// The page script. packrat-rails adds it to every HTML page with its settings in data-config.
// It builds the SDK from its parts rather than its main entry point, which sets window.DD_RUM.
import { makeRumPublicApi } from "@datadog/browser-rum-core";
import { makeRecorderApiStub } from "@datadog/browser-rum-slim/esm/boot/stubRecorderApi.mjs";
import { makeProfilerApiStub } from "@datadog/browser-rum-slim/esm/boot/stubProfilerApi.mjs";
import { scrubStrings, textRedactor, urlRedactor } from "./scrub.mjs";

const HIDDEN = "[data-packrat-hide], [data-sentry-block], [data-sentry-mask]";
const RENAMES = { ddsource: "source", "_dd.api": "api" };

const rename = (parameters) =>
  parameters
    .split("&")
    .map((pair) => {
      const at = pair.indexOf("=");
      const name = at < 0 ? pair : pair.slice(0, at);
      const renamed = RENAMES[name] ?? (name.startsWith("dd-") ? name.slice(3) : name);
      return renamed + (at < 0 ? "" : pair.slice(at));
    })
    .join("&");

const start = (script) => {
  // An app that runs the SDK itself already records the page.
  if (!script || window.DD_RUM) return;

  const config = JSON.parse(script.getAttribute("data-config"));
  const clean = urlRedactor(config);
  const scrub = textRedactor(config);
  const rum = makeRumPublicApi(makeRecorderApiStub(), makeProfilerApiStub(), { sdkName: "rum-slim" });

  rum.init({
    // The SDK will not start without these, and nothing reads them behind a proxy.
    applicationId: "packrat",
    clientToken: "packrat",
    service: config.service,
    env: config.env,
    version: config.version,
    proxy: ({ path, parameters }) => `${config.intake}${path}?${rename(parameters)}&packrat=${config.packrat}`,
    sessionSampleRate: 100,
    sessionReplaySampleRate: 0,
    telemetrySampleRate: 0,
    trackUserInteractions: true,
    trackResources: true,
    trackLongTasks: true,
    sessionPersistence: "local-storage",
    // A click is named by the text it clicked. Strict names it "Masked Element" unless the element sets
    // data-dd-action-name: the privacy setting alone hides only what the privacy level hides, which is form input.
    enablePrivacyForActionName: !!config.strict,
    ...(config.strict ? { defaultPrivacyLevel: "mask" } : {}),
    beforeSend: (event, context) => {
      const target = context?.events?.[0]?.target;
      if (event.type === "action" && event.action?.target && target instanceof Element && target.closest(HIDDEN)) {
        event.action.target.name = "(hidden)";
      }
      // Sentry's SDK on the same page files the error; this one still counts it and its click.
      if (event.type === "error" && window.__SENTRY__) {
        event.context = { ...event.context, "packrat.filed_by": "sentry" };
      }
      if (typeof event.view?.url === "string") event.view.url = clean(event.view.url);
      if (typeof event.view?.referrer === "string") event.view.referrer = clean(event.view.referrer);
      if (typeof event.resource?.url === "string") event.resource.url = clean(event.resource.url);
      if (typeof event.error?.resource?.url === "string") event.error.resource.url = clean(event.error.resource.url);
      scrubStrings(event, scrub);
      return true;
    },
  });
  if (config.user) rum.setUser(config.user);
};

try {
  start(document.currentScript);
} catch {
  // A page never breaks because of this script.
}
