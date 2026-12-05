# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Flagsmith::ApiClient do
  let(:config) do
    Flagsmith::Config.new(
      environment_key: 'test-key',
      api_url: 'https://edge.api.flagsmith.com/api/v1/'
    )
  end

  describe 'headers' do
    it 'sets User-Agent header with SDK version' do
      api_client = described_class.new(config)
      connection = api_client.instance_variable_get(:@conn)

      expected_user_agent = "flagsmith-ruby-sdk/#{Flagsmith::VERSION}"
      expect(connection.headers['User-Agent']).to eq(expected_user_agent)
    end

    it 'applies custom_headers alongside the default headers' do
      custom_config = Flagsmith::Config.new(
        environment_key: 'test-key',
        api_url: 'https://edge.api.flagsmith.com/api/v1/',
        custom_headers: { 'Authorization' => 'Bearer proxy-token', 'X-Proxy-Token' => 'abc' }
      )
      connection = described_class.new(custom_config).instance_variable_get(:@conn)

      expect(connection.headers['Authorization']).to eq('Bearer proxy-token')
      expect(connection.headers['X-Proxy-Token']).to eq('abc')
      expect(connection.headers['X-Environment-Key']).to eq('test-key')
    end

    it 'keeps the configured environment key over one in custom_headers' do
      custom_config = Flagsmith::Config.new(
        environment_key: 'test-key',
        custom_headers: { 'x-environment-key' => 'other-key' }
      )
      connection = described_class.new(custom_config).instance_variable_get(:@conn)

      expect(connection.headers['X-Environment-Key']).to eq('test-key')
    end
  end

  describe 'logging' do
    it 'sends custom_headers without writing their values to the log' do
      log = StringIO.new
      custom_config = Flagsmith::Config.new(
        environment_key: 'test-key',
        api_url: 'https://edge.api.flagsmith.com/api/v1/',
        custom_headers: { 'Authorization' => 'Bearer proxy-token', x_proxy_token: 'secret "quoted" value' },
        logger: Logger.new(log)
      )
      connection = described_class.new(custom_config).instance_variable_get(:@conn)
      sent_headers = nil
      connection.builder.adapter :test do |stub|
        stub.get('/api/v1/flags/') do |env|
          sent_headers = env.request_headers.dup
          [200, {}, '[]']
        end
      end

      connection.get('flags/')

      expect(sent_headers['Authorization']).to eq('Bearer proxy-token')
      expect(sent_headers['X-Proxy-Token']).to eq('secret "quoted" value')
      expect(log.string).to include('Authorization: "[REDACTED]"', 'X-Proxy-Token: "[REDACTED]"')
      expect(log.string).not_to include('proxy-token', 'quoted')
    end
  end
end
