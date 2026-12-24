# frozen_string_literal: true

require 'digest'
require 'time'
require 'legion/json'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Helpers
          module Common
            extend self
            include Legion::JSON::Helper

            # A direct Ledger call can precede discovery of the child extension.
            def segments(**) = %i[llm ledger]

            # Accept the paired HTTP envelope without changing the public
            # request or mutating client or older publication shapes.
            def self.execution_context(body:, context:, **)
              execution = context[:exchange_id]
              return context unless execution.is_a?(String) && execution.match?(/\Aexch_[0-9a-f]{24}\z/) && execution == body[:exchange_id]
              return context unless body[:request_id].is_a?(String) && context[:request_id] == body[:request_id]

              context.merge(request_id: execution)
            end

            # Keep client lookups out of the cache and write path. A new
            # execution can make a formerly unique client ID ambiguous.
            def self.unique_request(request_ref:, **)
              ref = request_ref.to_s
              return if ref.strip.empty? || ref.include?("\0")

              model = Legion::Data::Models::LLM::MessageInferenceRequest
              table = Sequel[model.table_name]
              uuid = stable_uuid(ref)
              owner = Legion::Data::Models::LLM::Conversation.where(id: table[:conversation_id], access_scope: 'global')
                                                             .where(Sequel.|({ expires_at: nil }, Sequel[:expires_at] > Time.now.utc))
              external = client_ref_match(table: table, ref: ref)
              rows = model.where(request_ref: ref).or(uuid: uuid).or(Sequel.&(external, { access_scope: 'global' }, owner.select(1).exists))
                          .select(:id, :uuid, :request_ref, :correlation_ref, :correlation_id, :exchange_ref).limit(2).naked.all
              return unless rows.one?

              row = rows.first
              client = row[:correlation_ref] == ref && row[:exchange_ref] == row[:request_ref] && row[:correlation_id] != ref
              { id: row[:id] } if client || row[:request_ref] == ref || row[:uuid] == uuid
            end

            # Older publishers copied the same trace into both correlation
            # fields. A trace by itself never identifies a client request.
            def self.client_ref_match(table:, ref:, **)
              Sequel.&({ table[:correlation_ref] => ref, table[:exchange_ref] => table[:request_ref] },
                       Sequel.|({ table[:correlation_id] => nil }, Sequel.~(table[:correlation_id] => ref)))
            end

            # Expired aliases and old ID-only values cannot establish that an
            # owner still exists. A cache miss falls back to the named model.
            def self.current_conversation?(record:, **)
              return false unless record.is_a?(Hash) && record[:id].is_a?(Integer) && record.key?(:expires_at)

              expires = record[:expires_at]
              return true if expires.nil?

              instant = expires.is_a?(String) ? Time.parse(expires) : expires.to_time
              # Data 077 stores a wall clock without a zone. Sequel may
              # attach the machine offset on read. A cache hit must be
              # current by both that UTC wall clock and the actual instant.
              now = Time.now.utc
              instant > now && instant + instant.utc_offset > now
            end

            private

            def stable_uuid(value)
              raw = value.to_s
              return raw if raw.length <= 36

              deterministic_uuid(raw)
            end

            def deterministic_uuid(value)
              hex = Digest::SHA256.hexdigest(value.to_s)[0, 32]
              "#{hex[0, 8]}-#{hex[8, 4]}-#{hex[12, 4]}-#{hex[16, 4]}-#{hex[20, 12]}"
            end

            def sha256_ref(value)
              return nil if value.nil?

              raw = value.is_a?(String) ? value : json_dump(value)
              Digest::SHA256.hexdigest(raw)[0, 64]
            end

            def present?(value)
              !value.nil? && !(value.respond_to?(:empty?) && value.empty?)
            end
          end
        end
      end
    end
  end
end
