# frozen_string_literal: true

require 'legion/logging'
require 'legion/data/model'
require 'legion/cache'
require 'legion/extensions/llm/ledger/settings'
require 'legion/extensions/llm/ledger/runners/requests'
require 'legion/extensions/llm/ledger/helpers/upsert'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Runners
          module RouteAttempts
            extend Legion::Extensions::Llm::Ledger::Helpers::Common
            extend self
            extend Legion::Logging::Helper
            extend Legion::Cache::Helper
            extend Legion::Settings::Helper

            # rubocop:disable Legion/Extension/RunnerReturnHash

            def fetch(id: nil, uuid: nil, **)
              return by_id(id) if id
              return by_uuid(uuid) if uuid

              nil
            end

            def insert(uuid:, attrs:, **)
              model = Legion::Data::Models::LLM::RouteAttempt
              result = Legion::Extensions::Llm::Ledger::Helpers::Upsert.write_attempt(
                model: model, parent: :message_inference_request_id, attrs: attrs.merge(uuid: uuid)
              )
              invalidate(id: result[:id], uuid: result[:uuid]) if result
              cache_record(result)
              result
            end

            def invalidate(id: nil, uuid: nil, **)
              cache_delete("ledger:route:id:#{id}") if id && cache_connected?
              cache_delete("ledger:route:uuid:#{uuid}") if uuid && cache_connected?
              { result: :ok }
            end

            private

            def by_id(id)
              if cache_connected?
                cached = cache_get("ledger:route:id:#{id}")
                return cached if cached && Legion::Extensions::Llm::Ledger::Runners::Requests.fetch(id: cached[:message_inference_request_id])
              end

              record = Legion::Data::Models::LLM::RouteAttempt[id]
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def by_uuid(uuid)
              if cache_connected?
                cached = cache_get("ledger:route:uuid:#{uuid}")
                return cached if cached && Legion::Extensions::Llm::Ledger::Runners::Requests.fetch(id: cached[:message_inference_request_id])
              end

              record = Legion::Data::Models::LLM::RouteAttempt.first(uuid: uuid)
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def cache_record(result)
              return unless cache_connected? && result

              ttl = settings[:cache_ttl][:route_attempts]
              cache_set("ledger:route:id:#{result[:id]}", result, ttl: ttl)
              cache_set("ledger:route:uuid:#{result[:uuid]}", result, ttl: ttl)
            end

            # rubocop:enable Legion/Extension/RunnerReturnHash
          end
        end
      end
    end
  end
end
