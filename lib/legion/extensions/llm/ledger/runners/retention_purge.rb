# frozen_string_literal: true

require 'legion/extensions/llm/ledger/runners/conversations'
require 'legion/extensions/llm/ledger/runners/messages'
require 'legion/extensions/llm/ledger/runners/requests'
require 'legion/extensions/llm/ledger/runners/responses'
require 'legion/extensions/llm/ledger/runners/metrics'
require 'legion/extensions/llm/ledger/runners/route_attempts'
require 'legion/extensions/llm/ledger/runners/context_accounting_events'
require 'legion/extensions/llm/ledger/helpers/retention_batch'
require 'legion/extensions/llm/ledger/helpers/sweep_window'
require 'legion/logging/helper'
require 'legion/extensions/llm/ledger/settings'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Runners
          module RetentionPurge
            extend Legion::Extensions::Llm::Ledger::Helpers::Common
            extend self
            extend Legion::Logging::Helper
            extend Legion::Settings::Helper

            def purge_expired(**)
              started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
              deleted = 0
              deferred = 0
              reasons = Hash.new(0)
              policy = settings.fetch(:retention)
              size = purge_limit(policy: policy, key: :purge_batch_size, maximum: 500)
              batches = purge_limit(policy: policy, key: :purge_max_batches, maximum: 1_000)
              limit = purge_limit(policy: policy, key: :purge_max_children, maximum: 25_000)
              cutoff = Time.now.utc
              expired = Legion::Data::Models::LLM::Conversation.where { expires_at <= cutoff }
              # The original fallback has no per-request expiry evidence.
              mixed = expired.where(uuid: 'default-conversation').get(:id)
              if mixed
                deferred += 1
                reasons[:mixed_fallback] += 1
              end
              expired = expired.exclude(uuid: 'default-conversation')
              window = Legion::Extensions::Llm::Ledger::Helpers::SweepWindow.open(model: Legion::Data::Models::LLM::Conversation, kind: :retention)
              expired = expired.where(Sequel[:id] <= window.ceiling)
              anchor = window.position[:next_id]
              first = expired.where(id: anchor).select(:id, :expires_at).naked.first if anchor
              cursor = first && { id: first.fetch(:id) - 1, expires_at: first.fetch(:expires_at) }

              batches.times do
                page, count = purge_batch(expired: expired, size: size, limit: limit, cursor: cursor)
                deleted += count
                deferred += page.deferred
                page.reasons.each { |reason, total| reasons[reason] += total }
                cursor = page.last
                break unless cursor
              end

              if cursor && (anchor || deferred > reasons[:mixed_fallback])
                following = after_owner(expired: expired, cursor: cursor).order(:expires_at, :id).get(:id)
              end
              window.finish(next_id: following)

              elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
              summary = "[ledger] operation=retention_purge deleted=#{deleted} deferred=#{deferred} batch_size=#{size} elapsed_ms=#{elapsed.round(2)}"
              if deferred.positive?
                reasons.each { |reason, total| log.warn("#{summary} reason=#{reason} limit=#{limit} held=#{total}") }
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

            def after_owner(expired:, cursor:, **)
              stamp = cursor.fetch(:expires_at)
              expired.where((Sequel[:expires_at] > stamp) | (Sequel.expr(expires_at: stamp) & (Sequel[:id] > cursor.fetch(:id))))
            end

            # Scope the identity projection and mutation to one transaction.
            # A PostgreSQL FK writer holding the owner skips this page.
            def purge_batch(expired:, size:, limit:, cursor:)
              db = expired.db
              options = db.database_type == :sqlite ? { mode: :immediate } : {}
              db.transaction(savepoint: true, **options) do
                page = expired.order(:expires_at, :id).select(:id, :uuid, :expires_at).naked.limit(size + 1)
                page = after_owner(expired: page, cursor: cursor) if cursor
                page = page.for_update.skip_locked if page.supports_skip_locked?
                batch = Legion::Extensions::Llm::Ledger::Helpers::RetentionBatch.new(limit: limit)
                batch.select(candidates: page.all, size: size)
                rows = remove_expired(expired: expired, batch: batch)
                unless rows.empty?
                  retired = batch.retired(rows: rows)
                  db.after_commit(savepoint: true) { invalidate_deleted(rows: retired) }
                end
                [batch, rows.size]
              end
            end

            def remove_expired(expired:, batch:)
              owners = batch.owners
              if owners.empty?
                []
              elsif expired.supports_returning?(:delete) && expired.db.database_type != :mysql
                keys = owners.map { |row| row.values_at(:id, :uuid, :expires_at) }
                scope = expired.where(%i[id uuid expires_at] => keys)
                detached = batch.detach_tool_links(expired: scope) if expired.db.database_type == :postgres
                removed = scope.returning(:id, :uuid).delete
                raise Sequel::Error, 'Ledger retained an owner with detached tool links' if detached && !(detached - removed.map { |row| row[:id] }).empty?

                removed
              else
                owners.select { |owner| expired.where(owner).delete.positive? }
              end
            end

            def invalidate_deleted(rows:)
              rows.each do |row|
                Legion::Extensions::Llm::Ledger::Runners::Conversations.invalidate(id: row[:id], uuid: row[:uuid])
                row.fetch(:messages).each do |message|
                  Legion::Extensions::Llm::Ledger::Runners::Messages.invalidate(id: message[:id], uuid: message[:uuid])
                end
                row.fetch(:requests).each do |request|
                  Legion::Extensions::Llm::Ledger::Runners::Requests.invalidate(id: request[:id], uuid: request[:uuid], ref: request[:request_ref])
                end
                row.fetch(:route_attempts).each do |attempt|
                  Legion::Extensions::Llm::Ledger::Runners::RouteAttempts.invalidate(id: attempt[:id], uuid: attempt[:uuid])
                end
                row.fetch(:context_events).each do |event|
                  Legion::Extensions::Llm::Ledger::Runners::ContextAccountingEvents.invalidate(id: event[:id], uuid: event[:uuid])
                end
                row.fetch(:responses).each do |response|
                  Legion::Extensions::Llm::Ledger::Runners::Responses.invalidate(id: response[:id], uuid: response[:uuid],
                                                                                 request_id: response[:message_inference_request_id])
                end
                row.fetch(:metrics).each do |metric|
                  Legion::Extensions::Llm::Ledger::Runners::Metrics.invalidate(id: metric[:id], uuid: metric[:uuid],
                                                                               request_id: metric[:message_inference_request_id])
                end
              end
            end
          end
        end
      end
    end
  end
end
