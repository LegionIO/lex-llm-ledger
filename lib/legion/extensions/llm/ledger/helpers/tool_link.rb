# frozen_string_literal: true

require 'legion/extensions/llm/ledger/helpers/common'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Helpers
          # A provider can reuse the same call ID on another request or round.
          # Recompute the same key from either event regardless of delivery order.
          module ToolLink
            extend self
            extend Legion::Extensions::Llm::Ledger::Helpers::Common

            def uuid(request_ref:, tool_ref:, index: nil, **)
              deterministic_uuid(json_dump(['tool_call', request_ref, tool_ref, index]))
            end

            def attach(request:, response:, body:, **)
              refs = body[:tool_call_ids]
              if !refs.is_a?(Array) && body[:tools_used].is_a?(Array)
                refs = body[:tools_used].filter_map { |tool| tool[:id] if tool.is_a?(Hash) }
              end
              return unless refs.is_a?(Array) && !refs.empty?

              ids = {}
              refs.each_with_index do |ref, position|
                next unless ref.is_a?(String) && !ref.empty?

                ids[uuid(request_ref: request[:request_ref], tool_ref: ref, index: position + 1)] = position + 1
                ids[uuid(request_ref: request[:request_ref], tool_ref: ref)] ||= position + 1
              end
              return if ids.empty?

              model = Legion::Data::Models::LLM::ToolCall
              model.where(uuid: ids.keys, message_inference_response_id: nil).each do |row|
                link(row: row.values, response_id: response[:id], conversation_id: request[:conversation_id], index: ids.fetch(row[:uuid]))
              end
            end

            def link(row:, response_id:, conversation_id:, index:, request: nil, response: nil, **)
              return 0 if row[:message_inference_response_id] || !response_id
              return 0 if row[:conversation_id] && conversation_id && row[:conversation_id] != conversation_id

              with_position(response_id: response_id, index: index) do |position|
                identity = row.slice(:id, :uuid, :conversation_id, :provider_tool_call_ref, :tool_call_index, :access_scope, :identity_principal_id,
                                     :identity_id)
                tools = Legion::Data::Models::LLM::ToolCall.where(identity).where(message_inference_response_id: nil)
                if request
                  parent = Legion::Data::Models::LLM::MessageInferenceRequest.where(request)
                  reply = Legion::Data::Models::LLM::MessageInferenceResponse.where(id: response_id, message_inference_request_id: parent.select(:id))
                  reply = reply.where(response) if response
                  tools = tools.where(reply.select(1).exists)
                end
                tools.update(
                  message_inference_response_id: response_id, tool_call_index: position, conversation_id: row[:conversation_id] || conversation_id
                )
              end
            end

            # All writers, including orphan repair, lock the same parent before
            # checking a position. A UUID upsert alone cannot protect a second
            # unique constraint shared by different calls.
            def with_position(response_id:, index:, **)
              return yield(index || 0) unless response_id

              parent = Legion::Data::Models::LLM::MessageInferenceResponse
              db = parent.db
              options = db.database_type == :sqlite ? { mode: :immediate } : {}
              db.transaction(**options) do
                raise Sequel::NoMatchingRow, 'tool response no longer exists' unless parent.where(id: response_id).for_update.get(:id)

                siblings = Legion::Data::Models::LLM::ToolCall.where(message_inference_response_id: response_id)
                if index&.positive? && siblings.where(tool_call_index: index).empty?
                  yield(index)
                else
                  position = 1
                  siblings.order(:tool_call_index).select_map(:tool_call_index).each do |taken|
                    break if taken > position

                    position += 1 if taken == position
                  end
                  yield(position)
                end
              end
            end
          end
        end
      end
    end
  end
end
