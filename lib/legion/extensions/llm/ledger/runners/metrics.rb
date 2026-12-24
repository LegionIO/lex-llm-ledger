# frozen_string_literal: true

require 'legion/logging'
require 'legion/data/model'
require 'legion/cache'
require 'legion/extensions/llm/ledger/settings'
require 'legion/extensions/llm/ledger/runners/requests'
require_relative '../helpers/upsert'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Runners
          module Metrics
            extend Legion::Extensions::Llm::Ledger::Helpers::Common
            extend self
            extend Legion::Logging::Helper
            extend Legion::Cache::Helper
            extend Legion::Settings::Helper

            # rubocop:disable Legion/Extension/RunnerReturnHash

            def fetch(id: nil, uuid: nil, request_id: nil, **)
              return by_id(id) if id
              return by_uuid(uuid) if uuid
              return by_request_id(request_id) if request_id

              nil
            end

            def find_or_create(uuid:, attrs: {}, **)
              model = Legion::Data::Models::LLM::MessageInferenceMetric
              model.dataset
                   .insert_conflict(**Legion::Extensions::Llm::Ledger::Helpers::Upsert.upsert_conflict_opts(db: model.db, table: model.table_name,
                                                                                                            attrs: attrs))
                   .insert(attrs.merge(uuid: uuid))
              result = model[uuid: uuid]&.values
              cache_record(result)
              result
            end

            def enrich(record:, updates:, **)
              return record if updates.nil? || updates.empty?

              identity = { id: record.fetch(:id), uuid: record.fetch(:uuid), message_inference_request_id: record.fetch(:message_inference_request_id) }
              target = Legion::Data::Models::LLM::MessageInferenceMetric.where(identity)
              if target.update(updates).zero?
                invalidate(id: record[:id], uuid: record[:uuid], request_id: record[:message_inference_request_id])
                # Some adapters report zero for an unchanged row. It is
                # safe only if that exact row already contains this update.
                current = target.naked.first
                return current if current && updates.all? { |column, value| current[column] == value }

                raise Sequel::NoMatchingRow, 'Ledger metrics changed before enrichment'
              end
              invalidate(id: record[:id], uuid: record[:uuid], request_id: record[:message_inference_request_id])
              record.merge(updates)
            end

            def invalidate(id: nil, uuid: nil, request_id: nil, **)
              cache_delete("ledger:metric:id:#{id}") if id && cache_connected?
              cache_delete("ledger:metric:uuid:#{uuid}") if uuid && cache_connected?
              cache_delete("ledger:metric:req:#{request_id}") if request_id && cache_connected?
              { result: :ok }
            end

            private

            def by_id(id)
              if cache_connected?
                cached = cache_get("ledger:metric:id:#{id}")
                return cached if cached && Legion::Extensions::Llm::Ledger::Runners::Requests.fetch(id: cached[:message_inference_request_id])
              end

              record = Legion::Data::Models::LLM::MessageInferenceMetric[id]
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def by_uuid(uuid)
              if cache_connected?
                cached = cache_get("ledger:metric:uuid:#{uuid}")
                return cached if cached && Legion::Extensions::Llm::Ledger::Runners::Requests.fetch(id: cached[:message_inference_request_id])
              end

              record = Legion::Data::Models::LLM::MessageInferenceMetric.first(uuid: uuid)
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def by_request_id(request_id)
              if cache_connected?
                cached = cache_get("ledger:metric:req:#{request_id}")
                return cached if cached && Legion::Extensions::Llm::Ledger::Runners::Requests.fetch(id: cached[:message_inference_request_id])
              end

              record = Legion::Data::Models::LLM::MessageInferenceMetric.first(message_inference_request_id: request_id)
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def cache_record(result)
              return unless cache_connected? && result

              ttl = settings[:cache_ttl][:metrics]
              cache_set("ledger:metric:id:#{result[:id]}", result, ttl: ttl)
              cache_set("ledger:metric:uuid:#{result[:uuid]}", result, ttl: ttl)
              cache_set("ledger:metric:req:#{result[:message_inference_request_id]}", result, ttl: ttl)
            end

            # rubocop:enable Legion/Extension/RunnerReturnHash
          end
        end
      end
    end
  end
end
