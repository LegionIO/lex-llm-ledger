# frozen_string_literal: true

require 'legion/logging'
require 'legion/data/model'
require 'legion/cache/helper'
require_relative '../helpers/upsert'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Runners
          module ContextAccountingEvents
            extend self
            extend Legion::Logging::Helper
            extend Legion::Cache::Helper

            CACHE_TTL = 60

            # rubocop:disable Legion/Extension/RunnerReturnHash

            def fetch(id: nil, uuid: nil, **)
              return by_id(id) if id
              return by_uuid(uuid) if uuid

              nil
            end

            def insert(uuid:, attrs:, **)
              model = Legion::Data::Models::LLM::ContextAccountingEvent
              model.dataset
                   .insert_conflict(**Legion::Extensions::Llm::Ledger::Helpers::Upsert.upsert_conflict_opts(db: model.db, table: model.table_name,
                                                                                                            attrs: attrs))
                   .insert(attrs.merge(uuid: uuid))
              result = model[uuid: uuid]&.values
              invalidate(id: result[:id], uuid: result[:uuid]) if result
              cache_record(result)
              result
            end

            def invalidate(id: nil, uuid: nil, **)
              cache_delete("ledger:cae:id:#{id}") if id && cache_available?
              cache_delete("ledger:cae:uuid:#{uuid}") if uuid && cache_available?
              { result: :ok }
            end

            def cache_available?
              Legion::Cache.respond_to?(:connected?) && cache_connected?
            end

            private

            def by_id(id)
              if cache_available?
                cached = cache_get("ledger:cae:id:#{id}")
                return cached if cached
              end

              record = Legion::Data::Models::LLM::ContextAccountingEvent[id]
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def by_uuid(uuid)
              if cache_available?
                cached = cache_get("ledger:cae:uuid:#{uuid}")
                return cached if cached
              end

              record = Legion::Data::Models::LLM::ContextAccountingEvent.first(uuid: uuid)
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def cache_record(result)
              return unless cache_available? && result

              cache_set("ledger:cae:id:#{result[:id]}", result, ttl: CACHE_TTL)
              cache_set("ledger:cae:uuid:#{result[:uuid]}", result, ttl: CACHE_TTL)
            end

            # rubocop:enable Legion/Extension/RunnerReturnHash
          end
        end
      end
    end
  end
end
