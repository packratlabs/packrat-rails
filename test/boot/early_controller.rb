# Requires the gem after ActionController::Base has loaded, as omniauth-rails_csrf_protection does, and boots.
require "json"
require "action_controller/railtie"
ActionController::Base
require "packrat-rails"

ENV["PACKRAT_INGEST_KEY"] = "packrat_ingest_boot"
ENV["PACKRAT_INGEST_URL"] = "http://127.0.0.1:9"

module Shop
  class App < Rails::Application
    config.eager_load = false
    config.logger = Logger.new(nil)
    config.secret_key_base = "x" * 64
  end
end

Shop::App.initialize!

puts JSON.generate(outcome: Packrat.setup.outcome, macros: ActionController::Base.respond_to?(:skip_packrat_browser))
$stdout.flush
exit!(0)
