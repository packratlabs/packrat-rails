require "coverage"
require "rbconfig"
require "set"

module Packrat
  # Which lines of the app's own code ran, so Packrat can say how much of a pull request's change ran in
  # production. Ruby's Coverage counts only files loaded after it starts, and Bundler.require loads this gem
  # before Rails loads the app's initializers and eager-loads app/ and lib/, so `begin` starts it when the gem is
  # required. Bootsnap leaves its compiled-code cache alone while Coverage runs. `eval: true` counts templates,
  # which Action View compiles under the template's own path (Ruby 3.2 and later report them).
  #
  # It counts in `lines` mode, never `oneshot_lines`: oneshot takes a line's event off its instruction the first
  # time the line runs, and the event of a probe on that line (Packrat::Probes) goes with it. `lines` keeps every
  # event, so YJIT compiles no line that is counted, which costs a third of the CPU when every gem is counted too.
  # `AppFiles` therefore keeps the gems and Ruby's own library out of the count.
  #
  # Each process sends, every five minutes and at exit, the lines that ran for the first time since it booted:
  # one log line a file under the scope `packrat.coverage`. What loading ran is `boot`; everything after it is
  # `runtime`, a line that ran in both included.
  module Coverage
    SCOPE = "packrat.coverage".freeze
    EVERY = 300
    DIRS = %w[app/ lib/ config/].freeze
    SOURCES = %w[.rb .erb].freeze
    LOCK = Mutex.new

    class << self
      attr_accessor :provider

      # When the gem is required. Never when something else, such as SimpleCov, already runs Coverage.
      def begin(env: ENV)
        config = Config.new(env:, rails_env: env["RAILS_ENV"] || env["RACK_ENV"])
        return unless config.allowed? && config.coverage?

        return if ::Coverage.running?

        hook = RubyVM::InstructionSequence.singleton_class if defined?(RubyVM::InstructionSequence)
        hook.prepend(AppFiles) unless hook.nil? || hook.include?(AppFiles)
        ::Coverage.start(lines: true, eval: true)
        @ours = true
      end

      def ours? = @ours == true

      # The runtime lines already sent, by file, so each is sent once.
      def sent = @sent ||= Hash.new { |files, file| files[file] = Set.new }

      # Whether a file Ruby is about to load is a gem's or Ruby's own. Read from where RubyGems and Ruby keep
      # them, never from Rails.root: asking Rails for its root while config/application.rb is still defining the
      # application builds a second one.
      def library?(path) = path.start_with?(*libraries)

      def libraries
        @libraries ||= begin
          dirs = Gem.path + [ Gem.default_dir ] + RbConfig::CONFIG.values_at("rubylibdir", "sitedir", "vendordir")
          dirs.compact.flat_map { |dir| [ dir, (File.realpath(dir) rescue nil) ] }.compact.uniq.map { |dir| "#{dir}/" }
        end
      end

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

      def report = LOCK.synchronize { Report.new(phase: "runtime", root: @root, sent:).call }

      def logger
        source = provider || (OpenTelemetry.logger_provider if OpenTelemetry.respond_to?(:logger_provider))
        source&.logger(name: SCOPE)
      end
    end

    # Ruby asks `load_iseq` for each file it is about to load, and counts no file compiled here: only one it
    # compiles itself gets a place in Coverage's result. So each file of a gem or of Ruby's own library is compiled
    # here, as Bootsnap compiles it, and the gems and Rails run at full speed. Prepended in front of Bootsnap's
    # hook, which answers nil while Coverage runs and is asked as before once this gem has stopped counting.
    module AppFiles
      def load_iseq(path)
        return (super if defined?(super)) unless Packrat::Coverage.ours?
        return unless Packrat::Coverage.library?(path)

        begin
          RubyVM::InstructionSequence.compile_file(path)
        rescue ScriptError, StandardError
          # Ruby compiles the file itself and raises what is wrong with it.
          nil
        end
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

      def initialize(phase:, root:, result: COVERAGE, sent: nil)
        @phase = phase
        @result = result
        @root = "#{root}/"
        @sent = sent
      end

      def call
        logger = Coverage.logger or return self

        @files = {}
        @result.call.each do |path, data|
          file = path.delete_prefix(@root)
          next unless path.start_with?(@root) && file.start_with?(*DIRS) && file.end_with?(*SOURCES)

          lines = ran(data[:lines])
          lines = lines.select { |line| @sent[file].add?(line) } if @sent
          @files[file] = lines if lines.any?
        end
        emit(logger)
        self
      end

      private

      # `lines` mode gives a count for each line since the last read, nil where no code is.
      def ran(counts) = Array(counts).each_index.select { |index| counts[index]&.positive? }.map { |index| index + 1 }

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
