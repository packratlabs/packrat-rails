# Changelog

## 0.8.1

- **Strict privacy hides what a click says.** A click is named by the text of the element clicked, so a click on
  a link that shows a customer's email address sent the address. With `PACKRAT_PRIVACY=strict` the browser now
  names it "Masked Element", unless the element sets `data-dd-action-name`.
- **The browser redacts email addresses and your patterns.** In every privacy level, each string a browser event
  carries (a click's name, an error's message, a URL) has its email addresses replaced with `[email]` and
  `config.redact_patterns` replaced with `[redacted]`, before it leaves the page. The browser has no key to hash
  an address with, so it is not the server's `[email:…]`. `PACKRAT_REDACT=-email` turns the addresses off, as it
  does on the server.

## 0.8.0

- **Captures.** For an app that sets `PACKRAT_CAPTURES=true`, the list of changed lines can also name values to
  read for a check Packrat drafted: a variable of a changed method, an instance variable or the method's return
  value, alone or followed by one of `.size`, `.present?`, `.nil?` and `.class`. The gem reads it when the method
  returns and puts it on the request's or job's span as `packrat.capture.<name>`, the first value in each trace.
  Nothing from the list is evaluated, and the gem calls no method your app defines: a value is kept only when it
  is a number, true, false, nil, a Symbol or a String of up to 100 characters, and any other object is named by
  its class. A variable named like a credential is never read. The boot line under `packrat.probes` counts them
  as `probes.captures`.

## 0.7.0

The first release on rubygems.org since 0.5.5. The 0.6 releases reached Git only, so this one brings their
changes too: in production, each process sends the lines of your app that ran, and each request or job that runs
a line a pull request changed carries that pull request's number. See the 0.6.0 to 0.6.3 entries below.

- **The boot line.** Each process that sends data sends one log line when it boots, under `packrat.boot`:
  every setting the gem chose with where it came from (`boot.settings`), and the command that started the
  process (`boot.command`). It tells you why an app reports as `storefront_web` rather than `storefront`: the name came from
  the Rails application's module because `OTEL_SERVICE_NAME` was unset. It says whether an ingest key is set,
  never the key, and names the command and Rake tasks, never their other arguments.

## 0.6.3

- **A Heroku build sends nothing.** Heroku's Ruby buildpack boots the app with `bin/rails runner` to read its
  config, and from 0.6.2 that boot sent about 520 lines of code coverage, filed under the release being replaced.
  The gem now treats a process run from `/tmp/build_` as the build, as it does `assets:precompile`.

## 0.6.2

- **Every request that runs a changed line carries its pull request, with YJIT on too.** Ruby's oneshot line
  coverage removes a probe the first time its line runs. 0.6.1 placed the probe again, and skipped that under
  YJIT, where placing a probe stops the process, so with YJIT on a line was tagged once a process. The gem now
  asks Packrat for the changed lines before Rails loads your app's code, and compiles each file a pull request
  changed outside `Coverage`, through `RubyVM::InstructionSequence.load_iseq`. A probe there is never removed,
  and no probe is placed twice.
- **A probe is on its line alone.** 0.6.1 traced every line of a method that held a changed line, which ran a
  method with a loop in it 2.6 times slower. Each changed line of a Ruby file now has its own probe, and the rest
  of the method runs as YJIT compiled it.
- **A block in a class body is probed**, such as a scope or a callback. 0.6.1 probed methods alone.
- **Templates are no longer counted by `Coverage`**, because it cannot leave one template out. The probes
  report the changed lines of a template that ran.
- **What it costs.** Measured on Packrat's pages in production mode on Ruby 3.3.8 with YJIT on, 1,500 requests
  took 4.1 s of CPU, as on 0.6.1, and 4.3 s with a probe on every line of the six busiest files.
- The boot log line under `packrat.probes` has `probes.once`: the changed lines in a file that loaded before the
  list arrived, which are still tagged once a process.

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
