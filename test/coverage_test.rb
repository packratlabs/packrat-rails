require "test_helper"

class CoverageTest < PackratTest
  class Provider
    attr_reader :records, :name

    def initialize = @records = []
    def on_emit(**record) = @records << record

    def logger(name:)
      @name = name
      self
    end
  end

  def setup
    super
    Packrat::Coverage.provider = Provider.new
  end

  def teardown
    Packrat::Coverage.provider = nil
    Packrat::Coverage.instance_variable_set(:@ours, nil)
    super
  end

  def report(result, phase: "runtime")
    Packrat::Coverage::Report.new(phase:, root: "/workspace", result: -> { result }).call
  end

  def lines = Packrat::Coverage.provider.records.map { [ _1[:attributes]["coverage.file"], _1[:attributes]["coverage.lines"] ] }

  def test_sends_one_line_a_file_of_the_app_with_the_lines_that_ran
    report({ "/workspace/app/lib/duck.rb" => { oneshot_lines: [ 12, 3, 7, 3 ] }, "/workspace/app/views/home/index.html.erb" => { oneshot_lines: [ 1 ] } })

    assert_equal "packrat.coverage", Packrat::Coverage.provider.name
    assert_equal [ [ "app/lib/duck.rb", "3,7,12" ], [ "app/views/home/index.html.erb", "1" ] ], lines
    assert_equal [ "runtime" ], Packrat::Coverage.provider.records.map { _1[:attributes]["coverage.phase"] }.uniq
    refute_nil Packrat::Coverage.provider.records.first[:timestamp]
  end

  def test_leaves_out_gems_tests_config_read_through_erb_and_files_where_nothing_new_ran
    report({
      "/usr/lib/ruby/gems/rack.rb" => { oneshot_lines: [ 1 ] }, "/workspace/vendor/bundle/x.rb" => { oneshot_lines: [ 1 ] },
      "/workspace/test/x_test.rb" => { oneshot_lines: [ 1 ] }, "/workspace/config/database.yml" => { oneshot_lines: [ 1 ] },
      "/workspace/app/models/org.rb" => { oneshot_lines: [] }, "/workspace/app/models/archive.rb" => { oneshot_lines: [ 4 ] }
    })

    assert_equal [ [ "app/models/archive.rb", "4" ] ], lines
  end

  def test_adds_the_lines_the_probes_saw_in_files_coverage_does_not_count
    probed = -> { { "/workspace/app/models/cart.rb" => [ 9, 4 ], "/workspace/app/lib/duck.rb" => [ 3, 20 ], "/elsewhere/x.rb" => [ 1 ] } }
    Packrat::Coverage::Report.new(phase: "runtime", root: "/workspace", result: -> { { "/workspace/app/lib/duck.rb" => { oneshot_lines: [ 12, 3 ] } } }, probed:).call

    assert_equal [ [ "app/lib/duck.rb", "3,12,20" ], [ "app/models/cart.rb", "4,9" ] ], lines
  end

  def test_reads_nothing_from_coverage_without_a_logger
    Packrat::Coverage.provider = Struct.new(:none) { def logger(name:) = nil }.new

    assert_nil Packrat::Coverage::Report.new(phase: "runtime", root: "/workspace", result: -> { flunk "read with no logger" }).call.files
  end

  def test_starts_only_in_production_when_allowed_and_not_turned_off
    calls = []
    ::Coverage.stub(:running?, false) do
      ::Coverage.stub(:start, ->(**options) { calls << options }) do
        Packrat::Coverage.begin(env: { "RAILS_ENV" => "development" })
        Packrat::Coverage.begin(env: { "RAILS_ENV" => "production", "PACKRAT_COVERAGE" => "false" })
        Packrat::Coverage.begin(env: { "RAILS_ENV" => "production", "PACKRAT_DISABLED" => "1" })
        assert_empty calls

        Packrat::Coverage.begin(env: { "RACK_ENV" => "production" })
      end
    end

    assert_equal [ { oneshot_lines: true } ], calls
    assert Packrat::Coverage.ours?
  end

  def test_leaves_coverage_alone_when_something_else_runs_it
    ::Coverage.stub(:running?, true) do
      ::Coverage.stub(:start, ->(**) { flunk "started twice" }) { Packrat::Coverage.begin(env: { "RAILS_ENV" => "production" }) }
    end

    refute Packrat::Coverage.ours?
  end

  def test_stops_counting_when_the_gem_sends_nothing
    Packrat::Coverage.instance_variable_set(:@ours, true)
    stopped = []
    ::Coverage.stub(:result, ->(**options) { stopped << options; {} }) do
      Packrat::Coverage.started(Struct.new(:outcome).new(:off), root: "/workspace", at_exit: ->(&) { flunk "no exit report" })
    end

    assert_equal [ { stop: true, clear: true } ], stopped
    refute Packrat::Coverage.ours?
  end

  def test_sends_what_loading_ran_and_registers_its_exit_report_once_sending
    Packrat::Coverage.instance_variable_set(:@ours, true)
    exits = []
    ::Coverage.stub(:result, ->(**) { { "/workspace/app/lib/duck.rb" => { oneshot_lines: [ 1 ] } } }) do
      Packrat::Coverage.stub(:watch, nil) do
        Packrat::Coverage.started(Struct.new(:outcome).new(:configured), root: "/workspace", at_exit: ->(&hook) { exits << hook })
      end
    end

    assert_equal [ [ "boot", "app/lib/duck.rb" ] ], Packrat::Coverage.provider.records.map { [ _1[:attributes]["coverage.phase"], _1[:attributes]["coverage.file"] ] }
    assert_equal 1, exits.size
  end
end
