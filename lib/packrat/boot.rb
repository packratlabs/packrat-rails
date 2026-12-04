require "json"

module Packrat
  # One log line from each process that sends: every setting the gem chose and where it came from, and the command
  # that started the process. Packrat keeps it beside the app's hosts, so an app nobody recognizes can be explained
  # without asking anyone what their environment holds.
  class Boot
    SCOPE = "packrat.boot".freeze
    SENDING = %i[configured appended].freeze
    RESOURCE = "the app's OpenTelemetry resource".freeze
    FROM_RESOURCE = %w[service.name deployment.environment.name service.version].freeze
    # A Rails command's first argument names it; anything after can be code (`rails runner`), so it is never sent.
    COMMAND = /\A[a-z][a-z0-9:_-]*\z/

    class << self
      attr_accessor :log_provider
    end

    attr_reader :attributes

    def initialize(setup, program: $PROGRAM_NAME, argv: ARGV, tasks: nil)
      @setup = setup
      @program = program
      @argv = argv
      @tasks = tasks
    end

    def call
      return self unless SENDING.include?(@setup.outcome)

      source = self.class.log_provider || (OpenTelemetry.logger_provider if OpenTelemetry.respond_to?(:logger_provider))
      logger = source&.logger(name: SCOPE) or return self

      @attributes = { "boot.settings" => JSON.generate(settings), "boot.command" => command, "process.pid" => Process.pid }
      logger.on_emit(body: "boot", severity_text: "INFO", timestamp: Time.now, attributes: @attributes)
      self
    end

    def settings
      chosen = { "service.name" => @setup.service, "deployment.environment.name" => @setup.environment,
                 "service.version" => @setup.version }
      @setup.config.settings.map do |name, value, source|
        # In an app with its own OpenTelemetry, its resource names it; the version falls back to the gem's.
        if @setup.outcome == :appended && FROM_RESOURCE.include?(name) && (name != "service.version" || chosen[name] != value)
          { "name" => name, "value" => chosen[name], "source" => RESOURCE }
        else
          { "name" => name, "value" => value, "source" => source }
        end
      end
    end

    def command
      program = File.basename(@program.to_s)
      tasks = @tasks || (Rake.application.top_level_tasks if defined?(Rake) && Rake.respond_to?(:application))
      return [ program, *tasks ].join(" ") if tasks&.any?
      return "#{program} #{@argv.first}" if program == "rails" && @argv.first.to_s.match?(COMMAND)

      program
    end
  end
end
