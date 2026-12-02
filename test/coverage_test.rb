require "test_helper"
require "fileutils"
require "tmpdir"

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
    %i[@ours @sent @libraries].each { Packrat::Coverage.instance_variable_set(_1, nil) }
    super
  end

  def report(result, phase: "runtime", sent: nil)
    Packrat::Coverage::Report.new(phase:, root: "/workspace", result: -> { result }, sent:).call
  end

  # What `lines` mode gives for a file: a count for each line, nil where no code is.
  def counts(*ran) = { lines: Array.new(ran.max.to_i + 1) { |index| ran.include?(index + 1) ? 2 : (index.even? ? 0 : nil) } }

  def lines = Packrat::Coverage.provider.records.map { [ _1[:attributes]["coverage.file"], _1[:attributes]["coverage.lines"] ] }

  def test_sends_one_line_a_file_of_the_app_with_the_lines_that_ran
    report({ "/workspace/app/lib/duck.rb" => counts(12, 3, 7), "/workspace/app/views/home/index.html.erb" => counts(1) })

    assert_equal "packrat.coverage", Packrat::Coverage.provider.name
    assert_equal [ [ "app/lib/duck.rb", "3,7,12" ], [ "app/views/home/index.html.erb", "1" ] ], lines
    assert_equal [ "runtime" ], Packrat::Coverage.provider.records.map { _1[:attributes]["coverage.phase"] }.uniq
    refute_nil Packrat::Coverage.provider.records.first[:timestamp]
  end

  def test_leaves_out_gems_tests_config_read_through_erb_and_files_where_nothing_new_ran
    report({
      "/usr/lib/ruby/gems/rack.rb" => counts(1), "/workspace/vendor/bundle/x.rb" => counts(1),
      "/workspace/test/x_test.rb" => counts(1), "/workspace/config/database.yml" => counts(1),
      "/workspace/app/models/org.rb" => counts, "/workspace/app/models/archive.rb" => counts(4)
    })

    assert_equal [ [ "app/models/archive.rb", "4" ] ], lines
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

    assert_equal [ { lines: true, eval: true } ], calls
    assert Packrat::Coverage.ours?
  end

  def test_sends_a_line_once_however_often_it_runs_and_again_after_boot
    sent = Packrat::Coverage.sent
    report({ "/workspace/app/lib/duck.rb" => counts(3, 7) }, phase: "boot")
    report({ "/workspace/app/lib/duck.rb" => counts(3, 9) }, sent:)
    report({ "/workspace/app/lib/duck.rb" => counts(3, 9, 12) }, sent:)
    report({ "/workspace/app/lib/duck.rb" => counts(3, 9, 12) }, sent:)

    assert_equal [ [ "app/lib/duck.rb", "3,7" ], [ "app/lib/duck.rb", "3,9" ], [ "app/lib/duck.rb", "12" ] ], lines
  end

  def test_compiles_a_gems_file_itself_and_leaves_the_apps_for_ruby_to_count
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p([ "#{root}/gems/rack/lib", "#{root}/app/models" ])
      File.write(gem = "#{root}/gems/rack/lib/rack.rb", "1 + 1\n")
      File.write(broken = "#{root}/gems/rack/lib/broken.rb", "def (\n")
      File.write(model = "#{root}/app/models/org.rb", "2\n")
      hook = Object.new.extend(Packrat::Coverage::AppFiles, Module.new { def load_iseq(path) = "bootsnap #{File.basename(path)}" })
      Packrat::Coverage.instance_variable_set(:@libraries, [ "#{root}/gems/" ])

      assert_equal "bootsnap rack.rb", hook.load_iseq(gem), "not counting, so whatever was asked before is asked"

      Packrat::Coverage.instance_variable_set(:@ours, true)
      assert_equal 2, hook.load_iseq(gem).eval
      assert_nil hook.load_iseq(model), "left for Ruby to compile, which counts it"
      assert_nil hook.load_iseq(broken), "left for Ruby to raise"
      assert_nil hook.load_iseq("#{root}/gems/missing.rb")
    end
  end

  def test_knows_rubys_library_and_the_gems_from_the_apps_files
    assert Packrat::Coverage.library?(Gem.loaded_specs.fetch("minitest").full_gem_path + "/lib/minitest.rb")
    assert Packrat::Coverage.library?($LOADED_FEATURES.grep(%r{/set\.rb\z|/stringio|/tmpdir\.rb\z}).grep(/\.rb\z/).first)
    refute Packrat::Coverage.library?(__FILE__)
    refute Packrat::Coverage.library?("/workspace/app/models/org.rb")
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
    ::Coverage.stub(:result, ->(**) { { "/workspace/app/lib/duck.rb" => counts(1) } }) do
      Packrat::Coverage.stub(:watch, nil) do
        Packrat::Coverage.started(Struct.new(:outcome).new(:configured), root: "/workspace", at_exit: ->(&hook) { exits << hook })
      end
    end

    assert_equal [ [ "boot", "app/lib/duck.rb" ] ], Packrat::Coverage.provider.records.map { [ _1[:attributes]["coverage.phase"], _1[:attributes]["coverage.file"] ] }
    assert_equal 1, exits.size
  end
end
