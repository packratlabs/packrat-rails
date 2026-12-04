require "coverage"

module Packrat
  # Which lines of the app's own code ran, so Packrat can say how much of a pull request's change ran in
  # production. Ruby's Coverage counts only files loaded after it starts, and Bundler.require loads this gem
  # before Rails loads the app's initializers and eager-loads app/ and lib/, so `begin` starts it when the gem is
  # required. Bootsnap leaves its compiled-code cache alone while Coverage runs.
  #
  # Oneshot coverage takes a probe off a line the first time the line runs (see Packrat::Probes), so two things
  # are not counted here: a file a pull request changed, which Probes compiles itself, and every template, because
  # `eval: true` cannot leave one template out. The probes report the lines they see run of both.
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

        ::Coverage.start(oneshot_lines: true)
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
        Report.new(phase: "boot", root:, probed: -> { Probes.loaded_lines }).call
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

      def report = Report.new(phase: "runtime", root: @root, probed: -> { Probes.ran_lines }).call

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

      # `probed` answers path => lines for the files Coverage does not count.
      def initialize(phase:, root:, result: COVERAGE, probed: -> { {} })
        @phase = phase
        @result = result
        @probed = probed
        @root = "#{root}/"
      end

      def call
        logger = Coverage.logger or return self

        @files = {}
        counted = @result.call.transform_values { |data| Array(data[:oneshot_lines]) }
        counted.merge(@probed.call) { |_, lines, more| lines + more }.each do |path, lines|
          file = path.delete_prefix(@root)
          next unless path.start_with?(@root) && file.start_with?(*DIRS) && file.end_with?(*SOURCES)

          @files[file] = lines.uniq.sort if lines.any?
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
