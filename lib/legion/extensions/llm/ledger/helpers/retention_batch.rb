# frozen_string_literal: true

module Legion
  module Extensions
    module Llm
      module Ledger
        module Helpers
          # The graph is specific to the Ledger foreign keys. Only the rows
          # needed for cache retirement survive the transaction.
          class RetentionBatch
            attr_reader :owners, :deferred, :last, :reasons

            def initialize(limit:, **)
              # Data binds the shared models after migrations. The standalone
              # runner may be required earlier by task discovery.
              require 'legion/data/models/llm/conversation_compaction'
              require 'legion/data/models/llm/context_accounting_event'
              require 'legion/data/models/llm/route_attempt'
              require 'legion/data/models/llm/tool_call'
              require 'legion/data/models/llm/tool_call_attempt'
              require 'legion/data/models/llm/policy_evaluation'
              require 'legion/data/models/llm/security_event'
              @limit = limit
              @remaining = limit
              @owners = []
              @deferred = 0
              @aliases = {}
              @reasons = Hash.new(0)
            end

            def select(candidates:, size:, **)
              page = candidates.first(size)
              if page.size > 1
                keys = project(ids: page.map { |row| row.fetch(:id) }, trial: true)
                if keys.is_a?(Hash)
                  @aliases = keys
                  @owners = page
                  @last = page.last
                  return self
                end
              end

              # Narrow an exceptional page without dropping a smaller owner
              # behind the first deferred graph.
              candidates.each do |owner|
                break if @owners.size == size

                keys = project(ids: [owner.fetch(:id)])
                if keys.is_a?(Hash)
                  @aliases.merge!(keys)
                  @owners << owner
                  @remaining = @allowance
                elsif @remaining == @limit
                  @reasons[keys] += 1
                  @deferred += 1
                  # An oversized graph must not allow every parent on this
                  # page to consume a fresh probe allowance.
                  @remaining = 0
                else
                  # Retry with a full allowance in the next batch. The cursor
                  # must not pass an owner merely because its peers ran first.
                  break
                end
                @last = owner
              end
              self
            end

            def retired(rows:, **)
              rows.map { |row| row.merge(@aliases.fetch(row.fetch(:id))) }
            end

            # PostgreSQL can run the message or owner SET NULL before the
            # response cascade. The three nullable edges must belong to the
            # locked graph, and its owner must still qualify for deletion.
            def detach_tool_links(expired:, **)
              links = @aliases.select { |_, entry| entry.key?(:tool_links) }
              return [] if links.empty?

              owners = expired.where(id: links.keys).select_map(:id)
              ids = owners.flat_map { |id| links.fetch(id).fetch(:tool_links) }
              unless ids.empty?
                changed = Legion::Data::Models::LLM::ToolCall.where(id: ids).update(
                  conversation_id: nil, requested_by_message_id: nil, result_message_id: nil
                )
                raise Sequel::Error, 'Ledger tool links changed during retention' unless changed == ids.size
              end
              owners
            end

            private

            def project(ids:, trial: false, **)
              @allowance = @remaining
              db = Legion::Data::Models::LLM::Conversation.db
              return catch(:hold) { capture(ids: ids) } unless trial && db.supports_savepoints?

              # Roll back locks from an oversized or contended trial before
              # narrowing it. No owner or child is written during this probe.
              result = nil
              db.transaction(savepoint: true) do
                result = catch(:hold) { capture(ids: ids) }
                raise Sequel::Rollback unless result.is_a?(Hash)
              end
              result
            end

            def collect(model:, filter:, columns: [], **)
              rows = model.where(filter).select(:id, *columns).naked.limit(@allowance + 1)
              if rows.supports_skip_locked?
                # A locked child must never disappear from the budget. Count
                # through the same bounded subquery, then require every key.
                expected = rows.count
                throw :hold, :purge_max_children if expected > @allowance
                return [] if expected.zero?

                rows = rows.for_update.skip_locked
              end
              result = rows.all
              throw :hold, :child_locked if expected && expected != result.size
              throw :hold, :purge_max_children if result.size > @allowance

              @allowance -= result.size
              result
            end

            def capture(ids:, **)
              by_owner = { conversation_id: ids }
              requests = collect(model: Legion::Data::Models::LLM::MessageInferenceRequest, filter: by_owner, columns: %i[uuid conversation_id request_ref])
              messages = collect(model: Legion::Data::Models::LLM::Message, filter: by_owner, columns: %i[uuid conversation_id])
              collect(model: Legion::Data::Models::LLM::ConversationCompaction, filter: by_owner)

              by_request = { message_inference_request_id: requests.map { |row| row.fetch(:id) } }
              aliases = ids.to_h { |id| [id, { requests: [], messages: [], responses: [], metrics: [], route_attempts: [], context_events: [] }] }
              parents = requests.to_h { |row| [row.fetch(:id), aliases.fetch(row.fetch(:conversation_id))] }
              responses, metrics, tools, attempts = descendants(by_request: by_request, parents: parents)
              references(ids: ids, requests: requests, messages: messages, responses: responses,
                         metrics: metrics, tools: tools, attempts: attempts)
              requests.each { |row| parents.fetch(row[:id])[:requests] << row }
              messages.each { |row| aliases.fetch(row[:conversation_id])[:messages] << row }
              responses.each { |row| parents.fetch(row[:message_inference_request_id])[:responses] << row }
              metrics.each { |row| parents.fetch(row[:message_inference_request_id])[:metrics] << row }
              register_tool_links(aliases: aliases, parents: parents, tools: tools, responses: responses, messages: messages) unless tools.empty?
              aliases
            end

            def register_tool_links(aliases:, parents:, tools:, responses:, messages:, **)
              owners = responses.to_h { |row| [row.fetch(:id), parents.fetch(row.fetch(:message_inference_request_id))] }
              message_owners = messages.to_h { |row| [row.fetch(:id), aliases.fetch(row.fetch(:conversation_id))] }
              tools.each do |tool|
                refs = tool.values_at(:requested_by_message_id, :result_message_id).compact
                next unless tool[:conversation_id] || !refs.empty?

                owner = owners.fetch(tool.fetch(:message_inference_response_id))
                throw :hold, :external_reference if tool[:conversation_id] && !owner.equal?(aliases[tool[:conversation_id]])
                throw :hold, :external_reference unless refs.all? { |ref| owner.equal?(message_owners[ref]) }

                (owner[:tool_links] ||= []) << tool.fetch(:id)
              end
            end

            def descendants(by_request:, parents:, **)
              return [[], [], [], []] if by_request.fetch(:message_inference_request_id).empty?

              columns = %i[uuid message_inference_request_id]
              responses = collect(model: Legion::Data::Models::LLM::MessageInferenceResponse, filter: by_request, columns: columns)
              metrics = collect(model: Legion::Data::Models::LLM::MessageInferenceMetric, filter: by_request, columns: columns)
              routes = collect(model: Legion::Data::Models::LLM::RouteAttempt, filter: by_request, columns: columns)
              events = collect(model: Legion::Data::Models::LLM::ContextAccountingEvent, filter: by_request, columns: columns)
              routes.each { |row| parents.fetch(row[:message_inference_request_id])[:route_attempts] << row }
              events.each { |row| parents.fetch(row[:message_inference_request_id])[:context_events] << row }
              return [responses, metrics, [], []] if responses.empty?

              tools = collect(model: Legion::Data::Models::LLM::ToolCall, filter: { message_inference_response_id: responses.map { |row| row[:id] } },
                              columns: %i[conversation_id message_inference_response_id requested_by_message_id result_message_id])
              return [responses, metrics, tools, []] if tools.empty?

              attempts = collect(model: Legion::Data::Models::LLM::ToolCallAttempt, filter: { tool_call_id: tools.map { |row| row[:id] } })
              [responses, metrics, tools, attempts]
            end

            # Cross-owner edges are not permission to change an active session.
            # Count surviving audit references because SET NULL is work too.
            def references(ids:, requests:, messages:, responses:, metrics:, tools:, attempts:, **)
              request_ids = requests.map { |row| row[:id] }
              message_ids = messages.map { |row| row[:id] }
              response_ids = responses.map { |row| row[:id] }
              tool_ids = tools.map { |row| row[:id] }
              account = { conversation_id: ids, message_inference_request_id: request_ids, message_inference_response_id: response_ids }
              collect(model: Legion::Data::Models::LLM::PolicyEvaluation, filter: any_reference(fields: account))
              security = account.merge(tool_call_id: tool_ids, tool_call_attempt_id: attempts.map { |row| row[:id] })
              collect(model: Legion::Data::Models::LLM::SecurityEvent, filter: any_reference(fields: security))

              # The FK target rows are already protected. One existence query
              # checks surviving, independent rows without locking them.
              external = [
                reference(model: Legion::Data::Models::LLM::Message.exclude(conversation_id: ids),
                          parent_message_id: message_ids, message_inference_request_id: request_ids,
                          message_inference_response_id: response_ids, tool_call_id: tool_ids),
                reference(model: Legion::Data::Models::LLM::MessageInferenceRequest.exclude(conversation_id: ids),
                          latest_message_id: message_ids, parent_request_id: request_ids),
                reference(model:               Legion::Data::Models::LLM::MessageInferenceResponse.exclude(message_inference_request_id: request_ids),
                          response_message_id: message_ids),
                reference(model: Legion::Data::Models::LLM::ToolCall.exclude(id: tool_ids), conversation_id: ids,
                          requested_by_message_id: message_ids, result_message_id: message_ids),
                reference(model: Legion::Data::Models::LLM::ConversationCompaction.exclude(conversation_id: ids),
                          triggered_by_message_inference_request_id: request_ids, replaces_message_from_id: message_ids,
                          replaces_message_to_id: message_ids),
                reference(model:                         Legion::Data::Models::LLM::MessageInferenceMetric.exclude(message_inference_request_id: request_ids),
                          message_inference_response_id: response_ids),
                reference(model:                         Legion::Data::Models::LLM::RouteAttempt.exclude(message_inference_request_id: request_ids),
                          message_inference_response_id: response_ids),
                reference(model: Legion::Data::Models::LLM::ContextAccountingEvent.exclude(message_inference_request_id: request_ids),
                          message_inference_response_id: response_ids, message_inference_metric_id: metrics.map { |row| row[:id] })
              ].compact
              throw :hold, :external_reference if Legion::Data::Models::LLM::Conversation.where(id: ids).where(Sequel.|(*external)).get(:id)
            end

            def reference(model:, **fields)
              model.where(any_reference(fields: fields)).select(:id).exists unless fields.values.all?(&:empty?)
            end

            def any_reference(fields:, **)
              Sequel.|(*fields.filter_map { |key, ids| Sequel.expr(key => ids) unless ids.empty? })
            end
          end
        end
      end
    end
  end
end
