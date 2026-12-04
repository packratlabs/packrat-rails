# Boots a production app with YJIT and a probe list waiting: the gem counts the app's own files, which load after
# it, compiles the listed one outside Coverage, and places the probes before Rails turns YJIT on. A probed line is
# then seen on every run.
require "json"
require "tmpdir"
require "fileutils"
require "digest"

ROOT = Dir.mktmpdir
FileUtils.mkdir_p("#{ROOT}/app/models")
File.write("#{ROOT}/app/models/widget.rb", "class Widget\n  def self.price(item)\n    item * 2\n  end\nend\n")
File.write("#{ROOT}/app/models/gadget.rb", "class Gadget\n  def self.price(item)\n    item * 3\n  end\nend\n")

require "action_controller/railtie"
require "packrat-rails"

ENV["PACKRAT_INGEST_KEY"] = "packrat_ingest_boot"
ENV["PACKRAT_INGEST_URL"] = "http://127.0.0.1:9"

class Capture
  attr_reader :records

  def initialize = @records = []
  def on_emit(**record) = @records << record
  def logger(name:) = self
end
Packrat::Coverage.provider = coverage = Capture.new
Packrat::Probes.log_provider = probes = Capture.new
Packrat::Boot.log_provider = boot = Capture.new
connection = Object.new
connection.define_singleton_method(:get) do |*|
  Struct.new(:code, :body).new("200", JSON.generate(files: { Digest::SHA256.hexdigest("app/models/widget.rb") => [ [ 3, 700 ] ] }))
end
Packrat::Probes.http = Object.new.tap { |http| http.define_singleton_method(:start) { |*, **, &block| block.call(connection) } }

module Shop
  class App < Rails::Application
    config.root = ROOT
    config.eager_load = true
    config.yjit = true
    config.logger = Logger.new(nil)
    config.secret_key_base = "x" * 64
  end
end

Shop::App.initialize!

changed = []
original = Packrat::Probes.method(:hit)
Packrat::Probes.define_singleton_method(:hit) { |pull, *rest| changed << pull; original.call(pull, *rest) }
3.times { Widget.price(2) + Gadget.price(2) }
counted = Coverage.peek_result.keys.map { File.basename(_1) }.grep(/widget|gadget/)
Packrat::Coverage.report

puts JSON.generate(
  outcome: Packrat.setup.outcome, coverage_ours: Packrat::Coverage.ours?,
  boot_files: coverage.records.select { _1[:attributes]["coverage.phase"] == "boot" }.to_h { [ _1[:attributes]["coverage.file"], _1[:attributes]["coverage.lines"] ] },
  runtime_files: coverage.records.select { _1[:attributes]["coverage.phase"] == "runtime" }.to_h { [ _1[:attributes]["coverage.file"], _1[:attributes]["coverage.lines"] ] },
  counted:,
  probes: probes.records.map { _1[:attributes].slice("probes.outcome", "probes.methods", "probes.once", "yjit.enabled") },
  boot: boot.records.map { _1[:attributes] },
  yjit_now: defined?(RubyVM::YJIT) ? RubyVM::YJIT.enabled? : nil, changed:
)
$stdout.flush
FileUtils.remove_entry(ROOT)
exit!(0)
