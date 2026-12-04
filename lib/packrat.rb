require "logger"
require "opentelemetry/sdk"
require "opentelemetry/exporter/otlp"
require_relative "packrat/version"
require_relative "packrat/config"
require_relative "packrat/otel/scrubber"
require_relative "packrat/otel/error_spans"
require_relative "packrat/otel/root_kind_sampler"
require_relative "packrat/otel/trace_budget"
require_relative "packrat/otel/query_names"
require_relative "packrat/otel"
require_relative "packrat/rack_span"
require_relative "packrat/browser"
require_relative "packrat/coverage"
require_relative "packrat/probes"
require_relative "packrat/boot"

module Packrat
  class << self
    attr_reader :setup
    attr_accessor :registered

    def config
      @config ||= begin
        app_module = Rails.application.class.module_parent_name
        Config.new(env: ENV, rails_env: Rails.env, app_name: app_module.underscore, app_module:)
      end
    end

    # Packrat.configure { |config| config.ingest_key = "..." }, from config/initializers/packrat.rb.
    def configure
      yield config
    end

    # An app adds to what the gem configured with ActiveSupport.on_load(:packrat) { |setup| ... }.
    def start
      @setup = Otel::Setup.new(
        config:, logger: Rails.logger, errors: Rails.error, filters: Rails.application.config.filter_parameters
      ).call
      guard("coverage") { Coverage.started(@setup) }
      guard("probes") { Probes.start(@setup) }
      guard("boot line") { Boot.new(@setup).call }
      ActiveSupport.run_load_hooks(:packrat, @setup)
    end

    # The outermost catch: whatever goes wrong, the app boots without Packrat.
    def guard(name)
      yield
    rescue StandardError, LoadError => error
      failed(name, error)
      nil
    end

    def failed(name, error)
      key = (config.key rescue nil)
      Rails.logger&.warn("Packrat: #{name} failed (#{error.class}: #{redact(error.message, key)}); the app runs without it")
    rescue StandardError
      nil
    end

    def redact(text, key)
      key ? text.to_s.gsub(key, Config::REDACTED) : text.to_s
    end
  end
end

# When Bundler.require loads the gem, before Rails loads the app's initializers and code, so they are counted.
Packrat.guard("coverage") { Packrat::Coverage.begin }

# Last: an app that loaded ActionController::Base before this gem runs the Railtie's on_load hook at once,
# and the hook calls Packrat.guard.
require_relative "packrat/railtie" if defined?(Rails::Railtie)
