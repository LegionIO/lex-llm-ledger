# frozen_string_literal: true

require 'simplecov'
SimpleCov.start

require 'legion/json'
require 'legion/logging'
Legion::Logging.setup(level: 'fatal', log_file: File::NULL, log_stdout: false, async: false)
require 'legion/data/model'
require 'legion/settings'
require 'securerandom'
require 'sequel'
require_relative 'support/test_db'

module Legion
  module Extensions
    module Core
    end

    module Helpers
      module Logger
        include Legion::Logging::Helper
      end

      module Lex
        include Legion::Extensions::Helpers::Logger

        def self.included(base)
          base.extend(base) if base.instance_of?(Module)
        end
      end
    end

    module Actors
      class UnrecoverableMessageError < StandardError; end

      class Subscription
        include Legion::Logging::Helper

        def self.consumers(count = nil)
          @consumers = count unless count.nil?
          @consumers
        end

        def self.prefetch(count = nil)
          @prefetch = count unless count.nil?
          @prefetch
        end
      end

      class Every
        include Legion::Logging::Helper
      end
    end

    module Transport
    end
  end

  module Transport
    class Exchange # rubocop:disable Lint/EmptyClass
    end

    class Queue # rubocop:disable Lint/EmptyClass
    end
  end

  module Data
    @connection = TestDb.setup

    def self.connection
      @connection
    end
  end
end

Legion::Data::Models.instance_variable_set(:@loaded_models, []) unless Legion::Data::Models.loaded_models
Legion::Data::Models.require_sequel_models(%w[
                                             llm/conversation
                                             llm/message
                                             llm/message_inference_request
                                             llm/message_inference_response
                                             llm/message_inference_metric
                                             llm/tool_call
                                             llm/tool_call_attempt
                                             llm/route_attempt
                                             llm/context_accounting_event
                                             llm/skill_event
                                             llm/conversation_compaction
                                             llm/security_event
                                             llm/policy_evaluation
                                             identity/providers
                                             identity/principal
                                             identity/identity
                                             identity/group
                                             identity/group_memberships
                                             identity/audit_log
                                           ])

$LOADED_FEATURES << 'legionio.rb'
$LOADED_FEATURES << 'legion/extensions/core.rb'
$LOADED_FEATURES << 'legion/extensions/actors/subscription'
$LOADED_FEATURES << 'legion/extensions/transport'
$LOADED_FEATURES << 'legion/transport/exchange.rb'
$LOADED_FEATURES << 'legion/transport/queue.rb'

lib = File.expand_path('../lib', __dir__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)

require 'legion/extensions/llm/responses/thinking_extractor'
require 'legion/extensions/llm/ledger/version'
require 'legion/extensions/llm/ledger/data/models/llm_registry_availability_record'
require 'legion/extensions/llm/ledger/helpers/identity_resolution'
require 'legion/extensions/llm/ledger/runners/conversations'
require 'legion/extensions/llm/ledger/runners/messages'
require 'legion/extensions/llm/ledger/runners/requests'
require 'legion/extensions/llm/ledger/runners/responses'
require 'legion/extensions/llm/ledger/runners/metrics'
require 'legion/extensions/llm/ledger/runners/route_attempts'
require 'legion/extensions/llm/ledger/runners/context_accounting_events'
require 'legion/extensions/llm/ledger/runners/metering'
require 'legion/extensions/llm/ledger/runners/prompts'
require 'legion/extensions/llm/ledger/runners/tools'
require 'legion/extensions/llm/ledger/runners/skills'
require 'legion/extensions/llm/ledger/runners/escalations'
require 'legion/extensions/llm/ledger/runners/usage_reporter'
require 'legion/extensions/llm/ledger/runners/provider_stats'
require 'legion/extensions/llm/ledger/runners/registry_availability'
require 'legion/extensions/llm/ledger/runners/retention_purge'
require 'legion/extensions/llm/ledger/runners/reconciliation'
require 'legion/extensions/llm/ledger/transport/exchanges/metering'
require 'legion/extensions/llm/ledger/transport/exchanges/audit'
require 'legion/extensions/llm/ledger/transport/exchanges/registry'
require 'legion/extensions/llm/ledger/transport/queues/metering_write'
require 'legion/extensions/llm/ledger/transport/queues/audit_prompts'
require 'legion/extensions/llm/ledger/transport/queues/audit_tools'
require 'legion/extensions/llm/ledger/transport/queues/audit_skills'
require 'legion/extensions/llm/ledger/transport/queues/audit_escalations'
require 'legion/extensions/llm/ledger/transport/queues/registry_availability'
require 'legion/extensions/llm/ledger/transport/transport'
require 'legion/extensions/llm/ledger/actors/metering'
require 'legion/extensions/llm/ledger/actors/prompts'
require 'legion/extensions/llm/ledger/actors/tools'
require 'legion/extensions/llm/ledger/actors/skills'
require 'legion/extensions/llm/ledger/actors/escalations'
require 'legion/extensions/llm/ledger/actors/registry_availability'
require 'legion/extensions/llm/ledger'

RSpec.configure do |config|
  config.example_status_persistence_file_path = '.rspec_status'
  config.disable_monkey_patching!
  config.expect_with :rspec do |c|
    c.syntax = :expect
  end

  config.before(:suite) do
    Legion::Settings[:extensions][:llm] ||= {}
    Legion::Settings[:extensions][:llm][:ledger] = Legion::Extensions::Llm::Ledger.default_settings
  end

  # Keep real commits for retention's after_commit cache invalidation.
  config.before(:each) do
    [
      Legion::Data::Models::LLM::SecurityEvent,
      Legion::Data::Models::LLM::PolicyEvaluation,
      Legion::Data::Models::LLM::ContextAccountingEvent,
      Legion::Data::Models::LLM::ToolCallAttempt,
      Legion::Data::Models::LLM::ToolCall,
      Legion::Data::Models::LLM::MessageInferenceMetric,
      Legion::Data::Models::LLM::RouteAttempt,
      Legion::Data::Models::LLM::MessageInferenceResponse,
      Legion::Data::Models::LLM::MessageInferenceRequest,
      Legion::Data::Models::LLM::ConversationCompaction,
      Legion::Data::Models::LLM::Message,
      Legion::Data::Models::LLM::SkillEvent,
      Legion::Data::Models::LLM::Conversation,
      Legion::Extensions::Llm::Ledger::Data::Model::LlmRegistryAvailabilityRecord,
      Legion::Data::Model::Identity::GroupMembership,
      Legion::Data::Model::Identity::AuditLog,
      Legion::Data::Model::Identity::Identity,
      Legion::Data::Model::Identity::Group,
      Legion::Data::Model::Identity::Principal,
      Legion::Data::Model::Identity::ProviderCapability,
      Legion::Data::Model::Identity::Provider
    ].each { |model| model.dataset.delete }
  end
end
