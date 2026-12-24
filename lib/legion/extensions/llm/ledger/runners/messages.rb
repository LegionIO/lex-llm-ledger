# frozen_string_literal: true

require 'legion/logging'
require 'legion/data/model'
require 'legion/cache/helper'
require 'legion/extensions/llm/ledger/runners/conversations'
require_relative '../helpers/upsert'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Runners
          module Messages
            extend self
            extend Legion::Logging::Helper
            extend Legion::Cache::Helper

            CACHE_TTL = 120

            # rubocop:disable Legion/Extension/RunnerReturnHash

            def fetch(id: nil, uuid: nil, **)
              return by_id(id) if id
              return by_uuid(uuid) if uuid

              nil
            end

            # Atomic, lock-free upsert keyed on uuid. On conflict every column is
            # coalesced (existing value wins when present, incoming fills gaps) so
            # a redelivery or later enrichment never drops captured audit data and
            # never clobbers a populated column with a blank one. No lock, no
            # rescue, no retry — the composite (conversation_id, seq) collision that
            # used to nack-and-loop can no longer occur because the same logical
            # row carries a stable uuid and merges in place.
            def find_or_create(uuid:, attrs: {}, **)
              model = Legion::Data::Models::LLM::Message
              options = Legion::Extensions::Llm::Ledger::Helpers::Upsert.upsert_conflict_opts(db: model.db, table: model.table_name, attrs: attrs)
              # Never fill a different turn's fields before the writer checks the returned owner.
              scope = attrs.slice(:conversation_id, :role, :message_inference_request_id).compact
              options[:update_where] = scope.keys.to_h { |key| [Sequel[model.table_name][key], Sequel[:excluded][key]] } unless scope.empty?
              model.dataset.insert_conflict(**options).insert(attrs.merge(uuid: uuid))
              result = model[uuid: uuid]&.values
              cache_record(result)
              result
            end

            def invalidate(id: nil, uuid: nil, **)
              cache_delete("ledger:msg:id:#{id}") if id && cache_available?
              cache_delete("ledger:msg:uuid:#{uuid}") if uuid && cache_available?
              { result: :ok }
            end

            def cache_available?
              Legion::Cache.respond_to?(:connected?) && cache_connected?
            end

            private

            def by_id(id)
              if cache_available?
                cached = cache_get("ledger:msg:id:#{id}")
                return cached if cached && Legion::Extensions::Llm::Ledger::Runners::Conversations.fetch(id: cached[:conversation_id])
              end

              record = Legion::Data::Models::LLM::Message[id]
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def by_uuid(uuid)
              if cache_available?
                cached = cache_get("ledger:msg:uuid:#{uuid}")
                return cached if cached && Legion::Extensions::Llm::Ledger::Runners::Conversations.fetch(id: cached[:conversation_id])
              end

              record = Legion::Data::Models::LLM::Message.first(uuid: uuid)
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def cache_record(result)
              return unless cache_available? && result

              cache_set("ledger:msg:id:#{result[:id]}", result, ttl: CACHE_TTL)
              cache_set("ledger:msg:uuid:#{result[:uuid]}", result, ttl: CACHE_TTL)
            end

            # rubocop:enable Legion/Extension/RunnerReturnHash
          end
        end
      end
    end
  end
end
