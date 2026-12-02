require "test_helper"
require "action_view"
require "fileutils"
require "tmpdir"

class ProbesTest < PackratTest
  class Logs
    attr_reader :records, :name

    def initialize = @records = []
    def on_emit(**record) = @records << record

    def logger(name:)
      @name = name
      self
    end
  end

  SOURCE = <<~RUBY.freeze
    module ProbeTarget
      def self.price(item)
        return 0 if item.nil?

        [ item ].map { |each| each * 2 }.sum
      end

      def self.other = 1
    end
  RUBY
  SETUP = Struct.new(:outcome, :service, :environment, :version)

  def setup
    super
    @root = Dir.mktmpdir
    FileUtils.mkdir_p("#{@root}/app/lib")
    File.write("#{@root}/app/lib/probe_target.rb", SOURCE)
    load "#{@root}/app/lib/probe_target.rb"
    @exporter = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
    @provider = OpenTelemetry::SDK::Trace::TracerProvider.new
    @provider.add_span_processor(Packrat::Probes::Roots.new)
    @provider.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(@exporter))
    @tracer = @provider.tracer("test")
    Packrat::Probes.log_provider = Logs.new
  end

  def teardown
    Packrat::Probes.placed.each(&:disable)
    [ Packrat::Probes.placed, Packrat::Probes.probed, Packrat::Probes.templates, Packrat::Probes.roots ].each(&:clear)
    Object.send(:remove_const, :ProbeTarget)
    Packrat::Probes.http = nil
    Packrat::Probes.log_provider = nil
    ActiveSupport::Notifications.unsubscribe(Packrat::Probes.subscriber) if Packrat::Probes.subscriber
    FileUtils.remove_entry(@root)
    super
  end

  def hashed(path) = Digest::SHA256.hexdigest(path)
  def place(lines, budget: Packrat::Probes::BUDGET) = Packrat::Probes.place({ hashed("app/lib/probe_target.rb") => lines, "unknown" => [ [ 1, 9 ] ] }, root: @root, budget:)
  def changed(name) = @exporter.finished_spans.find { |span| span.name == name }.attributes[Packrat::Probes::ATTRIBUTE]
  def records = Packrat::Probes.log_provider.records

  def answering(*answers)
    connection = Object.new
    connection.define_singleton_method(:get) { |*| Struct.new(:code, :body).new(*answers.shift) }
    Packrat::Probes.http = Object.new.tap { |http| http.define_singleton_method(:start) { |*, **, &block| block.call(connection) } }
  end

  def start(outcome: :configured, env: {})
    Packrat::Probes.start(SETUP.new(outcome, "shop", "production", "v1"), config: config(env), provider: @provider, root: @root)
  end

  def test_probes_each_method_that_holds_a_listed_line_once
    placement = place([ [ 1, 600 ], [ 3, 600 ], [ 5, 601 ], [ 40, 600 ] ])

    assert_equal 1, placement.placed.size, "lines 3 and 5 share a method; line 1 is the module's own and line 40 is nobody's"
    assert_equal({ 3 => 600, 5 => 601 }, placement.placed.first.lines)
    assert_empty place([ [ 3, 600 ] ]).placed, "a method is probed once"
  end

  def test_a_request_that_runs_a_probed_line_carries_the_pull_request_on_its_own_span_once
    place([ [ 3, 600 ], [ 5, 601 ] ])

    @tracer.in_span("GET /cart") { @tracer.in_span("render") { 3.times { ProbeTarget.price(2) } } }
    @tracer.in_span("GET /empty") { ProbeTarget.price(nil) }
    @tracer.in_span("GET /other") { ProbeTarget.other }

    assert_equal [ 600, 601 ], changed("GET /cart")
    assert_nil changed("render")
    assert_equal [ 600 ], changed("GET /empty")
    assert_nil changed("GET /other")
    assert_equal 0, Packrat::Probes.roots.size
  end

  def test_a_probed_line_tags_every_request_while_oneshot_coverage_runs
    started = !::Coverage.running?
    ::Coverage.start(oneshot_lines: true) if started
    load "#{@root}/app/lib/probe_target.rb"
    place([ [ 5, 601 ] ])

    3.times { |n| @tracer.in_span("GET /cart #{n}") { ProbeTarget.price(2) } }

    assert_equal [ [ 601 ] ] * 3, 3.times.map { |n| changed("GET /cart #{n}") }
  ensure
    ::Coverage.result(stop: true, clear: true) if started
  end

  def test_places_nothing_once_the_budget_is_spent
    placement = place([ [ 3, 600 ], [ 5, 601 ] ], budget: -1)

    assert_empty placement.placed
    assert_equal 2, placement.skipped
  end

  def test_a_template_is_probed_when_it_compiles_up_to_the_limit
    FileUtils.mkdir_p("#{@root}/app/views/probe")
    File.write("#{@root}/app/views/probe/show.html.erb", "<p>\n<%= 1 + 1 %>\n</p>\n")
    Packrat::Probes.place({ hashed("app/views/probe/show.html.erb") => [ [ 2, 602 ] ] }, root: @root)
    Packrat::Probes.subscriber = ActiveSupport::Notifications.subscribe(Packrat::Probes::COMPILED) { |event| Packrat::Probes.compiled(event.payload[:identifier]) }
    view = ->(**locals) { ActionView::Base.with_empty_template_cache.with_view_paths([ "#{@root}/app/views" ]).render(template: "probe/show", locals:) }

    @tracer.in_span("GET /probe") { view.call }
    assert_equal [ 602 ], changed("GET /probe")

    assert_equal 1, Packrat::Probes.placed.count(&:template)

    view.call(other: 1)
    path = "#{@root}/app/views/probe/show.html.erb"
    assert_empty Packrat::Probes::Placement.template(path, { 2 => 602 }, limit: 0), "nothing past the limit"
  end

  def test_at_boot_asks_once_places_what_the_list_holds_and_logs_it
    answering([ "202", "" ], [ "200", JSON.generate(files: { hashed("app/lib/probe_target.rb") => [ [ 5, 601 ] ] }) ])

    assert_nil start
    start
    @tracer.in_span("GET /on") { ProbeTarget.price(2) }

    assert_equal [ 601 ], changed("GET /on")
    assert_equal "packrat.probes", Packrat::Probes.log_provider.name
    assert_equal %w[not_ready placed], records.map { _1[:attributes]["probes.outcome"] }
    assert_equal({ "probes.methods" => 1, "probes.lines" => 1, "probes.skipped" => 0, "yjit.enabled" => Packrat::Probes.yjit? },
                 records.last[:attributes].slice("probes.methods", "probes.lines", "probes.skipped", "yjit.enabled"))
  end

  def test_a_failed_ask_places_nothing_and_says_why
    Packrat::Probes.http = Object.new.tap { |http| http.define_singleton_method(:start) { |*, **| raise Net::OpenTimeout } }

    assert_nil start
    assert_equal({ "probes.outcome" => "failed", "probes.error" => "Net::OpenTimeout" }, records.first[:attributes].slice("probes.outcome", "probes.error"))
  end

  def test_asks_nothing_when_turned_off_outside_production_or_when_the_gem_sends_nothing
    Packrat::Probes.http = Object.new.tap { |http| http.define_singleton_method(:start) { |*, **| flunk "asked" } }

    start(env: { "PACKRAT_PROBES" => "false" })
    start(outcome: :off)
    Packrat::Probes.start(SETUP.new(:configured, "shop", "development", "v1"), config: config(rails_env: "development"), provider: @provider, root: @root)

    assert_empty records
  end

  def test_asks_with_the_ingest_key_for_its_service_env_and_version
    asked = []
    connection = Object.new
    connection.define_singleton_method(:get) { |path, headers| asked << [ path, headers ]; Struct.new(:code, :body).new("202", "") }
    Packrat::Probes.http = Object.new.tap { |http| http.define_singleton_method(:start) { |*, **, &block| block.call(connection) } }

    Packrat::Probes::Ask.new(url: "https://ingest.example", key: "packrat_ingest", service: "shop", env: "production", version: "v1").call

    assert_equal [ [ "/v1/probes?service=shop&env=production&version=v1", { "Authorization" => "Bearer packrat_ingest" } ] ], asked
  end
end
