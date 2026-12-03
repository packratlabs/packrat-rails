require "concurrent/map"
require "coverage"
require "digest"
require "json"
require "net/http"
require "set"

module Packrat
  # Which requests and jobs ran the lines a pull request changed. Each process asks Packrat once while it boots
  # which lines of its version pull requests still being verified added (GET /v1/probes, with the ingest key),
  # puts a TracePoint on each method or block that holds one of those lines, and each time one of the lines runs in
  # a request or a job adds the pull request's number to that request's own span as `packrat.changed`. A template
  # has no method until it is first rendered, so its lines are probed when Action View compiles it. A file is named
  # by the hash of its path, so the list says nothing about the app's code.
  #
  # **A listed file is compiled outside Coverage.** Oneshot line coverage takes a line's event off its instruction
  # the first time the line runs, and the event of a probe on that line with it, so a probe in a counted file fires
  # once a process. So the gem asks for the list before Rails loads the app's code (`ask`, from the Railtie), and
  # `Uncounted` compiles each listed file itself, which leaves it out of Coverage's result: its probes fire on
  # every run, and the lines they see are reported in Coverage's place (`loaded_lines`, `ran_lines`). Counting in
  # `lines` mode instead keeps every event, and YJIT then compiles no counted line: ingest ran 70% slower.
  #
  # The probes are placed in the gem's after_initialize block, before Rails turns YJIT on (`:enable_yjit`). With
  # YJIT on, each TracePoint enabled makes YJIT throw its code away by walking the whole heap while holding the
  # GVL: 12 to 22 ms a probe, and pages then ran 2 to 4 times slower for the next 250 requests. Without YJIT it
  # costs microseconds. So no probe is placed again, and a version whose list is not ready at boot is not probed.
  module Probes
    ATTRIBUTE = "packrat.changed".freeze
    SCOPE = "packrat.probes".freeze
    DIRS = %w[app/ lib/ config/].freeze
    SOURCES = %w[.rb .erb].freeze
    COMPILED = "!compile_template.action_view".freeze
    # A span that never finishes would stay in `roots` forever.
    MAX_ROOTS = 10_000
    # Seconds the ask may take, at boot.
    TIMEOUT = 2
    # Seconds of placing at boot, which only an app that turns YJIT on outside Rails spends.
    BUDGET = 1.0
    # Templates are compiled after boot, with YJIT on, so each costs a walk of the heap.
    TEMPLATE_PROBES = 20
    LOCK = Mutex.new

    class << self
      attr_accessor :log_provider, :subscriber, :asked
      attr_writer :http, :uncounted

      # Each trace's first span in this process with the pull requests it has run, by trace id.
      def roots = @roots ||= Concurrent::Map.new
      # What is still wanted of a template not yet compiled: path => { line => pull request }.
      def templates = @templates ||= {}
      def placed = @placed ||= []
      # The methods already probed, so one is never probed twice.
      def probed = @probed ||= Set.new
      # The listed Ruby files, until the probes are placed: path => { line => pull request }.
      def uncounted = @uncounted ||= {}
      # What `Uncounted` compiled: path => its instruction sequence.
      def compiled = @compiled ||= {}
      # Each line a probe saw run for the first time, [ path, line ], until Coverage's next report takes it.
      def ran = @ran ||= Queue.new
      # What makes the request, so a test can answer it.
      def http = @http || Net::HTTP

      # Before Rails loads the app's code: from the Railtie's initializer, which runs before config/initializers,
      # and again before the eager load for an app whose initializer sets the key. Asks once.
      def ask(config: Packrat.config, root: Rails.root.to_s, identity: nil)
        return asked if asked || !config.probes? || !config.enabled?

        identity ||= [ config.service_name, config.environment, config.service_version ]
        started = clock
        self.asked = Asked.new(identity:)
        begin
          service, env, version = identity
          asked.files = Ask.new(url: config.url, key: config.key, service:, env:, version:).call.files
        rescue StandardError => error
          asked.failed = error
        end
        uncount(asked.files, root) if asked.files
        asked.ms = (clock - started) * 1000
        asked
      end

      def start(setup, config: Packrat.config, provider: OpenTelemetry.tracer_provider, root: Rails.root.to_s)
        return unless config.probes? && %i[configured appended].include?(setup.outcome) && provider.respond_to?(:add_span_processor)

        provider.add_span_processor(Roots.new)
        self.subscriber = ActiveSupport::Notifications.subscribe(COMPILED) { |event| compiled_template(event.payload[:identifier]) }
        yjit = yjit?
        started = clock
        # An app with its own OpenTelemetry may name itself otherwise than the gem guessed before it had decided.
        identity = [ setup.service, setup.environment, setup.version ]
        self.asked = nil unless asked&.identity == identity
        answer = ask(config:, root:, identity:)
        placement = place(answer.files, root:) if answer.files
        self.uncounted = {}
        log(placement:, ms: (answer.ms + (clock - started) * 1000).round(1), yjit:, failed: answer.failed)
        placement
      end

      def place(files, root:, budget: BUDGET)
        LOCK.synchronize do
          placement = Placement.new(files, root:, budget:, compiled:).call
          templates.merge!(placement.templates)
          placed.concat(placement.placed)
          placement
        end
      end

      # A template compiles a method for each set of locals it is rendered with, so its lines stay wanted.
      def compiled_template(path)
        lines = templates[path] or return
        LOCK.synchronize do
          placed.concat(Placement.template(path, lines, limit: TEMPLATE_PROBES - placed.count(&:template)))
        end
      rescue StandardError => error
        Packrat.failed("probes", error)
      end

      # Runs inside the app's own code, on a probed line, so nothing it does may raise there.
      def hit(pull, probe = nil, line = nil)
        if probe && !probe.seen[line]
          probe.seen[line] = true
          ran << [ probe.path, line ]
        end
        entry = roots[OpenTelemetry::Trace.current_span.context.trace_id] or return
        return if entry[1].include?(pull)

        entry[1] = (entry[1] + [ pull ]).sort
        entry[0].set_attribute(ATTRIBUTE, entry[1])
      rescue StandardError
        nil
      end

      # What loading ran of the files compiled outside Coverage: path => lines.
      def loaded_lines = compiled.transform_values { |iseq| Placement.loading(iseq) }

      # What the probes saw run for the first time since this was last read: path => lines.
      def ran_lines
        lines = Hash.new { |files, path| files[path] = [] }
        until ran.empty?
          path, line = ran.pop(true)
          lines[path] << line
        end
        lines
      rescue ThreadError
        lines
      end

      def yjit? = defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled? ? true : false

      private

      def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def uncount(files, root)
        self.uncounted = Placement.new(files, root:).paths.select { |path, _| path.end_with?(".rb") }
        hook = RubyVM::InstructionSequence.singleton_class
        hook.prepend(Uncounted) unless uncounted.empty? || hook.include?(Uncounted)
      end

      # One line for each process: what it placed, what the budget left out, how many lines are in a file Coverage
      # counts (`probes.once`: seen the first time they run and never again) and how long the ask and the placing took.
      def log(placement:, ms:, yjit:, failed:)
        source = log_provider || (OpenTelemetry.logger_provider if OpenTelemetry.respond_to?(:logger_provider))
        logger = source&.logger(name: SCOPE) or return

        outcome = if failed then "failed" elsif placement.nil? then "not_ready" elsif placement.skipped.positive? then "budget" else "placed" end
        logger.on_emit(body: "probes", severity_text: "INFO", timestamp: Time.now, attributes: {
          "probes.outcome" => outcome, "probes.ms" => ms, "probes.methods" => placement&.placed&.size || 0,
          "probes.lines" => placement&.lines || 0, "probes.skipped" => placement&.skipped || 0,
          "probes.once" => placement&.once || 0,
          "probes.error" => failed&.class&.name, "yjit.enabled" => yjit, "process.pid" => Process.pid
        }.compact)
      end
    end

    # Remembers each trace's first span in this process, which is the request's or the job's own: a probed line runs
    # inside whichever span is current, a template's or a query's, and the pull request is said on the request.
    class Roots
      SUCCESS = OpenTelemetry::SDK::Trace::Export::SUCCESS

      def on_start(span, parent_context)
        parent = OpenTelemetry::Trace.current_span(parent_context).context
        return if parent.valid? && !parent.remote?

        Probes.roots.clear if Probes.roots.size > MAX_ROOTS
        Probes.roots[span.context.trace_id] = [ span, [] ]
      end

      def on_finish(span)
        entry = Probes.roots[span.context.trace_id]
        return unless entry && entry[0].equal?(span)

        Probes.roots.delete(span.context.trace_id)
      end

      def force_flush(timeout: nil) = SUCCESS
      def shutdown(timeout: nil) = SUCCESS
    end

    Asked = Struct.new(:identity, :files, :failed, :ms, keyword_init: true)

    # Ruby asks `load_iseq` for each file it is about to load, and counts no file compiled here: only one it
    # compiles itself gets a place in Coverage's result. Prepended in front of Bootsnap's hook, which is asked for
    # every other file as before.
    module Uncounted
      def load_iseq(path)
        return (super if defined?(super)) unless Packrat::Probes.uncounted.key?(path)

        begin
          # Ruby 3.4 and later count a file compiled here unless told not to; 3.3 never counted one.
          Packrat::Probes.compiled[path] = RubyVM::InstructionSequence.compile_file(path, coverage_enabled: false)
        rescue ScriptError, StandardError
          # Ruby compiles the file itself and raises what is wrong with it.
          nil
        end
      end
    end

    # One GET /v1/probes. `files` is nil while Packrat has no list for the version yet.
    class Ask
      attr_reader :files

      def initialize(url:, key:, service:, env:, version:)
        @uri = URI("#{url}/v1/probes?#{URI.encode_www_form(service:, env:, version:)}")
        @key = key
      end

      def call
        response = OpenTelemetry::Common::Utilities.untraced do
          Probes.http.start(@uri.host, @uri.port, use_ssl: @uri.scheme == "https", open_timeout: TIMEOUT, read_timeout: TIMEOUT) do |http|
            http.get(@uri.request_uri, "Authorization" => "Bearer #{@key}")
          end
        end
        @files = JSON.parse(response.body)["files"] if response.code == "200"
        self
      end
    end

    # Puts a probe on each method and block of the app that holds a listed line, the newest pull requests' first,
    # until the budget is spent. A file `Uncounted` compiled is read from its instruction sequence, which holds the
    # blocks a class body keeps (a scope, a callback) beside its methods; any other from the methods Ruby has loaded.
    class Placement
      CLASS_BODY = [ "<class:", "<module:", "singleton class" ].freeze

      attr_reader :placed, :templates, :skipped

      def initialize(files, root:, budget: BUDGET, compiled: {})
        @files = files
        @root = "#{root}/"
        @budget = budget
        @compiled = compiled
        @placed = []
        @templates = {}
        @skipped = 0
      end

      def call
        wanted = paths
        @templates = wanted.select { |path, _| path.end_with?(".erb") }
        ruby = wanted.reject { |path, _| @templates.key?(path) }
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        targets(ruby).each do |target, lines, path, counted|
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > @budget
            @skipped += lines.size
          else
            @placed.concat(self.class.probe(target, lines, path:, counted:))
          end
        end
        self
      end

      def lines = placed.sum { |probe| probe.lines.size }

      # The lines in files Coverage counts, where oneshot coverage takes the probe's event with its own.
      def once = placed.select(&:counted).sum { |probe| probe.lines.size }

      # path => { line => pull request }, for the listed files this app has. Never this gem's own files, which are
      # outside the app's root.
      def paths
        Dir.glob(DIRS.map { |dir| "#{@root}#{dir}**/*{#{SOURCES.join(',')}}" }).filter_map do |path|
          lines = @files[Digest::SHA256.hexdigest(path.delete_prefix(@root))] or next
          [ path, lines.to_h ]
        end.to_h
      end

      # A template's compiled methods, once it has any, up to `limit` of them.
      def self.template(path, lines, limit: TEMPLATE_PROBES)
        methods = ActionView::Base.descendants.flat_map do |view|
          view.instance_methods(false).filter_map { |name| view.instance_method(name) }.select { |method| method.source_location&.first == path }
        end
        methods.each_with_object([]) do |method, probes|
          break probes if probes.size >= limit

          probes.concat(probe(method, lines, path:, template: true))
        end
      end

      # A TracePoint for each listed line, on that line alone (`target_line`), so the rest of the method runs as
      # compiled: with one for the whole method, a method with a loop in it ran 2.6 times slower. A template gets
      # one for its whole method, which counts only the listed lines, because it is placed with YJIT on, where
      # each enable is what costs. `path` is the file as the app loaded it, which is what Coverage's report knows
      # it by; an instruction sequence gives the real path, past any symlink.
      def self.probe(target, lines, path:, template: false, counted: false)
        iseq = target.is_a?(RubyVM::InstructionSequence) ? target : RubyVM::InstructionSequence.of(target)
        return [] unless iseq

        mine = lines.slice(*lines_of(iseq))
        return [] if mine.empty? || !Probes.probed.add?([ iseq.absolute_path || iseq.path, iseq.first_lineno, iseq.label ])

        probe = Probe.new([], target, mine, template, path, counted, {})
        if template
          probe.traces << [ TracePoint.new(:line) { |point| (pull = mine[point.lineno]) && Probes.hit(pull, probe, point.lineno) }, nil ]
        else
          mine.each { |line, pull| probe.traces << [ TracePoint.new(:line) { Probes.hit(pull, probe, line) }, line ] }
        end
        probe.enable.traces.any? ? [ probe ] : []
      end

      def self.lines_of(iseq)
        lines = iseq.trace_points.filter_map { |line, event| line if event == :line }
        iseq.each_child { |child| lines.concat(lines_of(child)) }
        lines.uniq
      end

      def self.class_body?(iseq) = iseq.label.start_with?(*CLASS_BODY)

      # The lines of a file that loading it runs: its own and those of its class and module bodies.
      def self.loading(iseq, lines = [])
        lines.concat(iseq.trace_points.filter_map { |line, event| line if event == :line })
        iseq.each_child { |child| loading(child, lines) if class_body?(child) }
        lines.uniq.sort
      end

      # Each method and block a file's class bodies hold, outermost first.
      def self.bodies(iseq, found = [])
        iseq.each_child { |child| class_body?(child) ? bodies(child, found) : found << child }
        found
      end

      private

      # [ what to probe, its listed lines, its file, whether Coverage counts the file ], the newest pull request's
      # first.
      def targets(ruby)
        mine, loaded = ruby.partition { |path, _| @compiled.key?(path) }.map(&:to_h)
        counted = ::Coverage.running?
        counts = counted ? ::Coverage.peek_result : {}
        uncounted = mine.flat_map { |path, lines| self.class.bodies(@compiled[path]).map { |iseq| [ iseq, lines, path, counts.key?(path) ] } }
        (uncounted + held(loaded).map { |method, lines, path| [ method, lines, path, counted ] }).filter_map do |target, lines, path, once|
          iseq = target.is_a?(RubyVM::InstructionSequence) ? target : RubyVM::InstructionSequence.of(target)
          held = lines.slice(*self.class.lines_of(iseq)) if iseq
          [ target, held, path, once ] if held&.any?
        end.sort_by { |_, lines, *| -lines.values.max }
      end

      # Each loaded method of the listed files, with the file's lines and its path.
      def held(ruby)
        return [] if ruby.empty?

        methods.filter_map { |method| (lines = ruby[path = method.source_location.first]) && [ method, lines, path ] }
      end

      # Every method of the app's own classes and modules.
      def methods
        ObjectSpace.each_object(Module).flat_map do |mod|
          next [] unless (name = Module.instance_method(:name).bind_call(mod)) && Object.const_source_location(name)&.first.to_s.start_with?(@root)

          [ mod, mod.singleton_class ].flat_map do |owner|
            (owner.instance_methods(false) + owner.private_instance_methods(false)).filter_map do |method_name|
              method = owner.instance_method(method_name)
              method if method.source_location&.first.to_s.start_with?(@root)
            end
          end
        rescue StandardError, NotImplementedError
          []
        end
      end
    end

    # The TracePoints on one method or block, each with the line it is for (nil for the whole of it), and the
    # lines seen to run.
    Probe = Struct.new(:traces, :target, :lines, :template, :path, :counted, :seen) do
      # A line Ruby can place no event on is left out.
      def enable
        traces.select! do |trace, line|
          line ? trace.enable(target:, target_line: line) : trace.enable(target:)
          true
        rescue ArgumentError
          lines.delete(line)
          false
        end
        self
      end

      def disable
        traces.each { |trace, _| trace.disable }
        self
      end
    end
  end
end
