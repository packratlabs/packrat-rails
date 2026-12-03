Write like the developer docs of Heroku or Stripe: plain, direct and task-oriented, in the second person and the active voice, with exact names in code formatting. This applies to reports to me and to everything you write (docs, skills, READMEs, PR descriptions).

# packrat-rails

An OpenTelemetry distribution for Rails: it depends on the upstream OpenTelemetry gems, configures
them for Packrat from environment variables, and adds no instrumentation of its own.

## Rules

- **No monkey patch of another gem, in any case.** No prepend or reopen of Sentry, OpenTelemetry,
  Datadog or Rails classes. The gem calls public API only: `SDK.configure`, `add_span_processor`,
  `add_log_record_processor`, the exporter constructors, an instrumentation's `install`.
- **Nothing the gem does may stop the app's boot.** Every step rescues `StandardError` and
  `LoadError` (a missing gem is a `LoadError`, which is not a `StandardError`) and logs one warning
  that names the step.
- **The ingest key is never printed.** `Packrat.redact` every message that can hold it.
  `test/canary_test.rb` collects every string the gem produces.
- **One decision, after the app's own `after_initialize` blocks.** The Railtie registers it from
  `to_prepare`. Do not replace it with `initializer ..., after: :finisher_hook`: the initializer sort
  then runs the whole Finisher (middleware stack, eager load, `after_initialize`) before
  `config/initializers`, and an app that adds middleware in an initializer fails to boot.
- **The Rack span is `Packrat::RackSpan`**, put in the stack early because the stack is frozen by
  the time the decision is made. For the same reason the Action Pack instrumentation's Railtie is
  marked as loaded and never runs. So is Action View's: its `config.after_initialize` block, loaded
  during the decision, runs twice, and `Otel::Setup#subscribe_action_view` subscribes once instead.
- **Credentials and personal data never leave the process.** Both exporters are wrapped by an
  `Otel::Scrubber` that `Setup` builds from the ingest key, `filter_parameters`, `PACKRAT_REDACT` and the
  privacy level, and the app's own redaction after it; a `redact` block that raises or returns no string
  sends `[REDACTED]`. It scrubs attributes, span events and log bodies. `PACKRAT_DEBUG_EXPORT` prints
  each item as scrubbed to `$stdout`, never through a `Logger`, which the logger instrumentation would export. `ErrorSpans` scrubs with the same
  instance, because with an app's own OpenTelemetry its exporter receives those events too. The
  scrubber holds the ingest key (the email HMAC), so its `inspect` must not print it.
- **`strict` must still answer a deploy check:** routes, durations, statuses, exception classes and
  frames, query shapes. A change that drops one of those from strict is a regression.
- **An app adds to the gem's setup with `ActiveSupport.on_load(:packrat) { |setup| ... }`**, which
  runs after the decision. `Packrat.configure` sets the ingest key, the URL, the privacy level, the app's own redaction
  (`redact_keys`, `redact_patterns`, a `redact` block), `debug_export`, `browser` and `trace_span_limit`, and nothing else; it is what
  `bin/rails generate packrat --ingest-key=…` writes to `config/initializers/packrat.rb`, and
  `PACKRAT_INGEST_KEY` wins over it. The key arrives after the Railtie's initializers run, so the
  middleware is placed on `Config#allowed?`, never `enabled?`.
- **Browser events are `Packrat::Browser`**, middleware the Railtie puts at the end of the stack (on
  `allowed?`), so it sees `action_controller.instance` and the body before anything wraps it. It serves
  `lib/packrat/browser/packrat-browser.js`, which `script/build-browser` builds from `browser/index.js`
  and the SDK pinned in `browser/package-lock.json`; rebuild and commit it after changing either. The
  script sets no global, and its proxy always points at the ingest URL. A customer never sees the SDK's
  vendor name: not in a file name, config, the boot line or the README, only in the script's license
  header and `LICENSE-THIRD-PARTY`.
- **Standard variables win.** The gem never writes `ENV`; it passes its values as arguments.
- **Which code ran is `Packrat::Coverage` and `Packrat::Probes`, in production only.** `Coverage.begin` runs
  when the gem is required, because `Coverage` counts only files loaded after it starts and Bundler loads the gem
  before the app's code; it never starts when something else runs `Coverage`, and the decision stops it when the
  gem sends nothing. `Probes.start` places the probes in `Packrat.start`, inside the gem's `after_initialize`
  block, which comes before Rails' `:enable_yjit`: with YJIT on, every `TracePoint` enabled makes YJIT walk the
  whole heap with the GVL held (12–25 ms a probe) and throw its code away (pages ran 2 to 4 times slower for the
  next 250 requests), and without it enabling costs microseconds. Keep it there, and never place a probe again
  after boot.
- **A file a pull request changed is compiled outside `Coverage`.** `oneshot_lines` un-instruments a line the
  first time it runs, whatever targeted `TracePoint` is on it (`rb_iseq_clear_event_flags` reads global hooks
  alone; Ruby's master has the same code), so a probe in a counted file fires once a process. `Probes.ask` gets
  the list from the Railtie's initializer, before `config/initializers` and the app's code load, and
  `Probes::Uncounted` (`load_iseq`, prepended in front of Bootsnap's) compiles each listed file with
  `compile_file(path, coverage_enabled: false)`, which gives it no place in Coverage's result. Keep the option: Ruby 3.3
  counts no file compiled that way, and 3.4 and 4.0 count it without the option. Run the tests on 3.4 too
  (`ruby:3.4` in Docker) when you change this. The probes report those files' lines
  (`loaded_lines`, `ran_lines`). Templates are not counted at all, because `eval: true` cannot leave one out.
  **Do not count in `lines` mode instead**: it keeps every event, YJIT then compiles no counted line, and Packrat's
  ingest ran 70% slower with only its own files counted (34% more CPU on its pages with every gem counted).
  Never read `Rails.root` or `Rails.application` from `load_iseq`: asked during a `require` while
  `config/application.rb` defines the application, it builds a second application.
- Service objects: `new(args)`, `call` returns `self`, results on readers.
- Comment only what the code cannot say. Requires at the top of a file, except where a comment says
  why one must wait (the logs SDK; instrumentation gems).

## Checks

- `make check`: rubocop and the unit tests. `test/boot_test.rb` boots one Rails app in a child process; the rest boot none.
- `corpus/generate.sh 8.1` then `bundle exec ruby corpus/boot.rb corpus/generated/rails-8.1`: a
  generated app booted against a listener, with every request decoded and checked.
- `bundle exec ruby corpus/boot.rb <worktree> --existing [--expect=appended] [--ruby=ruby-3.1.6] [NAME=value]`:
  a real app. Use a worktree; `--existing` never writes `.env`, which a worktree links to the main
  checkout's. Lessons go in `corpus/NOTES.md`.
