# frozen_string_literal: true

require 'faraday'
require 'faraday/retry'

# Hash#slice was added in ruby version 2.5
# This is the patch to use slice in earler versions
require 'flagsmith/hash_slice'

require 'flagsmith/version'

require 'flagsmith/sdk/analytics_processor'
require 'flagsmith/sdk/api_client'
require 'flagsmith/sdk/config'
require 'flagsmith/sdk/errors'
require 'flagsmith/sdk/intervals'
require 'flagsmith/sdk/event_processor'
require 'flagsmith/sdk/utils'
require 'flagsmith/sdk/pooling_manager'
require 'flagsmith/sdk/models/flags'
require 'flagsmith/sdk/models/segments'
require 'flagsmith/sdk/offline_handlers'
require 'flagsmith/sdk/realtime_client'

require 'flagsmith/engine/core'

# no-doc
module Flagsmith
  # Ruby client for flagsmith.com
  class Client # rubocop:disable Metrics/ClassLength
    extend Forwardable
    # A Flagsmith client.
    #
    # Provides an interface for interacting with the Flagsmith http API.
    # Basic Usage::
    #
    # flagsmith = Flagsmith::Client.new(environment_key: '<your API key>')
    #
    # environment_flags = flagsmith.get_environment_flags
    # feature_enabled = environment_flags.is_feature_enabled('foo')
    # feature_value = identity_flags.get_feature_value('foo')
    #
    # identity_flags = flagsmith.get_identity_flags('identifier', {'foo': 'bar'})
    # feature_enabled_for_identity = identity_flags.is_feature_enabled('foo')
    # feature_value_for_identity = identity_flags.get_feature_value('foo')
    #
    # identity_segments = flagsmith.get_identity_segments('identifier', {'foo': 'bar'})
    #
    # With enable_events: true, experiment flags record exposures, and events can be tracked:
    #
    # flag = flagsmith.get_experiment_flag('foo', 'identifier', plan: 'premium')
    # flagsmith.track_event('purchase', identifier: 'identifier', value: 42)
    #
    # Close the client before the application stops, so that its buffered events are sent:
    #
    # flagsmith.close

    # Available Configs.
    #
    # :environment_key, :api_url, :custom_headers, :request_timeout_seconds, :enable_local_evaluation,
    # :environment_refresh_interval_seconds, :retries, :enable_analytics, :default_flag_handler,
    # :offline_mode, :offline_handler, :polling_manager_failure_limit
    # :realtime_api_url, :enable_realtime_updates, :logger, :enable_events, :events_api_url
    #
    # You can see full description in the Flagsmith::Config

    attr_reader :config, :environment, :identity_overrides_by_identifier

    delegate Flagsmith::Config::OPTIONS => :@config

    def initialize(config)
      @_mutex = Mutex.new
      @config = Flagsmith::Config.new(config)
      @identity_overrides_by_identifier = {}

      validate_offline_mode!
      validate_realtime_mode!

      api_client
      analytics_processor
      event_processor
      environment_data_polling_manager
      load_offline_handler
    end

    def validate_offline_mode!
      if @config.offline_mode? && !@config.offline_handler
        raise Flagsmith::ClientError,
              'The offline_mode config param requires a matching offline_handler.'
      end
      raise Flagsmith::ClientError, 'The enable_events config param cannot be used with offline_mode.' if @config.offline_mode? && @config.enable_events?
      return unless @config.offline_handler && @config.default_flag_handler

      raise Flagsmith::ClientError,
            'Cannot use offline_handler and default_flag_handler at the same time.'
    end

    def validate_realtime_mode!
      return unless @config.realtime_mode? && !@config.local_evaluation?

      raise Flagsmith::ClientError,
            'The enable_realtime_updates config param requires a matching enable_local_evaluation param.'
    end

    def api_client
      @api_client ||= Flagsmith::ApiClient.new(@config)
    end

    def realtime_client
      @realtime_client ||= Flagsmith::RealtimeClient.new(@config)
    end

    def analytics_processor
      return nil unless @config.enable_analytics?

      @analytics_processor ||=
        Flagsmith::AnalyticsProcessor.new(
          api_client: api_client,
          timeout: request_timeout_seconds,
          logger: @config.logger
        )
    end

    def event_processor
      return nil unless @config.enable_events?

      @event_processor ||= Flagsmith::EventProcessor.new(@config).tap(&:start)
    end

    def load_offline_handler
      @environment = offline_handler.environment if offline_handler
    end

    def environment_data_polling_manager
      return nil unless @config.local_evaluation?

      # Bypass the environment data polling manager if realtime
      # is present in the configuration.
      if @config.realtime_mode?
        update_environment
        realtime_client.listen self unless realtime_client.running
        return
      end

      update_environment if @environment_data_polling_manager.nil?

      @environment_data_polling_manager ||= Flagsmith::EnvironmentDataPollingManager.new(
        self, environment_refresh_interval_seconds, @config.polling_manager_failure_limit
      ).tap(&:start)
    end

    # Updates the environment state for local flag evaluation.
    # You only need to call this if you wish to bypass environment_refresh_interval_seconds.
    def update_environment
      @_mutex.synchronize { @environment = environment_from_api }
      update_identity_overrides
    end

    def update_identity_overrides
      return unless @environment

      @identity_overrides_by_identifier = {}
      @environment.identity_overrides.each do |identity|
        @identity_overrides_by_identifier[identity.identifier] = identity
      end
    end

    def environment_from_api
      environment_data = api_client.get(@config.environment_url).body
      Flagsmith::Engine::Environment.build(environment_data)
    end

    # Get all the default for flags for the current environment.
    # @returns Flags object holding all the flags for the current environment.
    def get_environment_flags # rubocop:disable Naming/AccessorMethodName
      return environment_flags_from_document if @config.local_evaluation? || @config.offline_mode

      environment_flags_from_api
    end

    # Get all the flags for the current environment for a given identity. Will also
    # upsert all traits to the Flagsmith API for future evaluations. Providing a
    # trait with a value of None will remove the trait from the identity if it exists.
    #
    # identifier a unique identifier for the identity in the current
    # environment, e.g. email address, username, uuid
    # traits { key => value } is a dictionary of traits to add / update on the identity in
    # Flagsmith, e.g. { "num_orders": 10 }
    # in lieu of a trait value, a trait coniguration dictionary can be provided,
    # e.g. { "num_orders": { "value": 10, "transient": true } }
    # returns Flags object holding all the flags for the given identity.
    def get_identity_flags(identifier, transient = false, **traits) # rubocop:disable Style/OptionalBooleanParameter
      return get_identity_flags_from_document(identifier, traits) if environment

      get_identity_flags_from_api(identifier, traits, transient)
    end

    def feature_enabled?(feature_name, default: false)
      flag = get_environment_flags[feature_name]
      return default if flag.nil?

      flag.enabled?
    end

    def feature_enabled_for_identity?(feature_name, user_id, default: false)
      flag = get_identity_flags(user_id)[feature_name]
      return default if flag.nil?

      flag.enabled?
    end

    def get_value(feature_name, default: nil)
      flag = get_environment_flags[feature_name]
      return default if flag.nil?

      flag.value
    end

    def get_value_for_identity(feature_name, user_id = nil, default: nil)
      flag = get_identity_flags(user_id)[feature_name]
      return default if flag.nil?

      flag.value
    end

    # Get a flag for an identity, taking the same traits as get_identity_flags, and record the
    # identity's exposure to the variant it was served when it is in the feature's running experiment.
    # Requires enable_events.
    def get_experiment_flag(feature_name, identifier, **traits)
      require_events!
      flag = get_identity_flags(identifier, **traits)[feature_name]
      skip_reason = exposure_skip_reason(flag)
      if skip_reason
        @config.logger.debug "Not sending #{Flagsmith::EventProcessor::FLAG_EXPOSURE_EVENT} for feature #{feature_name}: #{skip_reason}."
      else
        track_exposure_event(feature_name, identifier: identifier, value: flag.variant, traits: traits,
                                           metadata: { experiment_id: flag.experiment.id })
      end
      flag
    end

    # Send an application event, e.g. a conversion, to Flagsmith. Requires enable_events.
    def track_event(event, identifier: nil, value: nil, traits: nil, metadata: nil)
      require_events!
      if event.start_with?('$')
        raise Flagsmith::ClientError,
              "Event name \"#{event}\" uses the \"$\" prefix, which is reserved for events sent by the SDK."
      end

      event_processor.track_event(event, identifier: identifier, value: value, traits: traits, metadata: metadata)
    end

    # Record that an identity was shown a variant of a feature. Requires enable_events.
    def track_exposure_event(feature_name, identifier:, value: nil, traits: nil, metadata: nil)
      require_events!
      if identifier.to_s.empty?
        @config.logger.warn "Not sending #{Flagsmith::EventProcessor::FLAG_EXPOSURE_EVENT} for feature #{feature_name}: " \
                            'an exposure requires an identifier to reconcile with conversion events.'
        return
      end

      event_processor.track_exposure_event(feature_name, identifier: identifier, value: value, traits: traits,
                                                         metadata: metadata)
    end

    # Send the events tracked so far, and return once each of them has been delivered, dropped, or kept for the
    # next flush, retries included. Requires enable_events.
    def flush_events
      require_events!
      event_processor.flush
    end

    # Stop the client's background work, and send the buffered events, waiting for at most +timeout_seconds+.
    # Events not sent by then are lost.
    def close(timeout_seconds: Flagsmith::EventProcessor::CLOSE_TIMEOUT_SECONDS)
      @environment_data_polling_manager&.stop
      @realtime_client&.running = false
      @event_processor&.stop(timeout_seconds)
    end

    def get_identity_segments(identifier, traits = {})
      raise Flagsmith::ClientError, 'Local evaluation or offline handler is required to obtain identity segments.' unless environment

      identity_model = get_identity_model(identifier, traits)
      context = Flagsmith::Engine::Mappers.get_evaluation_context(environment, identity_model)
      raise Flagsmith::ClientError, 'Local evaluation required to obtain identity segments' unless context

      evaluation_result = Flagsmith::Engine.get_evaluation_result(context)
      evaluation_result[:segments].filter_map do |segment_result|
        id = segment_result.dig(:metadata, :id)
        Flagsmith::Segments::Segment.new(id: id, name: segment_result[:name]) if id
      end
    end

    private

    def require_events!
      raise Flagsmith::ClientError, 'The enable_events config param is required to send events.' unless event_processor
    end

    def exposure_skip_reason(flag)
      return 'feature not found' unless flag.is_a?(Flagsmith::Flags::Flag)
      return 'feature is disabled' unless flag.enabled?
      return 'identity is not in a running experiment' unless flag.experiment&.in_experiment?

      'flag has no variant' if flag.variant.nil?
    end

    def environment_flags_from_document # rubocop:disable Metrics/MethodLength
      unless environment
        raise Flagsmith::ClientError,
              'Unable to get flags. No environment present.'
      end

      context = Flagsmith::Engine::Mappers.get_environment_flags_evaluation_context(environment)
      evaluation_result = Flagsmith::Engine.get_evaluation_result(context)

      Flagsmith::Flags::Collection.from_evaluation_result(
        evaluation_result,
        identity: false,
        analytics_processor: analytics_processor,
        default_flag_handler: default_flag_handler,
        offline_handler: offline_handler
      )
    end

    def get_identity_flags_from_document(identifier, traits = {})
      identity_model = get_identity_model(identifier, traits)
      context = Flagsmith::Engine::Mappers.get_evaluation_context(environment, identity_model)
      raise Flagsmith::ClientError, 'Unable to get flags. No environment present.' unless context

      evaluation_result = Flagsmith::Engine.get_evaluation_result(context)
      Flagsmith::Flags::Collection.from_evaluation_result(
        evaluation_result,
        analytics_processor: analytics_processor, default_flag_handler: default_flag_handler,
        offline_handler: offline_handler
      )
    end

    # rubocop:disable Metrics/MethodLength
    def environment_flags_from_api
      if offline_handler
        begin
          process_environment_flags_from_api
        rescue StandardError
          environment_flags_from_document
        end
      else
        begin
          process_environment_flags_from_api
        rescue StandardError
          if default_flag_handler
            return Flagsmith::Flags::Collection.new(
              {},
              default_flag_handler: default_flag_handler
            )
          end
          raise
        end
      end
    end
    # rubocop:enable Metrics/MethodLength

    def process_environment_flags_from_api
      api_flags = api_client.get(@config.environment_flags_url).body
      api_flags = api_flags.select { |flag| flag[:feature_segment].nil? }
      Flagsmith::Flags::Collection.from_api(
        api_flags,
        analytics_processor: analytics_processor,
        default_flag_handler: default_flag_handler,
        offline_handler: offline_handler
      )
    end

    # rubocop:disable Metrics/MethodLength
    def get_identity_flags_from_api(identifier, traits, transient)
      if offline_handler
        begin
          process_identity_flags_from_api(identifier, traits, transient)
        rescue StandardError
          get_identity_flags_from_document(identifier, traits)
        end
      else
        begin
          process_identity_flags_from_api(identifier, traits, transient)
        rescue StandardError
          if default_flag_handler
            return Flagsmith::Flags::Collection.new(
              {},
              default_flag_handler: default_flag_handler
            )
          end
          raise
        end
      end
    end
    # rubocop:enable Metrics/MethodLength

    def process_identity_flags_from_api(identifier, traits, transient)
      data = generate_identities_data(identifier, traits, transient)
      json_response = api_client.post(@config.identities_url, data.to_json).body

      Flagsmith::Flags::Collection.from_api(
        json_response[:flags],
        analytics_processor: analytics_processor,
        default_flag_handler: default_flag_handler,
        offline_handler: offline_handler
      )
    end

    # rubocop:disable Metrics/MethodLength
    def get_identity_model(identifier, traits = {})
      unless environment
        raise Flagsmith::ClientError,
              'Unable to get identity model when no local environment present.'
      end

      trait_models = traits.map do |key, value|
        Flagsmith::Engine::Identities::Trait.new(trait_key: key, trait_value: value)
      end

      if identity_overrides_by_identifier.key? identifier
        identity = identity_overrides_by_identifier[identifier]
        identity.update_traits trait_models
        return identity
      end

      Flagsmith::Engine::Identity.new(
        identity_traits: trait_models, environment_api_key: environment.api_key, identifier: identifier
      )
    end
    # rubocop:enable Metrics/MethodLength

    def generate_identities_data(identifier, traits, transient)
      {
        identifier: identifier,
        transient: transient,
        traits: traits.map do |key, value|
          value.is_a?(Hash) ? { trait_key: key, trait_value: value[:value], transient: value[:transient] || false } : { trait_key: key, trait_value: value }
        end
      }
    end
  end
end
