# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'digest'
require 'legion/cache'
require 'legion/json/helper'
require 'legion/settings/helper'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Helpers
          # Only resume a bounded scan. The next pass rechecks eligibility and
          # ownership from the current models, even when Cache survives restart.
          class SweepWindow
            include Legion::Cache::Helper
            include Legion::JSON::Helper
            include Legion::Settings::Helper

            POSITIONS = {
              retention: Concurrent::AtomicReference.new,
              metering:  Concurrent::AtomicReference.new,
              tools:     Concurrent::AtomicReference.new
            }.freeze
            private_constant :POSITIONS

            def self.open(model:, kind:, **)
              slot = POSITIONS.fetch(kind)
              new(model: model, kind: kind, slot: slot)
            end

            attr_reader :position, :ceiling, :batch_size, :since

            # Discovery can register the shared LLM parent before this helper runs.
            def segments(**) = %i[llm ledger]

            def initialize(model:, kind:, slot:, **)
              @database = model.db
              @slot = slot
              @previous = slot.get
              source = @database.opts.values_at(:adapter, :host, :port, :database, :search_path)
              @key = "ledger:window:#{kind}:#{Digest::SHA256.hexdigest(json_dump(source))}"
              @position = if @previous && @previous.fetch(:database).equal?(@database)
                            @previous.fetch(:position)
                          elsif cache_connected?
                            cache_get(@key)
                          end
              @position = {} unless valid_position?
              plan_reconciliation unless kind == :retention
              @ceiling = @position[:ceiling] || model.max(:id) || 0
            end

            def finish(next_id:, **details)
              return unless next_id || !position.empty?

              details[:opened] = @opened if @opened
              following = next_id ? details.merge(next_id: next_id, ceiling: ceiling).freeze : {}
              @database.after_commit(savepoint: true) do
                # An earlier, slower pass must not replace a newer local position.
                next unless @slot.compare_and_set(@previous, { database: @database, position: following }.freeze)
                next unless cache_connected?

                next_id ? cache_set(@key, following) : cache_delete(@key)
              end
            end

            private

            # Bound work by both time and row count without letting a moving
            # cutoff expire later pages while this pass is still in progress.
            def plan_reconciliation
              policy = settings[:reconciliation]
              raise ArgumentError, 'Ledger reconciliation settings must be a hash' unless policy.is_a?(Hash)

              @batch_size = policy[:batch_size]
              age = policy[:lookback_seconds]
              unless batch_size.is_a?(Integer) && batch_size.positive? && age.is_a?(Integer) && age.positive?
                raise ArgumentError, 'Ledger reconciliation batch_size and lookback_seconds must be positive integers'
              end

              now = Time.now.utc
              @opened = [position.fetch(:opened, now.to_i), now.to_i].min
              @since = Time.at(@opened).utc - age
            end

            def valid_position?
              return false unless @position.is_a?(Hash) && @position.key?(:next_id) && @position.key?(:ceiling)

              @position.values.all? { |value| value.is_a?(Integer) && value.positive? } &&
                @position[:next_id] <= @position[:ceiling]
            end
          end
        end
      end
    end
  end
end
