# frozen_string_literal: true

require 'spec_helper'

require_relative 'shared_mocks.rb'

RSpec.describe Flagsmith do
  include_context 'shared mocks'

  describe '#get_identity_overrides_flags' do
    it 'should return identity overrides in local evaluation' do
      allow_any_instance_of(Flagsmith::Client).to receive(:api_client).and_return(mock_api_client)

      flagsmith = Flagsmith::Client.new(environment_key: mock_api_key, api_url: mock_api_url, enable_local_evaluation: true)
      expect(flagsmith.config.local_evaluation?).to be_truthy

      flag = flagsmith.get_identity_flags("overridden-id").get_flag("some_feature")

      expect(flag.enabled).to be_falsy
      expect(flag.value).to eq("some-overridden-value")
    end
  end

  describe '#get_identity_flags' do
    it 'should hash percentage splits with the environment document key, not the configured key' do
      offline_handler = Flagsmith::OfflineHandlers::LocalFileHandler.new(
        'spec/sdk/fixtures/percentage_split_environment.json'
      )
      flagsmith = Flagsmith::Client.new(
        environment_key: 'ser.server_key', offline_mode: true, offline_handler: offline_handler
      )

      # "client_key_account_two" hashes to 57.05 and "ser.server_key_account_two" to 62.53 in segment 1.
      expect(flagsmith.get_identity_flags('account_two').is_feature_enabled('rollout')).to be(true)
      expect(flagsmith.get_identity_segments('account_two').map(&:name)).to eq(['60% rollout'])
    end
  end

  describe '#get_multivariate_flags' do
    it 'should return a 100% multivariate variation in local evaluation' do
      allow_any_instance_of(Flagsmith::Client).to receive(:api_client).and_return(mock_api_client)

      flagsmith = Flagsmith::Client.new(environment_key: mock_api_key, api_url: mock_api_url, enable_local_evaluation: true)
      expect(flagsmith.config.local_evaluation?).to be_truthy

      flag = flagsmith.get_identity_flags("some-identifier").get_flag("test_mv")

      expect(flag.enabled).to be_falsy
      expect(flag.value).to eq("8888")
    end
  end
end
