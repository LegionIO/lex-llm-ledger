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
              deferred = 0
              policy = settings.fetch(:retention)
              size = purge_limit(policy: policy, key: :purge_batch_size, maximum: 500)
              batches = purge_limit(policy: policy, key: :purge_max_batches, maximum: 1_000)
              cached = Legion::Extensions::Llm::Ledger::Runners::Conversations.cache_available?
              cutoff = Time.now.utc
              expired = Legion::Data::Models::LLM::Conversation.where { expires_at <= cutoff }
              if expired.db.database_type == :postgres
                limit = purge_limit(policy: policy, key: :purge_max_children, maximum: 25_000)
                window = purge_window(expired: expired, size: size, limit: limit)
              end
              cursor = nil
              batches.times do
                before = deleted
                eligible = expired
                if window
                  selected, skipped, cursor = purge_candidates(window: window, cursor: cursor, size: size, limit: limit)
                  break unless cursor

                  deferred += skipped
                  next if selected.empty?

                  eligible = expired.where(%i[id uuid expires_at] => selected)
                end
                purge_batch(expired: eligible, size: size) do |rows|
                  deleted += rows.size
                  invalidate_deleted(db: expired.db, rows: rows) if cached && !rows.empty?
                end
                break if !window && deleted - before < size
              end

              elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
              summary = "[ledger] operation=retention_purge deleted=#{deleted} deferred=#{deferred} batch_size=#{size} elapsed_ms=#{elapsed.round(2)}"
              if deferred.positive?
                log.warn("#{summary} reason=purge_max_children limit=#{limit}")
              elsif deleted.positive?
                log.info(summary)
              end
              { result: :ok, deleted: deleted, deferred: deferred }
            rescue Sequel::Error => e
              handle_exception(e, level: :error, handled: true, operation: 'retention_purge', deleted: deleted, deferred: deferred)
              { result: :error, deleted: deleted, deferred: deferred, error: e.message }
            end

            private

            def purge_limit(policy:, key:, maximum:)
              value = policy.fetch(key)
              unless value.is_a?(Integer) && value.between?(1, maximum)
                raise ArgumentError, "extensions.llm.ledger.retention.#{key} must be an integer between 1 and #{maximum}"
              end

              value
            end

            # Count only up to the budget plus one on each indexed cascade.
            # A single conversation can own millions of inference requests.
            def purge_window(expired:, size:, limit:)
              owner = Sequel[Legion::Data::Models::LLM::Conversation.table_name][:id]
              children = [
                Legion::Data::Models::LLM::MessageInferenceRequest,
                Legion::Data::Models::LLM::Message,
                Legion::Data::Models::LLM::ConversationCompaction
              ]
              counts = children.map do |child|
                child.where(conversation_id: owner).select(:conversation_id).limit(limit + 1)
                     .from_self.select(Sequel.function(:count, :conversation_id))
              end
              expired.order(:expires_at, :id).select(:id, :uuid, :expires_at, Sequel.+(*counts).as(:children)).naked.limit(size + 1)
            end

            def purge_candidates(window:, cursor:, size:, limit:)
              if cursor
                stamp = cursor.fetch(:expires_at)
                window = window.where((Sequel[:expires_at] > stamp) | (Sequel.expr(expires_at: stamp) & (Sequel[:id] > cursor.fetch(:id))))
              end
              selected = []
              deferred = 0
              remaining = limit
              last = nil
              window.all.each do |row|
                count = row.fetch(:children)
                if count > limit
                  break if selected.size == size

                  deferred += 1
                elsif count <= remaining
                  selected << row.values_at(:id, :uuid, :expires_at)
                  # One extra candidate can replace a locked row. Do not advance
                  # past it until the next page if it survives the delete.
                  break if selected.size > size

                  remaining -= count
                else
                  break
                end
                last = row
              end
              [selected, deferred, last]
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
