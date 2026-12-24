# frozen_string_literal: true

require 'legion/extensions/llm/ledger/runners/conversations'
require 'legion/logging/helper'
require 'legion/settings/helper'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Runners
          module RetentionPurge
            extend self
            extend Legion::Logging::Helper
            extend Legion::Settings::Helper

            def purge_expired(**)
              started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
              deleted = 0
              policy = settings.fetch(:retention)
              size = purge_limit(policy: policy, key: :purge_batch_size, maximum: 500)
              batches = purge_limit(policy: policy, key: :purge_max_batches, maximum: 1_000)
              cached = Legion::Extensions::Llm::Ledger::Runners::Conversations.cache_available?
              cutoff = Time.now.utc
              expired = Legion::Data::Models::LLM::Conversation.where { expires_at <= cutoff }
              batches.times do
                before = deleted
                purge_batch(expired: expired, size: size) do |rows|
                  deleted += rows.size
                  invalidate_deleted(db: expired.db, rows: rows) if cached && !rows.empty?
                end
                break if deleted - before < size
              end

              elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
              log.info("[ledger] operation=retention_purge deleted=#{deleted} batch_size=#{size} elapsed_ms=#{elapsed.round(2)}") if deleted.positive?
              { result: :ok, deleted: deleted }
            rescue Sequel::Error => e
              handle_exception(e, level: :error, handled: true, operation: 'retention_purge', deleted: deleted)
              { result: :error, deleted: deleted, error: e.message }
            end

            private

            def purge_limit(policy:, key:, maximum:)
              value = policy.fetch(key)
              unless value.is_a?(Integer) && value.between?(1, maximum)
                raise ArgumentError, "extensions.llm.ledger.retention.#{key} must be an integer between 1 and #{maximum}"
              end

              value
            end

            def purge_batch(expired:, size:)
              candidates = expired.order(:expires_at, :id).limit(size)
              if expired.supports_returning?(:delete) && expired.db.database_type != :mysql
                # Keep selection and deletion in one statement. Skip an active
                # PostgreSQL writer and retain the expiration predicate on DELETE.
                candidates = candidates.for_update.skip_locked if expired.db.database_type == :postgres && candidates.supports_skip_locked?
                yield expired.where(id: candidates.select(:id)).returning(:id, :uuid).delete
              else
                # Affected-row counts alone cannot identify a partially deleted
                # batch. Recheck each identity and its expiry on these adapters.
                candidates.select(:id, :uuid).naked.all.each do |row|
                  yield [row] if expired.where(row).delete.positive?
                end
              end
            end

            def invalidate_deleted(db:, rows:)
              clear = lambda do
                rows.each do |row|
                  Legion::Extensions::Llm::Ledger::Runners::Conversations.invalidate(id: row[:id], uuid: row[:uuid])
                end
              end
              db.in_transaction? ? db.after_commit(savepoint: true, &clear) : clear.call
            end
          end
        end
      end
    end
  end
end
