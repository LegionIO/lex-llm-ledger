# frozen_string_literal: true

require 'legion/logging'
require 'legion/data/model'
require 'legion/extensions/llm/ledger/helpers/common'
require 'legion/extensions/llm/ledger/helpers/identity_resolution'
require 'legion/extensions/llm/ledger/helpers/tool_link'
require 'legion/extensions/llm/ledger/helpers/upsert'
require 'legion/extensions/llm/ledger/runners/conversations'
require 'legion/extensions/llm/ledger/runners/requests'
require 'legion/extensions/llm/ledger/runners/responses'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Runners
          # Self-contained tool audit writer.
          # Consumes queue messages from llm.audit.tools and persists:
          #   llm_tool_calls + llm_tool_call_attempts
          module Tools
            extend self
            extend Legion::Logging::Helper
            extend Legion::Extensions::Llm::Ledger::Helpers::Common

            # ─── Public API ────────────────────────────────────────────────

            def insert(payload: nil, metadata: nil, **message)
              payload, metadata = normalize_insert_args(payload, metadata, message)
              headers = metadata[:headers] || {}
              props   = metadata[:properties] || {}

              body = payload.is_a?(Hash) ? payload : {}
              ctx  = Legion::Extensions::Llm::Ledger::Helpers::Common.execution_context(body: body, context: body[:message_context] || {})
              tool = body[:tool_call] || {}
              if legacy_handoff?(body: body, tool: tool, headers: headers)
                tool = tool.merge(source: { type: 'client' }, status: 'pending', result: nil, finished_at: nil)
              end

              ref = ctx[:request_id] || body[:request_id] || headers['x-legion-llm-request-id'] || props[:correlation_id]
              response = find_or_resolve_response(request_reference: ref)
              write_tool_record(body, headers, ctx, props, tool, response, request_ref: ref)
            rescue StandardError => e
              handle_exception(e, level: :error, handled: false, operation: 'tools.insert')
              raise
            end

            private

            # rubocop:disable Legion/Extension/RunnerReturnHash

            # ─── Response Lookup ───────────────────────────────────────────

            # Older client handoffs have a synthetic result and no provenance.
            # A real tool returning the same text still has a source or arguments.
            def legacy_handoff?(body:, tool:, headers:)
              return false if tool[:index] || tool[:source] || tool[:arguments] || headers['x-legion-tool-source-type']
              return false unless tool[:status].to_s == 'success' && present?(tool[:name])

              tool.fetch(:result, body[:result]) == "Passthrough to client: #{tool[:name]}"
            end

            def find_or_resolve_response(request_reference:)
              return nil unless request_reference

              request = Legion::Extensions::Llm::Ledger::Runners::Requests.fetch(ref: request_reference)
              return nil unless request

              Legion::Extensions::Llm::Ledger::Runners::Responses.fetch(request_id: request[:id])
            end

            # ─── Tool Record Persistence ───────────────────────────────────

            def write_tool_record(body, headers, ctx, props, tool, response, request_ref:)
              identity_attrs  = resolve_identity_attrs(body, headers)
              conversation_id = resolve_conversation_id(body, ctx, headers)

              tool_call_row, new_tool_call = find_or_create_tool_call(
                response:        response,
                request_ref:     request_ref,
                body:            body,
                ctx:             ctx,
                tool:            tool,
                headers:         headers,
                identity_attrs:  identity_attrs,
                conversation_id: conversation_id
              )

              # Recheck after insert to close the race where the prompt writer
              # checked for matching tools between our lookup and our write.
              if tool_call_row && !tool_call_row[:message_inference_response_id]
                response ||= find_or_resolve_response(request_reference: request_ref)
                if response
                  Legion::Extensions::Llm::Ledger::Helpers::ToolLink.link(
                    row: tool_call_row, response_id: response[:id], index: tool_call_row[:tool_call_index],
                    conversation_id: conversation_id || resolve_conversation_id(body, ctx, headers)
                  )
                end
              end
              find_or_create_tool_call_attempt(
                tool_call_row: tool_call_row, tool: tool, body: body, props: props, headers: headers, identity_attrs: identity_attrs
              )
              { result: new_tool_call ? :ok : :duplicate }
            end

            def find_or_create_tool_call(request_ref:, response:, body:, ctx:, tool:, headers:, identity_attrs:, conversation_id:)
              index = tool[:index] if tool[:index].is_a?(Integer) && tool[:index].positive?
              tool_uuid = if present?(request_ref) && present?(tool[:id])
                            Legion::Extensions::Llm::Ledger::Helpers::ToolLink.uuid(request_ref: request_ref, tool_ref: tool[:id], index: index)
                          else
                            derive_tool_call_uuid(body, ctx, tool, headers)
                          end
              model     = Legion::Data::Models::LLM::ToolCall
              existing  = model[uuid: tool_uuid]&.values
              return [existing, false] if existing

              response_id = response&.[](:id)
              tool_source = tool[:source].is_a?(Hash) ? tool[:source] : { type: tool[:source] }
              status      = tool[:status] || headers['x-legion-tool-status'] || 'success'
              timestamps  = body[:timestamps] || {}
              result_value = audit_result(tool: tool, body: body)

              attrs = {
                uuid:                          tool_uuid,
                message_inference_response_id: response_id,
                conversation_id:               conversation_id,
                provider_tool_call_ref:        tool[:id],
                tool_name:                     tool[:name] || headers['x-legion-tool-name'],
                tool_source_type:              tool_source[:type] || headers['x-legion-tool-source-type'],
                tool_source_server:            tool_source[:server] || headers['x-legion-tool-source-server'],
                status:                        status,
                tool_arguments_json:           tool[:arguments] && json_dump(tool[:arguments]),
                tool_result_json:              result_value.nil? ? nil : json_dump(result_value),
                tool_category:                 tool[:category] || tool[:tool_category],
                data_handling_classification:  tool[:data_handling_classification],
                policy_decision:               tool[:policy_decision],
                requires_human_approval:       tool[:requires_human_approval],
                requested_at:                  timestamps[:tool_start] || tool[:started_at],
                completed_at:                  timestamps[:tool_end] || tool[:finished_at],
                **identity_attrs,
                inserted_at:                   Time.now.utc
              }

              # Never let a duplicate claim another slot or overwrite an earlier
              # orphan's index. The caller links the orphan after the insert.
              record = Legion::Extensions::Llm::Ledger::Helpers::ToolLink.with_position(response_id: response_id, index: index) do |position|
                model.dataset.insert_conflict(target: :uuid).returning.insert(attrs.merge(tool_call_index: position)).first
              end
              return [model[uuid: tool_uuid].values, false] unless record

              log.info("[ledger] tools.tool_call id=#{record[:id]} uuid=#{tool_uuid}")
              [record, true]
            end

            def audit_result(tool:, body:)
              result = tool.fetch(:result, body[:result])
              return result unless tool[:result_truncated] == true

              { truncated: true, preview: result, original_chars: tool[:result_chars], sha256: tool[:result_sha256] }
            end

            def find_or_create_tool_call_attempt(tool_call_row:, tool:, body:, props:, headers:, identity_attrs:)
              return nil unless tool_call_row
              return nil if (tool[:status] || headers['x-legion-tool-status']).to_s == 'pending'

              model        = Legion::Data::Models::LLM::ToolCallAttempt
              attempt_no   = tool[:attempt_no] || 1
              attempt_uuid = derive_attempt_uuid(tool_call_row[:uuid], attempt_no)
              result_value = audit_result(tool: tool, body: body)

              status     = tool[:status] || headers['x-legion-tool-status'] || 'success'
              error_info = tool[:error] || body[:error]
              error_hash = error_info.is_a?(Hash) ? error_info : {}
              timestamps = body[:timestamps] || {}
              runner_ref = body[:worker_id] || body[:runner_ref] || props[:app_id]

              attrs = {
                uuid:                attempt_uuid,
                tool_call_id:        tool_call_row[:id],
                attempt_no:          attempt_no,
                runner_ref:          runner_ref,
                status:              status,
                error_category:      error_hash[:category] || error_hash[:type],
                error_code:          error_hash[:code],
                error_message:       error_info.is_a?(String) ? error_info : error_hash[:message],
                duration_ms:         tool[:duration_ms].to_i,
                arguments_ref:       sha256_ref(tool[:arguments]),
                result_ref:          tool[:result_sha256] || sha256_ref(tool.fetch(:result, body[:result])),
                attempt_input_json:  tool[:arguments] && json_dump(tool[:arguments]),
                attempt_output_json: result_value.nil? ? nil : json_dump(result_value),
                error_details_json:  tool[:error] && json_dump(tool[:error]),
                started_at:          timestamps[:tool_start] || tool[:started_at],
                ended_at:            timestamps[:tool_end] || tool[:finished_at],
                **identity_attrs,
                inserted_at:         Time.now.utc
              }

              record = Legion::Extensions::Llm::Ledger::Helpers::Upsert.write_attempt(
                model: model, parent: :tool_call_id, attrs: attrs
              )
              log.info("[ledger] tools.attempt id=#{record&.[](:id)}")
              record
            end

            # ─── Identity ──────────────────────────────────────────────────

            def resolve_identity_attrs(body, headers)
              refs = Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.resolve_refs(body: body, headers: headers)
              canonical = refs[:canonical_name]

              {
                identity_canonical_name: canonical,
                identity_principal_id:   refs[:principal_id],
                identity_id:             refs[:identity_id]
              }.compact
            end

            def resolve_conversation_id(body, ctx, headers)
              conversation_reference = ctx[:conversation_id] || body[:conversation_id] ||
                                       headers['x-legion-llm-conversation-id']
              return nil unless conversation_reference

              conversation = Legion::Extensions::Llm::Ledger::Runners::Conversations.fetch(ref: conversation_reference)
              conversation&.[](:id)
            end

            # ─── UUID Derivation ───────────────────────────────────────────

            def derive_tool_call_uuid(body, ctx, tool, headers)
              ref = tool[:id] ||
                    ctx[:request_id] ||
                    body[:request_id] ||
                    headers['x-legion-llm-request-id'] ||
                    ctx[:message_id] ||
                    (body[:properties] || {})[:message_id]
              # Deterministic fallback (never random): a redelivery with no explicit
              # ref must still derive the same uuid so the upsert dedups instead of
              # writing the audit row twice.
              ref ||= "#{tool[:name] || headers['x-legion-tool-name']}:#{sha256_ref(tool[:arguments])}"
              stable_uuid("tool_call:#{ref}")
            end

            def derive_attempt_uuid(tool_call_uuid, attempt_no)
              stable_uuid("attempt:#{tool_call_uuid}:#{attempt_no}")
            end

            # rubocop:enable Legion/Extension/RunnerReturnHash

            def normalize_insert_args(payload, metadata, message)
              if payload
                [payload, metadata || {}]
              else
                headers = message.each_with_object({}) do |(k, v), h|
                  str = k.to_s
                  h[str] = v if str.start_with?('x-legion-') || str == 'legion_protocol_version'
                end
                [message, { headers: headers, properties: { message_id: message[:message_id], correlation_id: message[:correlation_id] } }]
              end
            end
          end
        end
      end
    end
  end
end
