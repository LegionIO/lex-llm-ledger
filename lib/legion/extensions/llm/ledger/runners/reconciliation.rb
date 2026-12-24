# frozen_string_literal: true

require 'legion/logging'
require 'legion/extensions/llm/ledger/helpers/sweep_window'
require 'legion/extensions/llm/ledger/helpers/tool_link'
require 'legion/extensions/llm/ledger/helpers/common'
require 'legion/extensions/llm/ledger/runners/requests'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Runners
          module Reconciliation
            extend self
            extend Legion::Logging::Helper
            extend Legion::Extensions::Llm::Ledger::Helpers::Common

            def link_orphaned_tool_calls(**)
              model = Legion::Data::Models::LLM::ToolCall
              window = Legion::Extensions::Llm::Ledger::Helpers::SweepWindow.open(model: model, kind: :tools)
              pending = model.where(message_inference_response_id: nil)
                             .exclude(conversation_id: nil).exclude(provider_tool_call_ref: nil)
                             .select(:id, :uuid, :conversation_id, :provider_tool_call_ref, :tool_call_index,
                                     :access_scope, :identity_principal_id, :identity_id)
              orphans, following = pending_page(rows: pending, window: window)
              candidates, more = orphans.empty? ? [{}, nil] : request_page(orphans: orphans, window: window)
              linked = orphans.sum { |tool| repair_tool(tool: tool, candidates: candidates.fetch(tool[:conversation_id], [])).to_i }
              if more
                window.finish(next_id: orphans.first.id, through: orphans.last.id, **more)
              else
                window.finish(next_id: following)
              end
              log.info("[ledger] reconciliation: linked #{linked} orphaned tool calls") if linked.positive?
              { result: :ok, linked: linked }
            rescue Sequel::Error => e
              handle_exception(e, level: :error, handled: true, operation: 'reconciliation.tool_calls')
              { result: :error, error: e.message }
            end

            def link_metering_messages(**)
              model = Legion::Data::Models::LLM::MessageInferenceRequest
              window = Legion::Extensions::Llm::Ledger::Helpers::SweepWindow.open(model: model, kind: :metering)
              pending = model.where(latest_message_id: nil).exclude(request_ref: nil)
                             .select(:id, :uuid, :conversation_id, :request_ref, :access_scope, :caller_principal_id, :caller_identity_id)
              requests, following = pending_page(rows: pending, window: window)
              linked = requests.sum { |request| repair_message(request: request).to_i }
              window.finish(next_id: following)
              log.info("[ledger] reconciliation: linked #{linked} metering requests to messages") if linked.positive?
              { result: :ok, linked: linked }
            rescue Sequel::Error => e
              handle_exception(e, level: :error, handled: true, operation: 'reconciliation.metering_messages')
              { result: :error, error: e.message }
            end

            private

            def pending_page(rows:, window:, **)
              first = window.position.fetch(:next_id, 1)
              last = window.position.fetch(:through, window.ceiling)
              page = rows.where(id: first..last).where { inserted_at >= window.since }.order(:id).limit(window.batch_size + 1).all
              following = page.pop.id if page.size > window.batch_size
              following ||= last + 1 if last < window.ceiling
              [page, following]
            end

            # A busy conversation can itself have more requests than a page.
            # Finish that fixed interval before moving past these orphan IDs.
            def request_page(orphans:, window:, **)
              position = window.position
              model = Legion::Data::Models::LLM::MessageInferenceRequest
              ceiling = position[:request_ceiling] || model.max(:id) || 0
              rows = model.where(conversation_id: orphans.map(&:conversation_id).uniq, id: position.fetch(:request_id, 1)..ceiling)
                          .exclude(request_ref: nil).where { inserted_at >= window.since }
                          .select(:id, :uuid, :request_ref, :conversation_id, :access_scope, :caller_principal_id, :caller_identity_id)
                          .order(:id).limit(window.batch_size + 1).all
              more = { request_id: rows.pop.id, request_ceiling: ceiling } if rows.size > window.batch_size
              [rows.group_by(&:conversation_id), more]
            end

            def repair_tool(tool:, candidates:, **)
              index = tool[:tool_call_index] if tool[:tool_call_index].positive?
              request = candidates.find do |candidate|
                compatible?(candidate, tool) && tool[:uuid] == Legion::Extensions::Llm::Ledger::Helpers::ToolLink.uuid(
                  request_ref: candidate[:request_ref], tool_ref: tool[:provider_tool_call_ref], index: index
                )
              end
              return unless request && unique_request_owner?(request: request)

              responses = request.message_inference_responses_dataset.select(:id, :access_scope, :identity_id, :identity_principal_id).limit(2).all
              return unless responses.one? && compatible?(request, responses.first)
              return unless comparable?(tool[:identity_principal_id],
                                        responses.first[:identity_principal_id]) && comparable?(tool[:identity_id], responses.first[:identity_id])

              Legion::Extensions::Llm::Ledger::Helpers::ToolLink.link(
                row: tool.values, response_id: responses.first.id, conversation_id: request[:conversation_id], index: index,
                request: request.values, response: responses.first.values
              )
            end

            def repair_message(request:, **)
              return unless request[:conversation_id] && !request[:request_ref].to_s.strip.empty?

              uuid = stable_uuid("request-message:#{request[:request_ref]}")
              source = Legion::Data::Models::LLM::Message.where(conversation_id: request[:conversation_id], role: 'user', uuid: uuid)
              message = source.select(:id, :access_scope, :identity_principal_id, :identity_id, :message_inference_request_id).first
              return if message && message[:message_inference_request_id] && message[:message_inference_request_id] != request.id
              return unless message && compatible?(request, message) && unique_request_owner?(request: request)

              attach_message(request: request, source: source, message: message)
            end

            # Both sides may move after selection. Never attach by ID alone.
            def attach_message(request:, source:, message:, **)
              target = Legion::Data::Models::LLM::MessageInferenceRequest.where(request.values).where(latest_message_id: nil)
              target.where(source.where(message.values).select(1).exists).update(latest_message_id: message.id)
            ensure
              Legion::Extensions::Llm::Ledger::Runners::Requests.invalidate(id: request[:id], ref: request[:request_ref], uuid: request[:uuid])
            end

            def compatible?(request, target)
              request[:access_scope] == target[:access_scope] &&
                comparable?(request[:caller_principal_id], target[:identity_principal_id]) &&
                comparable?(request[:caller_identity_id], target[:identity_id])
            end

            def comparable?(left, right)
              !left || !right || left == right
            end

            def unique_request_owner?(request:, **)
              model = Legion::Data::Models::LLM::MessageInferenceRequest
              model.where(request.values.slice(:conversation_id, :request_ref)).limit(2).select_map(:id) == [request.id]
            end
          end
        end
      end
    end
  end
end
