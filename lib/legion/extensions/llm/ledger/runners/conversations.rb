# frozen_string_literal: true

require 'digest'
require 'legion/extensions/llm/ledger/helpers/common'
require 'legion/logging'
require 'legion/data/model'
require 'legion/cache'
require 'legion/extensions/llm/ledger/settings'
require_relative '../helpers/upsert'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Runners
          module Conversations
            extend Legion::Extensions::Llm::Ledger::Helpers::Common
            extend self
            extend Legion::Logging::Helper
            extend Legion::Cache::Helper
            extend Legion::Settings::Helper

            # rubocop:disable Legion/Extension/RunnerReturnHash

            def fetch(id: nil, uuid: nil, ref: nil, **)
              return by_id(id) if id
              return by_uuid(uuid) if uuid
              return by_ref(ref) if ref

              nil
            end

            def find_or_create(uuid:, attrs: {}, **)
              # Cache/read-first fast path: the 2nd..Nth message in a conversation
              # must NOT write. Only fall through to the coalescing upsert on a
              # genuine miss.
              existing = by_uuid(uuid)
              return existing if existing

              model = Legion::Data::Models::LLM::Conversation
              model.dataset
                   .insert_conflict(**Legion::Extensions::Llm::Ledger::Helpers::Upsert.upsert_conflict_opts(db: model.db, table: model.table_name,
                                                                                                            attrs: attrs))
                   .insert(attrs.merge(uuid: uuid))
              result = model[uuid: uuid]&.values
              cache_record(result)
              result
            end

            def invalidate(id: nil, uuid: nil, **)
              cache_delete("ledger:conv:id:#{id}") if id && cache_connected?
              cache_delete("ledger:conv:uuid:#{uuid}") if uuid && cache_connected?
              { result: :ok }
            end

            private

            def by_id(id)
              if cache_connected?
                cached = cache_get("ledger:conv:id:#{id}")
                return cached if Legion::Extensions::Llm::Ledger::Helpers::Common.current_conversation?(record: cached)
              end

              record = Legion::Data::Models::LLM::Conversation[id]
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def by_uuid(uuid)
              if cache_connected?
                cached = cache_get("ledger:conv:uuid:#{uuid}")
                return cached if Legion::Extensions::Llm::Ledger::Helpers::Common.current_conversation?(record: cached)
              end

              record = Legion::Data::Models::LLM::Conversation.first(uuid: uuid)
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def by_ref(ref)
              derived = stable_uuid(ref)
              record = by_uuid(derived)
              return record if record

              # ref may already be a raw UUID string — try it directly when it
              # differs from the derived value (i.e. ref was <=36 chars and was
              # returned as-is, so derived == ref and we already tried it above)
              return nil if derived == ref.to_s

              by_uuid(ref.to_s)
            end

            def stable_uuid(value)
              raw = value.to_s
              return raw if raw.length <= 36

              hex = Digest::SHA256.hexdigest(raw)[0, 32]
              "#{hex[0, 8]}-#{hex[8, 4]}-#{hex[12, 4]}-#{hex[16, 4]}-#{hex[20, 12]}"
            end

            def cache_record(record)
              return unless cache_connected? && record

              ttl = settings[:cache_ttl][:conversations]
              cache_set("ledger:conv:id:#{record[:id]}", record, ttl: ttl)
              cache_set("ledger:conv:uuid:#{record[:uuid]}", record, ttl: ttl)
            end

            # rubocop:enable Legion/Extension/RunnerReturnHash
          end
        end
      end
    end
  end
end
