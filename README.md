# packrat-rails

Tests check your code. [Packrat](https://packrat.sh) checks production: it verifies every pull
request after it deploys and tells you which aren't working.

1. **Claude opens a pull request with checks.** Before Claude Code opens a pull request, the
   [Packrat plugin](https://packrat.sh/docs/claude-code-plugin) drafts the checks it should pass in
   production, such as "checkout errors stay under 0.1%", and when to run them.
2. **Packrat verifies it in production.** When the deploy goes live, Packrat runs each check against
   your app's traces and logs. The pull request is marked **Worked**, **Worked in part**,
   **Did not work** or **Not verified**, in the `/packrat` pane in Claude Code and in a comment on the
   pull request.
3. **Claude follows up.** When a pull request doesn't work, Packrat opens an issue. Run
   `/packrat:ask` with its ID, and Claude reads the production data behind it to find the cause and
   open a fix.

This gem sends Packrat that data from a Rails app. It sets up OpenTelemetry to send exceptions,
traces and logs, and adds a script to your pages that sends browser events, all with one key. It requires Rails 7.1 or newer and Ruby 3.1 or newer.

## Install

Run the setup command in your app's repository. It installs the Packrat CLI, and Claude Code adds
the gem and opens a pull request:

```sh
curl -fsSL https://packrat.sh/setup | sh
```

To add the gem by hand, use the ingest key from your Packrat setup page:

```sh
bundle add packrat-rails
bin/rails generate packrat --ingest-key=packrat_ingest_…
bin/rails server
```

The generator creates `config/initializers/packrat.rb` and turns on the
[Packrat plugin for Claude Code](https://packrat.sh/docs/claude-code-plugin) in `.claude/settings.json`.
An ingest key can only send data, so you can commit both files.

To turn the gem off, set `PACKRAT_DISABLED=1`. The app then boots as if the gem were not installed.
The gem is also off while `assets:precompile` runs, so a build that boots your new code is not
recorded as a deploy.

## Privacy

The gem redacts data inside your app's process, before anything is exported: email addresses,
IP addresses, your `filter_parameters` and credentials. Strict privacy sends no log text, query strings
or exception messages. See [Privacy](https://packrat.sh/docs/ruby-on-rails#privacy) for what is sent
at each level and how to redact your own data.

## Browser events

The gem adds a script to every HTML page your app renders. The script sends browser events to
Packrat: page views, clicks, JavaScript errors, the requests the page makes, and Web Vitals. Packrat
uses them to check a pull request that changes a page against what visitors did on it.

Browser events are on by default and need no setup. The gem serves the script from your app at
`/packrat/browser-<version>.js` and adds a `<script defer>` tag before `</head>`. It leaves alone
responses that are not HTML, downloads, streamed responses and Turbo Frame requests.

The script names the signed-in user, so you can find one person's sessions. It reads `Current.user`,
Clearance's or Devise's signed-in user, or else a public `current_user` on the controller. It sends the user's `id`,
and `admin: true` when `admin?` returns `true`, so Packrat can leave your staff's sessions out.

To turn browser events off, set `config.browser` in `config/initializers/packrat.rb`:

```ruby
Packrat.configure do |config|
  config.browser = false
end
```

To choose pages by request, pass a lambda. It gets the request and returns `true` to send events:

```ruby
config.browser = ->(request) { !request.path.start_with?("/admin") }
```

A controller can choose for its own actions. Both macros take `only:` and `except:`, and they win
over `config.browser` for the actions they name:

```ruby
class Admin::BaseController < ApplicationController
  skip_packrat_browser
end

class CheckoutsController < ApplicationController
  packrat_browser only: %i[new show]
end
```

To keep an element's text out of click names, add `data-packrat-hide` to it or to a parent. A click
inside it is sent as `(hidden)`. The script also hides clicks inside `data-sentry-block` and
`data-sentry-mask`.

```erb
<div data-packrat-hide><%= @account.api_key %></div>
```

The script redacts query string values in the URLs it sends, using the same parameter names the gem
redacts on the server: credentials, your `filter_parameters` and `config.redact_keys`. In every string an
event carries, such as a click's name or an error's message, it replaces email addresses with `[email]` and
your `config.redact_patterns` with `[redacted]`. With `config.privacy = :strict`, it sends URLs without their
query strings and names every click "Masked Element", unless the element sets `data-dd-action-name`.

If your app sets a content security policy, allow the script to send to the ingest host:

```ruby
Rails.application.config.content_security_policy do |policy|
  policy.connect_src :self, "https://ingest.packrat.sh"
end
```

The script tag carries your policy's nonce when Rails generates one, and it loads from your own host,
so `script-src 'self'` allows it.

## Which code ran

In production, the gem tells Packrat which of your app's lines ran and which requests and jobs ran a pull
request's change, so Packrat can say how much of each pull request ran and where.

- **Lines that ran.** The gem starts Ruby's `Coverage` when Bundler loads it, before Rails loads your app's
  code, and each process sends the lines that ran for the first time every five minutes. It counts only files
  under `app/`, `lib/` and `config/`. If something else already runs `Coverage`, such as SimpleCov, the gem
  leaves it alone.
- **Requests that ran a change.** While your app boots, each process asks Packrat once which lines its version's
  pull requests changed, and puts a probe on each one. Every request or job that runs one of those lines carries
  the pull request's number. The list names each file by a hash of its path, and a version Packrat has no list
  for yet gets no probes.

- **Captures**, off unless you set `PACKRAT_CAPTURES=true`. A check Packrat drafts for a pull request can need a
  value your app does not record, such as how many rows a job wrote. The list then names a variable of a changed
  method, and the gem reads it when that method returns and adds it to the request's or job's span as
  `packrat.capture.<name>`. Packrat names only variables in methods the pull request changed. The gem reads a
  local, an instance variable or the return value, alone or followed by `.size`, `.present?`, `.nil?` or
  `.class`. It evaluates nothing from the list and calls no method your app defines: it keeps a number, true,
  false, nil, a Symbol or a String of up to 100 characters, and names any other object by its class. It never
  reads a variable named like a credential (`api_key`, `token`), and a string goes through the same redaction as
  every other attribute.

### How the two work together

Ruby's `Coverage` removes a probe from a line the first time the line runs. So the gem asks for the list before
Rails loads your app's code, and compiles each file on it outside `Coverage`, through
`RubyVM::InstructionSequence.load_iseq`, in front of Bootsnap. The probes report which lines of those files ran.
Templates are compiled outside `Coverage` too, and the probes report their changed lines.

A file that loads before the list arrives is counted by `Coverage`, and a changed line in it is tagged the first
time it runs in a process and not again. The gem asks from its Railtie's initializer, which runs before
`config/initializers`, when `PACKRAT_INGEST_KEY` is set, and before the eager load when
`config/initializers/packrat.rb` sets the key. The boot log line under `packrat.probes` counts those lines as
`probes.once`.

### What it costs

- **Requests.** Nothing you can measure, unless a changed line is itself in a hot loop: each run of a probed line
  costs about 0.2 microseconds. On Packrat's own pages, 1,500 requests took 4.1 s of CPU with or without a list, and
  4.3 s with a probe on every line of the six busiest files.
- **Boot.** `Coverage` makes Bootsnap skip its compiled-code cache: 3.0 s against 2.3 s for Packrat. The ask has
  a 2 second timeout. The probes are placed before Rails turns YJIT on, where each costs microseconds. A
  template's probe is placed when the template first compiles, with YJIT on, which stops the process for about
  20 ms; the gem places at most 20 of those a process.

To turn either off, set `PACKRAT_COVERAGE=false` or `PACKRAT_PROBES=false`.

## The boot line

Each process that sends data sends one log line when it boots, under the scope `packrat.boot`. It lists every
setting the gem chose and where the value came from, such as a service name taken from the Rails application's
module because `OTEL_SERVICE_NAME` is unset, and the command that started the process (`rails db:migrate`, `puma`).
It names the command and Rake tasks only, never their other arguments, and says whether an ingest key is set,
never the key. Packrat shows it with each of your app's hosts, so you can see why an app reports under a name or
environment you didn't expect.

## Documentation

The [Ruby on Rails guide](https://packrat.sh/docs/ruby-on-rails) covers the generator's options,
configuration, privacy, how to see what is sent, and running beside Sentry, Datadog or your own
OpenTelemetry setup.

Released under the MIT License. The browser script bundles Datadog's browser SDK under the Apache License 2.0; see `LICENSE-THIRD-PARTY`.
