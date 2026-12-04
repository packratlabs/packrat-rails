require "test_helper"
require "json"
require "open3"
require "rbconfig"

# Packrat decides at the end of a real boot, which the other tests stand in for. This one boots.
class BootTest < Minitest::Test
  def test_action_view_subscribes_once_and_leaves_no_context_attached
    output, status = Open3.capture2e({ "RAILS_ENV" => "production" }, RbConfig.ruby, "-Ilib", File.expand_path("boot/action_view.rb", __dir__))
    assert status.success?, output
    result = result_of(output)

    assert_equal "configured", result["outcome"]
    assert_equal [ 1 ], result["subscribers"].values.uniq, result["subscribers"].inspect
    assert_equal 0, result["context_depth"]
    assert_empty result["errors"]
    assert_equal [ "GET /", "GET /" ], result["roots"].map { |name| name.sub("HTTP GET", "GET /") }
    assert_equal 6, result["render_spans"]
  end

  def test_counts_the_apps_files_and_places_probes_before_yjit
    output, status = Open3.capture2e({ "RAILS_ENV" => "production" }, RbConfig.ruby, "-Ilib", File.expand_path("boot/probes.rb", __dir__))
    assert status.success?, output
    result = result_of(output)

    assert_equal "configured", result["outcome"]
    assert result["coverage_ours"]
    assert_equal({ "app/models/widget.rb" => "1,2", "app/models/gadget.rb" => "1,2" }, result["boot_files"].slice("app/models/widget.rb", "app/models/gadget.rb"),
                 "the listed file's from its instruction sequence, the other's from Coverage")
    assert_equal [ "gadget.rb" ], result["counted"], "the listed file is compiled outside Coverage"
    assert_equal [ { "probes.outcome" => "placed", "probes.methods" => 1, "probes.once" => 0, "yjit.enabled" => false } ], result["probes"]
    assert_equal true, result["yjit_now"], "Rails turned YJIT on after the probes were placed" unless result["yjit_now"].nil?
    assert_equal [ 700, 700, 700 ], result["changed"], "a probed line is seen on every run, with YJIT on"
    assert_equal "3", result["runtime_files"]["app/models/widget.rb"], "and reported as run, in Coverage's place"
    boot = result["boot"].sole
    assert_equal [ "shop", "the Rails application's module (Shop)" ], JSON.parse(boot["boot.settings"]).first.values_at("value", "source")
    refute_includes boot.to_s, "packrat_ingest_boot"
  end

  def test_boots_when_action_controller_loaded_first
    output, status = Open3.capture2e({ "RAILS_ENV" => "production" }, RbConfig.ruby, "-Ilib", File.expand_path("boot/early_controller.rb", __dir__))
    assert status.success?, output

    assert_equal({ "outcome" => "configured", "macros" => true }, result_of(output))
  end

  def test_pages_send_browser_events
    output, status = Open3.capture2e({ "RAILS_ENV" => "production" }, RbConfig.ruby, "-Ilib", File.expand_path("boot/browser.rb", __dir__))
    assert status.success?, output
    result = result_of(output)
    tag = result["page"][/<script defer [^>]*><\/script>/]

    assert_equal "configured", result["outcome"]
    assert_match %r{\A<script defer src="/packrat/browser-#{Packrat::VERSION}\.js" data-config="[^"]+" nonce="n0nce"></script>\z}, tag
    assert_includes result["page"], "#{tag}</head>"
    assert_includes tag, "&quot;user&quot;:{&quot;id&quot;:&quot;7&quot;}"
    assert_includes result["csp"], "'nonce-n0nce'"
    refute_includes result["plain"], "<script"
    assert_equal 200, result["script_status"]
    assert_equal "text/javascript", result["script_type"]
  end

  # The last JSON line: an exporter's thread can still print after the script does.
  def result_of(output) = JSON.parse(output.lines.reverse.find { _1.start_with?("{") })
end
