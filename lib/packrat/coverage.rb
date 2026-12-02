require "coverage"

module Packrat
  # Which lines of the app's own code ran, so Packrat can say how much of a pull request's change ran in
  # production. Ruby's Coverage counts only files loaded after it starts, and Bundler.require loads this gem
  # before Rails loads the app's initializers and eager-loads app/ and lib/, so `begin` starts it when the gem is
  # required. Bootsnap leaves its compiled-code cache alone while Coverage runs. `eval: true` counts templates,
  # which Action View compiles under the template's own path (Ruby 3.2 and later report them).
  #
  # Each process sends, every five minutes and at exit, the lines that ran for the first time since its last
  # report: one log line a file under the scope `packrat.coverage`. What loading ran is `boot`; everything after
  # it is `runtime`.
  module Coverage
    SCOPE = "packrat.coverage".freeze
    EVERY = 300
    DIRS = %w[app/ lib/ config/].freeze
    SOURCES = %w[.rb .erb].freeze

    class << self
      attr_accessor :provider

      # When the gem is required. Never when something else, such as SimpleCov, already runs Coverage.
      def begin(env: ENV)
        config = Config.new(env:, rails_env: env["RAILS_ENV"] || env["RACK_ENV"])
        return unless config.allowed? && config.coverage?

        return if ::Coverage.running?

        ::Coverage.start(oneshot_lines: true, eval: true)
        @ours = true
      end

      def ours? = @ours == true

      # Once the gem has decided. Sending: report what loading ran and watch. Not sending: stop counting.
      def started(setup, root: Rails.root.to_s, at_exit: method(:at_exit))
        return unless ours?

        unless %i[configured appended].include?(setup.outcome)
          ::Coverage.result(stop: true, clear: true)
          @ours = false
          return
        end

        @root = root
        Report.new(phase: "boot", root:).call
        Process.singleton_class.prepend(AfterFork)
        watch
        # Registered after the gem's own at_exit, so it runs before the exporter shuts down.
        at_exit.call { report if @pid == Process.pid }
      end

      # A forked child (Solid Queue's or Puma's workers) keeps its parent's Coverage but not its thread.
      def watch
        @pid = Process.pid
        @thread = Thread.new do
          loop do
            sleep EVERY
            report
          rescue StandardError => error
            Packrat.failed("coverage", error)
          end
        end
      end

      def report = Report.new(phase: "runtime", root: @root).call

      def logger
        source = provider || (OpenTelemetry.logger_provider if OpenTelemetry.respond_to?(:logger_provider))
        source&.logger(name: SCOPE)
      end
    end

    module AfterFork
      def _fork
        pid = super
        Packrat::Coverage.watch if pid.zero? && Packrat::Coverage.ours?
        pid
      end
    end

    class Report
      COVERAGE = -> { ::Coverage.result(stop: false, clear: true) }

      attr_reader :files

      def initialize(phase:, root:, result: COVERAGE)
        @phase = phase
        @result = result
        @root = "#{root}/"
      end

      def call
        logger = Coverage.logger or return self

        @files = {}
        @result.call.each do |path, data|
          file = path.delete_prefix(@root)
          next unless path.start_with?(@root) && file.start_with?(*DIRS) && file.end_with?(*SOURCES)

          lines = Array(data[:oneshot_lines]).uniq.sort
          @files[file] = lines if lines.any?
        end
        emit(logger)
        self
      end

      private

      def emit(logger)
        # Without a timestamp the record is stored at time zero, outside every window a query reads.
        now = Time.now
        @files.each do |file, lines|
          logger.on_emit(body: "coverage", severity_text: "INFO", timestamp: now, attributes: {
            "coverage.phase" => @phase, "coverage.file" => file, "coverage.lines" => lines.join(","), "process.pid" => Process.pid
          })
        end
      end
    end
  end
end
