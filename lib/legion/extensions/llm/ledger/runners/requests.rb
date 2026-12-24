# frozen_string_literal: true

require 'digest'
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
          module Requests
            extend Legion::Extensions::Llm::Ledger::Helpers::Common
            extend self
            extend Legion::Logging::Helper
            extend Legion::Cache::Helper
            extend Legion::Settings::Helper

            OWNER_FIELDS = %i[exchange_ref caller_principal_id caller_identity_id identity_canonical_name request_content_hash].freeze
            private_constant :OWNER_FIELDS

            # rubocop:disable Legion/Extension/RunnerReturnHash

            def fetch(id: nil, uuid: nil, ref: nil, **)
              return by_id(id) if id
              return by_uuid(uuid) if uuid
              return by_ref(ref) if ref

              nil
            end

            def find_or_create(uuid:, attrs: {}, **)
              model = Legion::Data::Models::LLM::MessageInferenceRequest
              options = Legion::Extensions::Llm::Ledger::Helpers::Upsert.upsert_conflict_opts(db: model.db, table: model.table_name, attrs: attrs)
              # A worker for a different owner cannot coalesce payload into
              # the winning request before its identity has been reconciled.
              if attrs.key?(:conversation_id)
                stored = Sequel[model.table_name]
                owner = { stored[:conversation_id] => Sequel[:excluded][:conversation_id] }
                checks = OWNER_FIELDS.filter_map do |key|
                  next if attrs[key].to_s.empty?

                  Sequel.|({ stored[key] => nil }, { stored[key] => Sequel[:excluded][key] })
                end
                options[:update_where] = Sequel.&(owner, *checks)
              end
              model.dataset.insert_conflict(**options).insert(attrs.merge(uuid: uuid))
              result = model[uuid: uuid]&.values
              cache_record(result)
              result
            end

            def enrich(record:, updates:, **)
              return record if updates.nil? || updates.empty?

              identity = { id: record.fetch(:id), uuid: record.fetch(:uuid), conversation_id: record.fetch(:conversation_id) }
              target = Legion::Data::Models::LLM::MessageInferenceRequest.where(identity)
              # Two consumers can both observe a sparse meter before either
              # fills it. Only the first matching claim may supply missing facts.
              updates.slice(*OWNER_FIELDS, :latest_message_id, :parent_request_id).each do |key, value|
                target = target.where(Sequel.|({ key => nil }, { key => value }))
              end
              if target.update(updates).zero?
                invalidate(id: record[:id], uuid: record[:uuid], ref: record[:request_ref])
                # Some adapters report zero for an unchanged row. It is
                # safe only if that exact row already contains this update.
                current = target.naked.first
                return current if current && updates.all? { |column, value| current[column] == value }

                raise Sequel::NoMatchingRow, 'Ledger requests changed before enrichment'
              end
              invalidate(id: record[:id], uuid: record[:uuid], ref: record[:request_ref])
              record.merge(updates)
            end

            def invalidate(id: nil, uuid: nil, ref: nil, **)
              cache_delete("ledger:req:id:#{id}") if id && cache_connected?
              cache_delete("ledger:req:uuid:#{uuid}") if uuid && cache_connected?
              cache_delete("ledger:req:ref:#{ref}") if ref && cache_connected?
              { result: :ok }
            end

            private

            def by_id(id)
              if cache_connected?
                cached = cache_get("ledger:req:id:#{id}")
                return cached if cached && Legion::Extensions::Llm::Ledger::Runners::Conversations.fetch(id: cached[:conversation_id])
              end

              record = Legion::Data::Models::LLM::MessageInferenceRequest[id]
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def by_uuid(uuid)
              if cache_connected?
                cached = cache_get("ledger:req:uuid:#{uuid}")
                return cached if cached && Legion::Extensions::Llm::Ledger::Runners::Conversations.fetch(id: cached[:conversation_id])
              end

              record = Legion::Data::Models::LLM::MessageInferenceRequest.first(uuid: uuid)
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def by_ref(ref)
              if cache_connected?
                cached = cache_get("ledger:req:ref:#{ref}")
                return cached if cached && Legion::Extensions::Llm::Ledger::Runners::Conversations.fetch(id: cached[:conversation_id])
              end

              record = Legion::Data::Models::LLM::MessageInferenceRequest.first(request_ref: ref) ||
                       Legion::Data::Models::LLM::MessageInferenceRequest.first(uuid: stable_uuid(ref))
              return nil unless record

              result = record.values
              cache_record(result)
              result
            end

            def stable_uuid(value)
              raw = value.to_s
              return raw if raw.length <= 36

              hex = Digest::SHA256.hexdigest(raw)[0, 32]
              "#{hex[0, 8]}-#{hex[8, 4]}-#{hex[12, 4]}-#{hex[16, 4]}-#{hex[20, 12]}"
            end

            def cache_record(result)
              return unless cache_connected? && result

              ttl = settings[:cache_ttl][:requests]
              cache_set("ledger:req:id:#{result[:id]}", result, ttl: ttl)
              cache_set("ledger:req:uuid:#{result[:uuid]}", result, ttl: ttl)
              cache_set("ledger:req:ref:#{result[:request_ref]}", result, ttl: ttl) if result[:request_ref]
            end

            # rubocop:enable Legion/Extension/RunnerReturnHash
          end
        end
      end
    end
  end
end
