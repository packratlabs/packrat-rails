require "test_helper"

class ConfigTest < PackratTest
  def test_defaults
    config = Packrat::Config.new(env: { "PACKRAT_INGEST_KEY" => CANARY }, rails_env: "production", app_name: "shop")

    assert_equal "https://ingest.packrat.sh", config.url
    assert_equal "https://ingest.packrat.sh/v1/traces", config.traces_endpoint
    assert_equal "https://ingest.packrat.sh/v1/logs", config.logs_endpoint
    assert_equal({ "Authorization" => CANARY }, config.headers)
    assert_equal %w[rack action_pack action_view active_job net_http pg mysql2 sidekiq redis aws_sdk concurrent_ruby rake logger], config.instrumentations
    assert config.enabled?
  end

  def test_names_come_from_rails_when_the_standard_variables_are_unset
    config = config({ "HEROKU_SLUG_COMMIT" => "abc123", "DYNO" => "web.1" })

    assert_equal "shop", config.service_name
    assert_equal "production", config.environment
    assert_equal({ "service.name" => "shop", "deployment.environment.name" => "production", "service.version" => "abc123",
                   "service.instance.id" => "web.1", "telemetry.distro.name" => "packrat-rails",
                   "telemetry.distro.version" => Packrat::VERSION }, config.resource_attributes)
    assert_equal Socket.gethostname, config({}).resource_attributes["service.instance.id"]
  end

  def test_standard_variables_win
    config = config({ "OTEL_SERVICE_NAME" => "storefront", "BUILD_COMMIT" => "abc123",
                      "OTEL_RESOURCE_ATTRIBUTES" => "deployment.environment=staging,service.version=v9,service.instance.id=a," \
                                                    "telemetry.distro.name=custom,telemetry.distro.version=1" })

    assert_equal "storefront", config.service_name
    assert_equal "staging", config.environment
    assert_equal "v9", config.service_version
    assert_empty config.resource_attributes
  end

  def test_service_name_from_resource_attributes
    config = config({ "OTEL_RESOURCE_ATTRIBUTES" => "service.name=api" })

    assert_equal "api", config.service_name
    refute config.resource_attributes.key?("service.name")
  end

  def test_off_reasons
    assert_equal "no ingest key is set (PACKRAT_INGEST_KEY or config.ingest_key), so nothing is sent", config({ "PACKRAT_INGEST_KEY" => "" }).off_reason
    assert_equal "PACKRAT_DISABLED is set, so nothing is sent", config({ "PACKRAT_DISABLED" => "1" }).off_reason
    assert_equal "OTEL_SDK_DISABLED is true, so nothing is sent", config({ "OTEL_SDK_DISABLED" => "true" }).off_reason
    assert_nil config({ "PACKRAT_DISABLED" => "1" }, rails_env: "test").off_reason
    refute config(rails_env: "test").enabled?
    refute config({ "PACKRAT_DISABLED" => "1" }).enabled?
    assert config({ "PACKRAT_DISABLED" => "0" }).enabled?
  end

  def test_the_asset_build_sends_nothing
    building = Packrat::Config.new(env: { "PACKRAT_INGEST_KEY" => CANARY }, rails_env: "production", tasks: %w[assets:precompile])

    refute building.allowed?
    assert_equal "this is the build, so nothing is sent", building.off_reason
    assert Packrat::Config.new(env: { "PACKRAT_INGEST_KEY" => CANARY }, rails_env: "production", tasks: %w[db:migrate]).enabled?
  end

  def test_a_rails_runner_in_the_heroku_build_sends_nothing
    runner = Packrat::Config.new(env: { "PACKRAT_INGEST_KEY" => CANARY }, rails_env: "production", tasks: [], program: "/tmp/build_265b2d54/bin/rails")

    refute runner.allowed?
    assert_equal "this is the build, so nothing is sent", runner.off_reason
    assert Packrat::Config.new(env: { "PACKRAT_INGEST_KEY" => CANARY }, rails_env: "production", tasks: [], program: "/app/bin/rails").enabled?
  end

  def test_the_key_from_the_initializer
    config = config({ "PACKRAT_INGEST_KEY" => "" })
    refute config.enabled?
    assert config.allowed?

    config.ingest_key = CANARY
    assert_equal CANARY, config.key
    assert config.enabled?
  end

  def test_the_url_from_the_initializer
    configured = config({ "PACKRAT_INGEST_URL" => "" })
    configured.ingest_url = "http://localhost:3100/"
    assert_equal "http://localhost:3100", configured.url

    configured = config
    configured.ingest_url = "http://localhost:3100"
    assert_equal URL, configured.url
  end

  def test_the_variable_wins_over_the_initializer
    configured = config
    configured.ingest_key = "packrat_ingest_from_initializer"

    assert_equal CANARY, configured.key
  end

  def test_instrumentations_add_and_remove
    config = config({ "PACKRAT_OTEL_INSTRUMENTATIONS" => "faraday, -pg,rack,sidekiq" })

    assert_equal %w[rack action_pack action_view active_job net_http mysql2 sidekiq redis aws_sdk concurrent_ruby rake logger faraday],
                 config.instrumentations
  end

  def test_privacy_is_standard_until_strict_is_asked_for
    assert_equal "standard", config.privacy
    refute config.strict?
    assert_predicate config({ "PACKRAT_PRIVACY" => "strict" }), :strict?

    from_initializer = config
    from_initializer.privacy = :strict
    assert_predicate from_initializer, :strict?
  end

  def test_the_privacy_variable_wins_over_the_initializer
    loose = config({ "PACKRAT_PRIVACY" => "standard" })
    loose.privacy = :strict

    refute loose.strict?
  end

  def test_a_misspelled_privacy_is_strict
    assert_predicate config({ "PACKRAT_PRIVACY" => "strcit" }), :strict?
  end

  def test_the_apps_own_redaction
    own = config
    own.redact_keys = [ :ssn, " ", "account_number" ]
    own.redact_patterns = [ /acct \d+/, "ORD-1.2", "" ]
    own.redact { |value, _name| value }

    assert_equal %w[ssn account_number], own.redact_keys
    assert_equal [ /acct \d+/, /ORD\-1\.2/ ], own.redact_patterns
    assert_kind_of Proc, own.redactor
  end

  def test_trace_span_limit_from_the_initializer_or_the_variable
    assert_equal 5_000, config.trace_span_limit
    assert_equal 1_000_000, config({ "PACKRAT_TRACE_SPAN_LIMIT" => "1000000" }).trace_span_limit
    assert_nil config({ "PACKRAT_TRACE_SPAN_LIMIT" => "0" }).trace_span_limit

    from_initializer = config
    from_initializer.trace_span_limit = 20_000
    assert_equal 20_000, from_initializer.trace_span_limit

    overridden = config({ "PACKRAT_TRACE_SPAN_LIMIT" => "50000" })
    overridden.trace_span_limit = 20_000
    assert_equal 50_000, overridden.trace_span_limit
  end

  def test_an_unreadable_trace_span_limit_keeps_the_default
    assert_equal 5_000, config({ "PACKRAT_TRACE_SPAN_LIMIT" => "lots" }).trace_span_limit
    assert_equal 5_000, config({ "PACKRAT_TRACE_SPAN_LIMIT" => "-1" }).trace_span_limit
  end

  def test_debug_export_from_the_initializer_or_the_variable
    refute config.debug_export?
    assert_predicate config({ "PACKRAT_DEBUG_EXPORT" => "1" }), :debug_export?

    from_initializer = config
    from_initializer.debug_export = true
    assert_predicate from_initializer, :debug_export?

    silenced = config({ "PACKRAT_DEBUG_EXPORT" => "0" })
    silenced.debug_export = true
    refute silenced.debug_export?
  end

  def test_redactions_can_be_turned_off_one_at_a_time
    assert_equal %w[email ip], config.redactions
    assert_equal %w[email], config({ "PACKRAT_REDACT" => "-ip" }).redactions
    assert_empty config({ "PACKRAT_REDACT" => "-ip,-email" }).redactions
    assert_equal %w[email ip], config({ "PACKRAT_REDACT" => "credit_card" }).redactions
  end

  def test_app_exports_to_packrat
    assert config({ "PACKRAT_INGEST_URL" => "", "OTEL_EXPORTER_OTLP_ENDPOINT" => "https://ingest.packrat.sh" }).app_exports_to_packrat?
    assert config({ "PACKRAT_INGEST_URL" => "", "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => "https://ingest.packrat.sh/v1/traces" }).app_exports_to_packrat?
    refute config({ "OTEL_EXPORTER_OTLP_ENDPOINT" => "https://api.honeycomb.io" }).app_exports_to_packrat?
    refute config({ "OTEL_EXPORTER_OTLP_ENDPOINT" => "not a url ::" }).app_exports_to_packrat?
    refute config({ "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://127.0.0.1:4318" }).app_exports_to_packrat?
  end

  def test_inspect_redacts_the_key
    config = self.config

    refute_includes config.inspect, CANARY
    refute_includes config.to_s, CANARY
    assert_includes config.inspect, "[redacted]"
  end

  def test_settings_name_where_each_value_came_from
    source = ->(name, env = {}, **options) { config(env, **options).settings.to_h { |row| [ row[0], row[2] ] }.fetch(name) }

    {
      [ "service.name", {}, {} ] => "the Rails application's module",
      [ "service.name", {}, { app_module: "Storefront" } ] => "the Rails application's module (Storefront)",
      [ "service.name", { "OTEL_SERVICE_NAME" => "api" }, {} ] => "OTEL_SERVICE_NAME",
      [ "service.name", { "OTEL_RESOURCE_ATTRIBUTES" => "service.name=api" }, {} ] => "OTEL_RESOURCE_ATTRIBUTES",
      [ "service.name", {}, { app_name: nil } ] => "none set",
      [ "deployment.environment.name", {}, {} ] => "RAILS_ENV",
      [ "deployment.environment.name", { "OTEL_RESOURCE_ATTRIBUTES" => "deployment.environment=qa" }, {} ] => "OTEL_RESOURCE_ATTRIBUTES",
      [ "service.version", {}, {} ] => "none set",
      [ "service.version", { "SOURCE_VERSION" => "abc" }, {} ] => "SOURCE_VERSION",
      [ "service.instance.id", {}, {} ] => "the hostname",
      [ "service.instance.id", { "DYNO" => "web.1" }, {} ] => "DYNO",
      [ "ingest_key", { "PACKRAT_INGEST_KEY" => "" }, {} ] => "none set",
      [ "ingest_url", { "PACKRAT_INGEST_URL" => "" }, {} ] => "default",
      [ "privacy", { "PACKRAT_PRIVACY" => "strict" }, {} ] => "PACKRAT_PRIVACY",
      [ "coverage", {}, { rails_env: "development" } ] => "RAILS_ENV (production only)",
      [ "coverage", { "PACKRAT_COVERAGE" => "false" }, {} ] => "PACKRAT_COVERAGE",
      [ "probes", {}, {} ] => "default"
    }.each do |(name, env, options), expected|
      assert_equal expected, source.(name, env, **options), [ name, env, options ].inspect
    end
  end

  def test_settings_name_the_initializer
    config = config({ "PACKRAT_INGEST_KEY" => "", "PACKRAT_INGEST_URL" => "" })
    config.ingest_key = CANARY
    config.privacy = "strict"
    config.browser = false
    sources = config.settings.to_h { |name, value, source| [ name, [ value, source ] ] }

    assert_equal %w[set config.ingest_key], sources["ingest_key"]
    assert_equal %w[strict config.privacy], sources["privacy"]
    assert_equal %w[off config.browser], sources["browser"]
    refute_includes config.settings.inspect, CANARY
  end
end
