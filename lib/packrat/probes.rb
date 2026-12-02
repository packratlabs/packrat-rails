require "concurrent/map"
require "concurrent/set"
require "coverage"
require "digest"
require "json"
require "net/http"
require "set"

module Packrat
  # Which requests and jobs ran the lines a pull request changed. Each process asks Packrat once while it boots
  # which lines of its version pull requests still being verified added (GET /v1/probes, with the ingest key),
  # puts a TracePoint on each method that holds one of those lines, and the first time one of the lines runs in a
  # request or a job adds the pull request's number to that request's own span as `packrat.changed`. A template has
  # no method until it is first rendered, so its lines are probed when Action View compiles it. A file is named by
  # the hash of its path, so the list says nothing about the app's code.
  #
  # The probes are placed in the gem's after_initialize block, before Rails turns YJIT on (`:enable_yjit`). With
  # YJIT on, each TracePoint enabled makes YJIT throw its code away by walking the whole heap while holding the
  # GVL: 12 to 22 ms a probe, which stopped a web process for 15 s with 700 probes. Without YJIT it costs
  # microseconds. A version whose list is not ready at boot is not probed at all.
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
      attr_accessor :log_provider, :subscriber
      attr_writer :http

      # Each trace's first span in this process with the pull requests it has run, by trace id.
      def roots = @roots ||= Concurrent::Map.new
      # What is still wanted of a template not yet compiled: path => { line => pull request }.
      def templates = @templates ||= {}
      def placed = @placed ||= []
      # The methods already probed, so one is never probed twice.
      def probed = @probed ||= Set.new
      # Probes whose line ran for the first time, to be placed again once the request or job ends.
      def unarmed = @unarmed ||= Concurrent::Set.new
      # What makes the request, so a test can answer it.
      def http = @http || Net::HTTP

      def start(setup, config: Packrat.config, provider: OpenTelemetry.tracer_provider, root: Rails.root.to_s)
        return unless config.probes? && %i[configured appended].include?(setup.outcome) && provider.respond_to?(:add_span_processor)

        provider.add_span_processor(Roots.new)
        ask = Ask.new(url: config.url, key: config.key, service: setup.service, env: setup.environment, version: setup.version)
        self.subscriber = ActiveSupport::Notifications.subscribe(COMPILED) { |event| compiled(event.payload[:identifier]) }
        yjit = yjit?
        started = clock
        files = begin
          ask.call.files
        rescue StandardError => error
          failed = error
          nil
        end
        placement = place(files, root:) if files
        log(placement:, ms: ((clock - started) * 1000).round(1), yjit:, failed:)
        placement
      end

      def place(files, root:, budget: BUDGET)
        LOCK.synchronize do
          placement = Placement.new(files, root:, budget:).call
          templates.merge!(placement.templates)
          placed.concat(placement.placed)
          placement
        end
      end

      # A template compiles a method for each set of locals it is rendered with, so its lines stay wanted.
      def compiled(path)
        lines = templates[path] or return
        LOCK.synchronize do
          placed.concat(Placement.template(path, lines, limit: TEMPLATE_PROBES - placed.count(&:template)))
        end
      rescue StandardError => error
        Packrat.failed("probes", error)
      end

      # Runs inside the app's own code, on a probed line, so nothing it does may raise there.
      def hit(pull, probe = nil, line = nil)
        unarmed << probe if probe&.first_run?(line) && ::Coverage.running? && !yjit?
        entry = roots[OpenTelemetry::Trace.current_span.context.trace_id] or return
        return if entry[1].include?(pull)

        entry[1] = (entry[1] + [ pull ]).sort
        entry[0].set_attribute(ATTRIBUTE, entry[1])
      rescue StandardError
        nil
      end

      # Oneshot line coverage takes a line's event off its instruction the first time the line runs, and with it the
      # probe's, so a probe is placed again after each of its lines first runs. It cannot be from inside the probe,
      # because coverage takes the event after the probe has run. With YJIT on, placing one stops the process for
      # 12 to 22 ms, so there a line is seen only the first time it runs.
      def rearm
        unarmed.each { |probe| probe.enable(again: true) if unarmed.delete?(probe) }
      rescue StandardError
        nil
      end

      def yjit? = defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled? ? true : false

      private

      def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # One line for each process: what it placed, what the budget left out and how long the ask and the placing took.
      def log(placement:, ms:, yjit:, failed:)
        source = log_provider || (OpenTelemetry.logger_provider if OpenTelemetry.respond_to?(:logger_provider))
        logger = source&.logger(name: SCOPE) or return

        outcome = if failed then "failed" elsif placement.nil? then "not_ready" elsif placement.skipped.positive? then "budget" else "placed" end
        logger.on_emit(body: "probes", severity_text: "INFO", timestamp: Time.now, attributes: {
          "probes.outcome" => outcome, "probes.ms" => ms, "probes.methods" => placement&.placed&.size || 0,
          "probes.lines" => placement&.lines || 0, "probes.skipped" => placement&.skipped || 0,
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
        Probes.rearm
      end

      def force_flush(timeout: nil) = SUCCESS
      def shutdown(timeout: nil) = SUCCESS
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

    # Puts a probe on each loaded method of the app that holds a listed line, the newest pull requests' first, until
    # the budget is spent.
    class Placement
      attr_reader :placed, :templates, :skipped

      def initialize(files, root:, budget: BUDGET)
        @files = files
        @root = "#{root}/"
        @budget = budget
        @placed = []
        @templates = {}
        @skipped = 0
      end

      def call
        wanted = paths
        @templates = wanted.select { |path, _| path.end_with?(".erb") }
        ruby = wanted.reject { |path, _| @templates.key?(path) }
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        held(ruby).each do |method, lines|
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > @budget
            @skipped += lines.size
          else
            @placed.concat(self.class.probe(method, lines))
          end
        end
        self
      end

      def lines = placed.sum { |probe| probe.lines.size }

      # A template's compiled methods, once it has any, up to `limit` of them.
      def self.template(path, lines, limit: TEMPLATE_PROBES)
        methods = ActionView::Base.descendants.flat_map do |view|
          view.instance_methods(false).filter_map { |name| view.instance_method(name) }.select { |method| method.source_location&.first == path }
        end
        methods.each_with_object([]) do |method, probes|
          break probes if probes.size >= limit

          probes.concat(probe(method, lines, template: true))
        end
      end

      # One TracePoint for the whole method, which runs on every line of it and counts only the listed ones: each
      # enable is what costs, not each line.
      def self.probe(method, lines, template: false)
        iseq = RubyVM::InstructionSequence.of(method) or return []
        mine = lines.slice(*lines_of(iseq))
        return [] if mine.empty? || !Probes.probed.add?([ method.owner, method.name ])

        probe = Probe.new(nil, method, mine, template, Concurrent::Set.new)
        probe.trace = TracePoint.new(:line) { |point| (pull = mine[point.lineno]) && Probes.hit(pull, probe, point.lineno) }
        [ probe.enable ]
      rescue ArgumentError
        []
      end

      def self.lines_of(iseq)
        lines = iseq.trace_points.filter_map { |line, event| line if event == :line }
        iseq.each_child { |child| lines.concat(lines_of(child)) }
        lines.uniq
      end

      private

      # Each method holding a listed line, with those of its lines, the one with the newest pull request first.
      def held(ruby)
        return [] if ruby.empty?

        methods.filter_map do |method|
          lines = ruby[method.source_location.first] or next
          iseq = RubyVM::InstructionSequence.of(method) or next
          mine = lines.slice(*self.class.lines_of(iseq))
          [ method, mine ] if mine.any?
        end.sort_by { |_, lines| -lines.values.max }
      end

      # path => { line => pull request }, for the listed files this app has. Never this gem's own files, which are
      # outside the app's root.
      def paths
        Dir.glob(DIRS.map { |dir| "#{@root}#{dir}**/*{#{SOURCES.join(',')}}" }).filter_map do |path|
          lines = @files[Digest::SHA256.hexdigest(path.delete_prefix(@root))] or next
          [ path, lines.to_h ]
        end.to_h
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

    # A TracePoint on one method. Enabled again without its target, a TracePoint traces every line in the process.
    Probe = Struct.new(:trace, :method, :lines, :template, :ran) do
      def enable(again: false)
        trace.disable if again
        trace.enable(target: method) unless trace.enabled?
        self
      end

      def first_run?(line) = ran.add?(line) ? true : false

      def disable
        trace.disable
        self
      end
    end
  end
end
