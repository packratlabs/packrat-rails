require "socket"
require "uri"

module Packrat
  # Everything the gem reads, all of it from the environment. An OTEL_* variable that is set always
  # wins: the gem fills in only what the standard variables leave empty.
  class Config
    DEFAULT_URL = "https://ingest.packrat.sh".freeze
    INSTRUMENTATIONS = %w[rack action_pack action_view active_job net_http pg mysql2 sidekiq redis aws_sdk concurrent_ruby rake logger].freeze
    COMMIT_VARIABLES = %w[BUILD_COMMIT HEROKU_SLUG_COMMIT SOURCE_VERSION].freeze
    REDACTIONS = %w[email ip].freeze
    PRIVACY = %w[standard strict].freeze
    # A platform's build runs these with the new code, minutes before any process serves it.
    BUILD_TASKS = %w[assets:precompile assets:clean].freeze
    # Heroku's Ruby buildpack also boots the app with `bin/rails runner` to read its config, from here.
    BUILD_DIRECTORY = "/tmp/build_".freeze
    REDACTED = "[redacted]".freeze
    DISTRO_ATTRIBUTES = { "telemetry.distro.name" => "packrat-rails", "telemetry.distro.version" => VERSION }.freeze

    attr_reader :rails_env, :app_name, :app_module, :redactor
    attr_writer :ingest_key, :ingest_url, :privacy, :redact_keys, :redact_patterns, :debug_export, :browser, :trace_span_limit

    def initialize(env: ENV, rails_env: nil, app_name: nil, app_module: nil, tasks: nil, program: $PROGRAM_NAME)
      @env = env
      @app_module = app_module
      @tasks = tasks
      @program = program
      @rails_env = rails_env.to_s
      @app_name = app_name
    end

    # The variable wins over the initializer, so a deploy can change the key without a commit.
    def key
      present(@env["PACKRAT_INGEST_KEY"]) || present(@ingest_key)
    end

    def url
      (present(@env["PACKRAT_INGEST_URL"]) || present(@ingest_url) || DEFAULT_URL).chomp("/")
    end

    def traces_endpoint
      "#{url}/v1/traces"
    end

    def logs_endpoint
      "#{url}/v1/logs"
    end

    def headers
      { "Authorization" => key }
    end

    # Why the gem does nothing, or nil when it runs. Test is silent: a line per test process is noise.
    def off_reason
      if rails_env == "test" then nil
      elsif flag?("PACKRAT_DISABLED") then "PACKRAT_DISABLED is set, so nothing is sent"
      elsif sdk_disabled? then "OTEL_SDK_DISABLED is true, so nothing is sent"
      elsif building? then "this is the build, so nothing is sent"
      elsif key.nil? then "no ingest key is set (PACKRAT_INGEST_KEY or config.ingest_key), so nothing is sent"
      end
    end

    def enabled?
      allowed? && !key.nil?
    end

    # Everything but the key. The middleware is placed before config/initializers set the key.
    def allowed?
      rails_env != "test" && !flag?("PACKRAT_DISABLED") && !sdk_disabled? && !building?
    end

    # PACKRAT_OTEL_INSTRUMENTATIONS=sidekiq,-pg adds sidekiq to the allowlist and takes pg out.
    def instrumentations
      adjusted(INSTRUMENTATIONS, "PACKRAT_OTEL_INSTRUMENTATIONS")
    end

    # PACKRAT_REDACT=-ip stops masking IP addresses.
    def redactions
      adjusted(REDACTIONS, "PACKRAT_REDACT") & REDACTIONS
    end

    # A value that is neither name is strict: a misspelling should not send more than was meant.
    def privacy
      value = (present(@env["PACKRAT_PRIVACY"]) || present(@privacy) || "standard").downcase
      PRIVACY.include?(value) ? value : "strict"
    end

    def strict?
      privacy == "strict"
    end

    # Attribute and parameter names whose whole value is redacted: config.redact_keys = %w[ssn account_number].
    def redact_keys
      Array(@redact_keys).map { |name| name.to_s.strip }.reject(&:empty?).uniq
    end

    # A string is matched literally, so a pattern written without regex syntax redacts what it says.
    def redact_patterns
      Array(@redact_patterns).filter_map do |pattern|
        pattern.is_a?(Regexp) ? pattern : (Regexp.new(Regexp.escape(pattern.to_s)) unless pattern.to_s.empty?)
      end
    end

    # config.redact { |value, name| value.gsub(NAME, "[name]") } runs on every string after the gem's own
    # redaction; name is the attribute's, or nil for a log line.
    def redact(&block)
      @redactor = block
    end

    # Which pages send browser events: true, false, or a lambda that gets the request. A controller's
    # packrat_browser and skip_packrat_browser win for the actions they name.
    def browser
      @browser.nil? ? true : @browser
    end

    def browser?
      browser != false
    end

    # The variable wins over the initializer, so PACKRAT_DEBUG_EXPORT=0 silences a committed setting.
    def debug_export?
      set?("PACKRAT_DEBUG_EXPORT") ? flag?("PACKRAT_DEBUG_EXPORT") : !!@debug_export
    end

    # The most spans one trace keeps in a process; nil keeps them all. PACKRAT_TRACE_SPAN_LIMIT wins
    # over the initializer, and 0 means no limit.
    # Which lines of the app ran (Packrat::Coverage) and which requests ran a pull request's change
    # (Packrat::Probes), both on in production. PACKRAT_COVERAGE=false or PACKRAT_PROBES=false turns one off.
    def coverage? = production? && !off?("PACKRAT_COVERAGE")
    def probes? = production? && !off?("PACKRAT_PROBES")
    # Values read out of the app's own variables for a check (Packrat::Probes::Capture), so off unless asked for.
    def captures? = probes? && flag?("PACKRAT_CAPTURES")
    def production? = rails_env == "production"

    def trace_span_limit
      value = [ present(@env["PACKRAT_TRACE_SPAN_LIMIT"]), @trace_span_limit ].compact.first
      limit = Integer(value.to_s, exception: false) if value
      return Otel::TraceBudget::SPANS if limit.nil? || limit.negative?

      limit.zero? ? nil : limit
    end

    def service_name
      present(@env["OTEL_SERVICE_NAME"]) || env_attributes["service.name"] || app_name
    end

    def environment
      env_attributes["deployment.environment.name"] || env_attributes["deployment.environment"] || rails_env
    end

    def service_version
      env_attributes["service.version"] || COMMIT_VARIABLES.lazy.map { |name| present(@env[name]) }.find(&:itself)
    end

    # Only what the standard variables leave unset; the SDK's default resource already holds theirs.
    def resource_attributes
      {}.tap do |attributes|
        attributes["service.name"] = app_name if app_name && service_name == app_name
        unless env_attributes.key?("deployment.environment.name") || env_attributes.key?("deployment.environment")
          attributes["deployment.environment.name"] = rails_env
        end
        version = service_version
        attributes["service.version"] = version if version && !env_attributes.key?("service.version")
        attributes["service.instance.id"] = instance_id unless env_attributes.key?("service.instance.id")
        # Packrat reads telemetry.distro.name to tell this gem's data from a hand-built setup.
        DISTRO_ATTRIBUTES.each { |name, value| attributes[name] = value unless env_attributes.key?(name) }
      end
    end

    # Each setting the gem chose, and where it came from: [name, value, source]. Packrat::Boot sends it, so a name
    # nobody recognizes can be traced to the variable, or the lack of one, that gave it.
    def settings
      [
        [ "service.name", service_name, service_name_source ],
        [ "deployment.environment.name", environment, environment_source ],
        [ "service.version", service_version, service_version_source ],
        [ "service.instance.id", instance_id, instance_id_source ],
        [ "ingest_key", key ? "set" : "unset", chosen("PACKRAT_INGEST_KEY", @ingest_key, "config.ingest_key", "none set") ],
        [ "ingest_url", url, chosen("PACKRAT_INGEST_URL", @ingest_url, "config.ingest_url", "default") ],
        [ "privacy", privacy, chosen("PACKRAT_PRIVACY", @privacy, "config.privacy", "default") ],
        [ "coverage", coverage? ? "on" : "off", switch_source("PACKRAT_COVERAGE") ],
        [ "probes", probes? ? "on" : "off", switch_source("PACKRAT_PROBES") ],
        [ "captures", captures? ? "on" : "off", switch_source("PACKRAT_CAPTURES") ],
        [ "browser", browser? ? "on" : "off", @browser.nil? ? "default" : "config.browser" ]
      ]
    end

    def set?(name)
      !present(@env[name]).nil?
    end

    # The app's own exporter names the ingest host, so a second exporter would send every span twice.
    def app_exports_to_packrat?
      ours = URI(url).then { |uri| [ uri.host, uri.port ] }
      %w[OTEL_EXPORTER_OTLP_ENDPOINT OTEL_EXPORTER_OTLP_TRACES_ENDPOINT].any? do |name|
        (URI(present(@env[name]).to_s).then { |uri| [ uri.host, uri.port ] } rescue nil) == ours
      end
    end

    def inspect
      "#<#{self.class.name} url=#{url} key=#{key ? REDACTED : 'unset'} service=#{service_name} environment=#{environment} privacy=#{privacy}>"
    end
    alias to_s inspect

    private

    # DYNO names the process on Heroku and build.io: web.1, worker.2.
    def instance_id
      env_attributes["service.instance.id"] || present(@env["DYNO"]) || Socket.gethostname
    end

    def service_name_source
      if set?("OTEL_SERVICE_NAME") then "OTEL_SERVICE_NAME"
      elsif env_attributes["service.name"] then "OTEL_RESOURCE_ATTRIBUTES"
      elsif app_name then "the Rails application's module#{" (#{app_module})" if app_module}"
      else "none set"
      end
    end

    def environment_source
      env_attributes["deployment.environment.name"] || env_attributes["deployment.environment"] ? "OTEL_RESOURCE_ATTRIBUTES" : "RAILS_ENV"
    end

    def service_version_source
      return "OTEL_RESOURCE_ATTRIBUTES" if env_attributes["service.version"]

      COMMIT_VARIABLES.find { |name| set?(name) } || "none set"
    end

    def instance_id_source
      if env_attributes["service.instance.id"] then "OTEL_RESOURCE_ATTRIBUTES"
      elsif set?("DYNO") then "DYNO"
      else "the hostname"
      end
    end

    def chosen(variable, assigned, setting, fallback)
      if set?(variable) then variable
      elsif present(assigned) then setting
      else fallback
      end
    end

    def switch_source(variable)
      if set?(variable) then variable
      elsif production? then "default"
      else "RAILS_ENV (production only)"
      end
    end

    # The SDK reads OTEL_RESOURCE_ATTRIBUTES the same way: split on commas, then on "=".
    def env_attributes
      @env_attributes ||= @env["OTEL_RESOURCE_ATTRIBUTES"].to_s.split(",").filter_map do |pair|
        name, value = pair.split("=", 2).map { |part| part.to_s.strip }
        [ name, value ] unless name.empty? || value.empty?
      end.to_h
    end

    def adjusted(defaults, name)
      @env[name].to_s.split(",").map(&:strip).reject(&:empty?).reduce(defaults.dup) do |names, entry|
        entry.start_with?("-") ? names - [ entry.delete_prefix("-") ] : names | [ entry ]
      end
    end

    def building?
      tasks = @tasks || (defined?(Rake) && Rake.respond_to?(:application) ? Rake.application.top_level_tasks : [])
      tasks.intersect?(BUILD_TASKS) || @program.to_s.start_with?(BUILD_DIRECTORY)
    end

    def sdk_disabled?
      @env["OTEL_SDK_DISABLED"].to_s.strip.casecmp?("true")
    end

    def off?(name)
      %w[0 false no].include?(present(@env[name]).to_s.downcase)
    end

    def flag?(name)
      value = present(@env[name])
      !value.nil? && !%w[0 false no].include?(value.downcase)
    end

    def present(value)
      value = value.to_s.strip
      value.empty? ? nil : value
    end
  end
end
