# frozen_string_literal: true

require 'logger'

module Flagsmith
  # Ruby client for flagsmith.com
  class ApiClient
    extend Forwardable

    HTTP_METHODS_ALLOW_LIST = %i[get post].freeze

    delegate HTTP_METHODS_ALLOW_LIST => :@conn

    def initialize(config)
      @conn = Faraday.new(url: config.api_url) do |f|
        build_headers(f, config)
        f.response :json, parser_options: { symbolize_names: true }
        f.adapter Faraday.default_adapter

        f.options.timeout = config.request_timeout_seconds
        configure_logger(f, config)
        configure_retries(f, config)
      end

      freeze
    end

    private

    def build_headers(faraday, config)
      faraday.headers['Accept'] = 'application/json'
      faraday.headers['Content-Type'] = 'application/json'
      faraday.headers['User-Agent'] = Flagsmith::SDK::Utils.user_agent
      faraday.headers.merge!(config.custom_headers)
      # Set last, so custom_headers cannot replace it (same as the events API).
      faraday.headers['X-Environment-Key'] = config.environment_key
    end

    def configure_logger(faraday, config)
      faraday.response :logger, config.logger do |formatter|
        redact_custom_headers(formatter, config)
      end
    end

    # custom_headers often carry credentials, keep their values out of the logs.
    def redact_custom_headers(formatter, config)
      Faraday::Utils::Headers.new.update(config.custom_headers).each_key do |name|
        formatter.filter(/^(#{Regexp.escape(name)}: ).*$/i, '\1"[REDACTED]"')
      end
    end

    def configure_retries(faraday, config)
      return unless config.retries

      faraday.request :retry, { max: config.retries }
    end
  end
end
