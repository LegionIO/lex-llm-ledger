# frozen_string_literal: true

require 'legion/logging'
require 'legion/data/model'
require 'legion/cache'
require 'legion/extensions/llm/ledger/settings'
require 'legion/extensions/llm/ledger/runners/conversations'
require_relative '../helpers/upsert'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Runners
          module Messages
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
              cache_delete("ledger:msg:id:#{id}") if id && cache_connected?
              cache_delete("ledger:msg:uuid:#{uuid}") if uuid && cache_connected?
              { result: :ok }
            end

            private

            def by_id(id)
              if cache_connected?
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
              if cache_connected?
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
              return unless cache_connected? && result

              ttl = settings[:cache_ttl][:messages]
              cache_set("ledger:msg:id:#{result[:id]}", result, ttl: ttl)
              cache_set("ledger:msg:uuid:#{result[:uuid]}", result, ttl: ttl)
            end

            # rubocop:enable Legion/Extension/RunnerReturnHash
          end
        end
      end
    end
  end
end
