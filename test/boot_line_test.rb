require "test_helper"

class BootLineTest < PackratTest
  class Logs
    attr_reader :records, :names

    def initialize = (@records = []; @names = [])
    def logger(name:) = (@names << name; self)
    def on_emit(**record) = @records << record
  end

  SETUP = Struct.new(:outcome, :config, :service, :environment, :version)

  def setup
    super
    Packrat::Boot.log_provider = Logs.new
  end

  def teardown
    Packrat::Boot.log_provider = nil
    super
  end

  def logs = Packrat::Boot.log_provider

  def boot(outcome: :configured, env: {}, service: "shop", environment: "production", version: nil, **options)
    config = config(env)
    Packrat::Boot.new(SETUP.new(outcome, config, service, environment, version || config.service_version), tasks: [], **options).call
  end

  def settings(boot) = JSON.parse(boot.attributes["boot.settings"]).to_h { |row| [ row["name"], [ row["value"], row["source"] ] ] }

  def test_sends_one_line_with_each_setting_and_its_source
    boot = boot(env: { "HEROKU_SLUG_COMMIT" => "abc123", "DYNO" => "web.1" }, program: "bin/rails", argv: %w[server])

    assert_equal [ Packrat::Boot::SCOPE ], logs.names
    record = logs.records.sole
    assert_equal "boot", record[:body]
    assert_equal "rails server", record[:attributes]["boot.command"]
    assert_equal Process.pid, record[:attributes]["process.pid"]
    assert_equal({ "service.name" => [ "shop", "the Rails application's module" ],
                   "deployment.environment.name" => %w[production RAILS_ENV],
                   "service.version" => %w[abc123 HEROKU_SLUG_COMMIT],
                   "service.instance.id" => %w[web.1 DYNO],
                   "ingest_key" => %w[set PACKRAT_INGEST_KEY],
                   "ingest_url" => [ URL, "PACKRAT_INGEST_URL" ],
                   "privacy" => %w[standard default],
                   "coverage" => %w[on default],
                   "probes" => %w[on default], "captures" => %w[off default],
                   "browser" => %w[on default] }, settings(boot))
  end

  def test_never_sends_the_key
    boot(program: "bin/rails", argv: [ "runner", "puts '#{CANARY}'" ])

    refute_includes logs.records.inspect, CANARY
  end

  def test_sends_nothing_from_a_process_that_sends_nothing
    %i[off datadog already].each { |outcome| boot(outcome:) }

    assert_empty logs.records
  end

  def test_an_app_with_its_own_opentelemetry_is_named_by_its_resource
    boot = boot(outcome: :appended, service: "storefront", environment: "staging")

    assert_equal [ "storefront", Packrat::Boot::RESOURCE ], settings(boot)["service.name"]
    assert_equal [ "staging", Packrat::Boot::RESOURCE ], settings(boot)["deployment.environment.name"]
    assert_equal [ nil, "none set" ], settings(boot)["service.version"]
  end

  def test_command_names_the_rails_command_and_rake_tasks_alone
    {
      [ "bin/rails", %w[console], [] ] => "rails console",
      [ "bin/rails", %w[db:migrate], [] ] => "rails db:migrate",
      [ "bin/rails", [ "runner", "Secret.call" ], [] ] => "rails runner",
      [ "bin/rails", [ "Secret.call(1)" ], [] ] => "rails",
      [ "bin/rails", [], %w[assets:precompile] ] => "rails assets:precompile",
      [ "/usr/local/bin/puma", %w[-C config/puma.rb], [] ] => "puma",
      [ "bin/jobs", [], [] ] => "jobs"
    }.each do |(program, argv, tasks), expected|
      assert_equal expected, Packrat::Boot.new(nil, program:, argv:, tasks:).command, [ program, argv, tasks ].inspect
    end
  end
end
