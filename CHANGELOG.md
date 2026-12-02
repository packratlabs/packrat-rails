# Changelog

## 0.6.2

- **Every request that runs a changed line carries its pull request, with YJIT on too.** 0.6.1 placed a probe
  again after each of its lines first ran, and skipped that under YJIT, where placing a probe stops the process.
  The gem now counts lines with Ruby's `Coverage` in `lines` mode, which never removes a probe, so no probe is
  placed twice.
- **Only your app's files are counted.** `lines` mode stops YJIT compiling every line it counts. Counting every
  gem as well cost 34% more CPU on Packrat's own pages, so the gem compiles the files of gems and of Ruby's
  library itself, through `RubyVM::InstructionSequence.load_iseq`, which leaves them out of the count and at full
  speed.
- **What it costs.** Measured on Packrat's pages in production mode on Ruby 3.3.8, against 0.6.1: 1,500 requests
  took 4.3 s of CPU against 4.2 s with YJIT on, and 5.4 s against 5.2 s with it off. A page that is mostly
  templates took 1.6 ms against 1.5 ms. Memory did not change.
  Code in `app/`, `lib/` and `config/` runs without YJIT, so a method there that does heavy computation in Ruby
  is slower: a recursive Fibonacci ran 13 times slower than under YJIT. Set `PACKRAT_COVERAGE=false` if your app
  has one.
- A line that ran while the app booted and again in a request is now reported as run in a request.

## 0.6.1

- **Every request that runs a changed line carries its pull request.** In 0.6.0 only the first request in each
  process that ran a line was tagged, because Ruby's oneshot line coverage removes the line's event, and the
  probe's with it, the first time the line runs. Each probe is now placed again after each of its lines first runs.
  With YJIT on, placing a probe stops the process for 12 to 22 ms, so there a line is still tagged only the first
  time it runs in a process.

## 0.6.0

- **Which code ran.** In production, each process sends the lines of your app that ran, and each request or
  job that runs a line a pull request changed carries that pull request's number, so Packrat can say how much
  of a pull request ran and in which requests. See [Which code ran](README.md#which-code-ran).
  - The gem starts Ruby's `Coverage` when Bundler loads it, which makes Bootsnap skip its compiled-code
    cache, so boot takes longer.
  - It asks Packrat for its probe list once while the app boots, with a 2 second timeout.
  - Set `PACKRAT_COVERAGE=false` or `PACKRAT_PROBES=false` to turn either off.

## 0.5.5

- **Set how many spans one trace keeps.** Each process keeps the first 5,000 spans of a trace and
  drops the rest, so a long job loses most of its work. Set `PACKRAT_TRACE_SPAN_LIMIT` or
  `config.trace_span_limit` to keep more, or `0` to keep every span. The variable wins over the
  initializer.

## 0.5.4

- **The gem loads when another gem loaded `ActionController::Base` first.** Listed after
  `omniauth-rails_csrf_protection` in a `Gemfile`, 0.5.3 failed to load with `undefined method 'guard'
  for module Packrat`, and so did `bin/rails generate packrat`. You no longer need to list
  `packrat-rails` first.

## 0.5.3

- **An email address in a URL is redacted when it is URL-encoded.** A query string such as
  `email=jane%40example.com` was sent as is, because the email pattern needs a literal `@`. Each
  query value is now decoded before the email, IP and `redact_patterns` checks run, in `url.query`,
  `url.full`, `http.url` and `http.target`, on server and client spans alike.

## 0.5.2

- **Browser events name the user in apps on Clearance.** 0.5.1 read only a public `current_user`,
  and Clearance makes it private. The script now reads Clearance's session and Devise's Warden
  user directly.

## 0.5.1

- **Browser events name the user in more apps.** When your app has no `Current.user`, the script
  reads the controller's `current_user`, which Clearance and Devise provide. It also sends
  `admin: true` when the user's `admin?` returns `true`.

## 0.5.0

- **Browser events.** The gem adds a script to every HTML page that sends page views, clicks,
  JavaScript errors, the page's requests and Web Vitals to Packrat. They are on after you upgrade,
  with nothing to set up. Set `config.browser = false` to turn them off, pass a lambda to choose
  pages by request, or use `packrat_browser` and `skip_packrat_browser` in a controller. See
  [Browser events](README.md#browser-events).
- The boot line says `sending traces, logs and browser events` while browser events are on.
- If your app sets a content security policy, add the ingest host to `connect-src`.
