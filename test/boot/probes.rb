# Boots a production app with YJIT and a probe list waiting: the gem counts the app's own files, which load after
# it, and places the probes before Rails turns YJIT on.
require "json"
require "tmpdir"
require "fileutils"
require "digest"

ROOT = Dir.mktmpdir
FileUtils.mkdir_p("#{ROOT}/app/models")
File.write("#{ROOT}/app/models/widget.rb", "class Widget\n  def self.price(item)\n    item * 2\n  end\nend\n")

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
Packrat::Probes.define_singleton_method(:hit) { |pull, *| changed << pull }
Widget.price(2)

puts JSON.generate(
  outcome: Packrat.setup.outcome, coverage_ours: Packrat::Coverage.ours?,
  boot_files: coverage.records.select { _1[:attributes]["coverage.phase"] == "boot" }.map { _1[:attributes]["coverage.file"] },
  probes: probes.records.map { _1[:attributes].slice("probes.outcome", "probes.methods", "yjit.enabled") },
  yjit_now: defined?(RubyVM::YJIT) ? RubyVM::YJIT.enabled? : nil, changed:
)
$stdout.flush
FileUtils.remove_entry(ROOT)
exit!(0)
