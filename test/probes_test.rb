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
    [ Packrat::Probes.placed, Packrat::Probes.probed, Packrat::Probes.templates, Packrat::Probes.roots, Packrat::Probes.compiled, Packrat::Probes.ran ].each(&:clear)
    Packrat::Probes.asked = nil
    Packrat::Probes.uncounted = {}
    Object.send(:remove_const, :ProbeTarget)
    Object.send(:remove_const, :ProbeShop) if defined?(ProbeShop)
    Object.send(:remove_const, :CaptureTarget) if defined?(CaptureTarget)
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

  SHOP = <<~RUBY.freeze
    module ProbeShop
      RATE = 2

      def self.price(item)
        item * RATE
      end

      DOUBLE = ->(item) do
        item * 2
      end
    end
  RUBY

  # As the boot does it: the list arrives, then the file loads, then the probes are placed.
  def boot_with(list)
    File.write("#{@root}/app/lib/probe_shop.rb", SHOP)
    answering([ "200", JSON.generate(files: list) ])
    Packrat::Probes.ask(config: config({ "SOURCE_VERSION" => "v1" }), root: @root)
    load "#{@root}/app/lib/probe_shop.rb"
    start(env: { "SOURCE_VERSION" => "v1" })
  end

  def test_a_listed_file_is_compiled_outside_coverage_and_its_lines_tag_every_run
    started = !::Coverage.running?
    ::Coverage.start(oneshot_lines: true) if started
    placement = boot_with({ hashed("app/lib/probe_shop.rb") => [ [ 5, 610 ], [ 9, 611 ] ], hashed("app/lib/probe_target.rb") => [ [ 5, 601 ] ] })

    3.times { |n| @tracer.in_span("GET /shop #{n}") { ProbeShop.price(2) + ProbeShop::DOUBLE.call(2) } }
    2.times { |n| @tracer.in_span("GET /cart #{n}") { ProbeTarget.price(2) } }

    assert_equal [ [ 610, 611 ] ] * 3, 3.times.map { |n| changed("GET /shop #{n}") }, "a method's line and a class body's block, on every run"
    refute_includes ::Coverage.peek_result.keys, "#{@root}/app/lib/probe_shop.rb"
    assert_equal({ "#{@root}/app/lib/probe_shop.rb" => [ 1, 2, 4, 8 ] }, Packrat::Probes.loaded_lines, "what loading the file ran")
    assert_equal({ "#{@root}/app/lib/probe_shop.rb" => [ 5, 9 ], "#{@root}/app/lib/probe_target.rb" => [ 5 ] }, Packrat::Probes.ran_lines, "by the path the app loaded, not the real one")
    assert_empty Packrat::Probes.ran_lines, "each line once"
    assert_equal 1, placement.once, "probe_target.rb loaded before the list arrived, so Coverage counts it"
    assert_equal 1, records.last[:attributes]["probes.once"]
    assert_empty Packrat::Probes.uncounted, "a file loaded after boot is Ruby's to compile"
  ensure
    ::Coverage.result(stop: true, clear: true) if started
  end

  def test_asks_again_when_the_app_names_itself_otherwise_than_the_gem_guessed
    boot_with({ hashed("app/lib/probe_shop.rb") => [ [ 5, 610 ] ] })
    assert_equal 0, records.last[:attributes]["probes.once"]

    Packrat::Probes.placed.each(&:disable)
    Packrat::Probes.probed.clear
    answering([ "200", JSON.generate(files: { hashed("app/lib/probe_target.rb") => [ [ 5, 601 ] ] }) ])
    Packrat::Probes.start(SETUP.new(:appended, "storefront", "production", "v1"), config: config, provider: @provider, root: @root)

    assert_equal [ "storefront", "production", "v1" ], Packrat::Probes.asked.identity
    assert_equal 1, records.last[:attributes]["probes.methods"]
  end

  def test_a_listed_file_that_does_not_compile_is_left_for_ruby_to_raise
    File.write("#{@root}/app/lib/probe_shop.rb", "def (\n")
    answering([ "200", JSON.generate(files: { hashed("app/lib/probe_shop.rb") => [ [ 1, 610 ] ] }) ])
    Packrat::Probes.ask(config: config, root: @root)

    assert_raises(SyntaxError) { load "#{@root}/app/lib/probe_shop.rb" }
    assert_empty Packrat::Probes.compiled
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
    Packrat::Probes.subscriber = ActiveSupport::Notifications.subscribe(Packrat::Probes::COMPILED) { |event| Packrat::Probes.compiled_template(event.payload[:identifier]) }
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
    assert_nil start, "asked once: a list not ready at boot is not asked for again"
    Packrat::Probes.asked = nil
    start(env: { "SOURCE_VERSION" => "v1" })
    @tracer.in_span("GET /on") { ProbeTarget.price(2) }

    assert_equal [ 601 ], changed("GET /on")
    assert_equal "packrat.probes", Packrat::Probes.log_provider.name
    assert_equal %w[not_ready not_ready placed], records.map { _1[:attributes]["probes.outcome"] }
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

  CAPTURED = <<~RUBY.freeze
    class CaptureTarget
      Sale = Struct.new(:size)

      def initialize = @sold = 3

      def total(items, api_key = "packrat_secret")
        doubled = items.map { |each| each * 2 }
        sale = Sale.new(:never_called)
        label = "two words"
        doubled.sum
      end
    end
  RUBY

  def capturing(*captures, lines: [ [ 7, 700 ], [ 10, 700 ] ])
    File.write("#{@root}/app/lib/capture_target.rb", CAPTURED)
    load "#{@root}/app/lib/capture_target.rb"
    name = hashed("app/lib/capture_target.rb")
    Packrat::Probes.place({ name => lines }, root: @root, captures: { name => captures })
  end

  def captured(name) = @exporter.finished_spans.find { |span| span.name == name }.attributes.select { |key, _| key.start_with?("packrat.capture.") }

  def test_a_capture_reads_a_variable_of_the_changed_method_onto_the_requests_span
    placement = capturing([ 7, "doubled", "doubled.size" ], [ 7, "sold", "@sold" ], [ 10, "answer", "return" ], [ 7, "label", "label" ],
                          [ 7, "any", "doubled.present?" ], [ 7, "missing", "label.nil?" ], [ 7, "kind", "doubled.class" ])

    assert_equal 7, placement.captures
    @tracer.in_span("GET /cart") { @tracer.in_span("render") { CaptureTarget.new.total([ 1, 2 ]) } }

    assert_equal({ "packrat.capture.doubled" => 2, "packrat.capture.sold" => 3, "packrat.capture.answer" => 6, "packrat.capture.label" => "two words",
                   "packrat.capture.any" => true, "packrat.capture.missing" => false, "packrat.capture.kind" => "Array" }, captured("GET /cart"))
    assert_equal [ 700 ], changed("GET /cart")
  end

  def test_a_trace_keeps_the_first_value_of_a_capture
    capturing([ 7, "doubled", "doubled.size" ])

    @tracer.in_span("job") do
      CaptureTarget.new.total([ 1 ])
      CaptureTarget.new.total([ 1, 2, 3 ])
    end

    assert_equal({ "packrat.capture.doubled" => 1 }, captured("job"))
  end

  def test_a_capture_calls_nothing_of_the_apps_own_objects
    capturing([ 7, "sale", "sale" ], [ 7, "sale_size", "sale.size" ], [ 7, "sale_any", "sale.present?" ], [ 7, "sale_kind", "sale.class" ])

    @tracer.in_span("GET /cart") { CaptureTarget.new.total([ 1 ]) }

    assert_equal({ "packrat.capture.sale" => "#<CaptureTarget::Sale>", "packrat.capture.sale_any" => true, "packrat.capture.sale_kind" => "CaptureTarget::Sale" },
                 captured("GET /cart"))
  end

  def test_a_capture_the_gem_does_not_read_is_left_out
    placement = capturing([ 7, "key", "api_key" ], [ 7, "mapped", "doubled.map" ], [ 7, "code", "system('id')" ], [ 7, "Bad Name", "doubled" ],
                          [ 7, "chain", "doubled.size.class" ], [ 7, "gone", "nowhere" ], [ 99, "elsewhere", "doubled" ])

    assert_equal 1, placement.captures, "only the variable that is not there parses, and it reads as nothing"
    @tracer.in_span("GET /cart") { CaptureTarget.new.total([ 1 ]) }

    assert_empty captured("GET /cart")
  end

  def test_captures_are_placed_only_for_an_app_that_asks_for_them
    File.write("#{@root}/app/lib/capture_target.rb", CAPTURED)
    load "#{@root}/app/lib/capture_target.rb"
    name = hashed("app/lib/capture_target.rb")
    body = JSON.generate("files" => { name => [ [ 7, 700 ] ] }, "captures" => { name => [ [ 7, "doubled", "doubled.size" ] ] })

    answering([ "200", body ])
    assert_equal 0, start.captures
    assert_equal 0, records.last[:attributes]["probes.captures"]

    Packrat::Probes.placed.each(&:disable)
    Packrat::Probes.placed.clear
    Packrat::Probes.probed.clear
    Packrat::Probes.asked = nil
    answering([ "200", body ])
    assert_equal 1, start(env: { "PACKRAT_CAPTURES" => "true" }).captures
    assert_equal 1, records.last[:attributes]["probes.captures"]
  end
end
