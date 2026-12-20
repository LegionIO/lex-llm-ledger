# frozen_string_literal: true

require 'legion/logging'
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

            BATCH_SIZE = 200
            LOOKBACK_SECONDS = 300

            def link_orphaned_tool_calls(**)
              linked = 0

              orphans = Legion::Data::Models::LLM::ToolCall
                        .where(message_inference_response_id: nil)
                        .exclude(conversation_id: nil).exclude(provider_tool_call_ref: nil)
                        .where { inserted_at >= Time.now.utc - LOOKBACK_SECONDS }
                        .limit(BATCH_SIZE)
                        .all

              requests = Legion::Data::Models::LLM::MessageInferenceRequest
                         .where(conversation_id: orphans.map { |row| row[:conversation_id] }.uniq)
                         .where { inserted_at >= Time.now.utc - LOOKBACK_SECONDS }
                         .select(:id, :conversation_id, :request_ref)
                         .all.group_by { |row| row[:conversation_id] }
              orphans.each do |tool_call|
                response = find_response_for_tool_call(tool_call, requests.fetch(tool_call[:conversation_id], []))
                next unless response

                linked += Legion::Extensions::Llm::Ledger::Helpers::ToolLink.link(
                  row: tool_call.values, response_id: response[:id], conversation_id: tool_call[:conversation_id], index: tool_call[:tool_call_index]
                )
              end

              log.info("[ledger] reconciliation: linked #{linked} orphaned tool calls") if linked.positive?
              { result: :ok, linked: linked }
            rescue Sequel::Error => e
              handle_exception(e, level: :error, handled: true, operation: 'reconciliation.tool_calls')
              { result: :error, error: e.message }
            end

            def link_metering_messages(**)
              linked = 0

              requests_without_messages = Legion::Data::Models::LLM::MessageInferenceRequest
                                          .where(latest_message_id: nil)
                                          .where { inserted_at >= Time.now.utc - LOOKBACK_SECONDS }
                                          .limit(BATCH_SIZE)
                                          .all

              requests_without_messages.each do |request|
                next unless request[:conversation_id] && request[:request_ref]

                uuid = stable_uuid("request-message:#{request[:request_ref]}")
                message = Legion::Data::Models::LLM::Message.where(conversation_id: request[:conversation_id], role: 'user', uuid: uuid).first
                next unless message

                linked += Legion::Data::Models::LLM::MessageInferenceRequest.where(id: request[:id], latest_message_id: nil)
                                                                            .update(latest_message_id: message[:id])
                Legion::Extensions::Llm::Ledger::Runners::Requests.invalidate(id: request[:id], ref: request[:request_ref], uuid: request[:uuid])
              end

              log.info("[ledger] reconciliation: linked #{linked} metering requests to messages") if linked.positive?
              { result: :ok, linked: linked }
            rescue Sequel::Error => e
              handle_exception(e, level: :error, handled: true, operation: 'reconciliation.metering_messages')
              { result: :error, error: e.message }
            end

            private

            def find_response_for_tool_call(tool_call, candidates)
              index = tool_call[:tool_call_index] if tool_call[:tool_call_index].positive?
              request = candidates.find do |candidate|
                candidate[:request_ref] && tool_call[:uuid] == Legion::Extensions::Llm::Ledger::Helpers::ToolLink.uuid(
                  request_ref: candidate[:request_ref], tool_ref: tool_call[:provider_tool_call_ref], index: index
                )
              end
              request&.message_inference_responses_dataset&.first
            end
          end
        end
      end
    end
  end
end
