# frozen_string_literal: true

require 'digest'
require 'securerandom'
require 'legion/logging'
require 'legion/extensions/llm/ledger/settings'
require 'legion/extensions/llm/ledger/helpers/record_inputs'
require 'legion/data/model'
require 'legion/extensions/llm/responses/thinking_extractor'
require 'legion/settings'
require 'legion/extensions/llm/ledger/helpers/common'
require 'legion/extensions/llm/ledger/helpers/identity_resolution'
require 'legion/extensions/llm/ledger/helpers/tool_link'
require 'legion/extensions/llm/ledger/runners/conversations'
require 'legion/extensions/llm/ledger/runners/messages'
require 'legion/extensions/llm/ledger/runners/requests'
require 'legion/extensions/llm/ledger/runners/responses'
require 'legion/extensions/llm/ledger/runners/metrics'
require 'legion/extensions/llm/ledger/runners/route_attempts'
require 'legion/extensions/llm/ledger/runners/context_accounting_events'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Runners
          # Self-contained lifecycle writer for prompt audit messages.
          # Consumes queue messages from llm.audit.prompts and persists the full
          # lifecycle: conversation -> user message -> request -> response message
          # -> response -> metric -> route attempts -> context accounting events.
          module Prompts
            extend Legion::Extensions::Llm::Ledger::Helpers::Common
            extend self
            include Legion::Extensions::Llm::Ledger::Helpers::RecordInputs::Prompts
            extend Legion::Logging::Helper
            extend Legion::Settings::Helper

            ALLOWED_CLASSIFICATION_LEVELS = %w[public internal confidential restricted].freeze
            TOOL_RESULT_TYPES = %w[tool_result server_tool_result function_call_output].freeze
            CONTEXT_ACCOUNTING_STATUS_RANK = {
              'missing' => 0, 'profile_skipped' => 1, 'partial' => 2,
              'estimated' => 3, 'provider_reconciled' => 4
            }.freeze
            RETENTION_MAP = { 'session_only' => 0, 'days_30' => 30, 'days_90' => 90, 'permanent' => nil }.freeze

            # ─── Public API ────────────────────────────────────────────────

            # Full lifecycle write from audit.prompt queue.
            # Accepts either (payload:, metadata:) for direct calls or a flat
            # message hash from Subscription actor dispatch.
            def insert(payload: nil, metadata: nil, **message)
              payload, metadata = Legion::Extensions::Llm::Ledger::Helpers::RecordInputs.normalize_insert_args(payload:, metadata:, message:)
              headers = metadata[:headers] || {}
              body = resolve_body(payload, metadata)
              body = merge_official_fields(body, metadata, headers)
              body[:__identity_refs] = Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.resolve_refs(body: body, headers: headers)
              body[:__identity_canonical_name] = Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.canonical_name(body: body, headers: headers)

              input = request_input(body: body)
              conversation = find_or_create_conversation(body, headers)
              request = find_or_create_request(conversation: conversation, body: body, audit: true, input: input)
              conversation = { id: request[:conversation_id] }
              # Republishing an audit can change its transport message ID.
              # Keep an existing link, including one written by an older client.
              if request[:latest_message_id] || !input
                replies = Legion::Data::Models::LLM::MessageInferenceResponse.where(message_inference_request_id: request[:id])
                response_message = Legion::Data::Models::LLM::Message.where(id: replies.select(:response_message_id)).naked.first
              else
                source = find_or_create_input_message(conversation: conversation, body: body, input: input)
                check_input!(message: source, conversation: conversation, body: body, input: input)
                request = enrich_request!(request, body, source)
              end

              response_message ||= find_or_create_response_message(conversation, request, body, headers)
              unless response_message[:role] == 'assistant' && response_message[:conversation_id] == conversation[:id] &&
                     response_message[:message_inference_request_id] == request[:id]
                raise Sequel::NoMatchingRow, 'Ledger response message owner changed'
              end

              response = find_or_create_response(request, response_message, body, headers)
              link_response_message!(response_message, response.fetch(:id))
              metric = find_or_create_metric(request, response, body)
              Legion::Extensions::Llm::Ledger::Helpers::ToolLink.attach(request: request, response: response, body: body)
              write_route_attempts(request, response, body)
              write_context_accounting_events(request, response, metric, body)
              { result: :ok, request_id: request[:id], response_id: response[:id], metric_id: metric[:id] }
            end

            # Metering subset: conversation -> request -> response -> metric (NO messages).
            # Called by the Metering runner.
            def write_metering(payload: nil, metadata: nil, **message)
              payload, metadata = Legion::Extensions::Llm::Ledger::Helpers::RecordInputs.normalize_insert_args(payload:, metadata:, message:)
              headers = metadata[:headers] || {}
              body = resolve_body(payload, metadata)
              body = merge_official_fields(body, metadata, headers)
              body[:__identity_refs] = Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.resolve_refs(body: body, headers: headers)
              body[:__identity_canonical_name] = Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.canonical_name(body: body, headers: headers)

              conversation = find_or_create_conversation(body, headers)
              request = find_or_create_request(conversation: conversation, body: body, audit: false)
              response = find_or_create_response(request, nil, body, headers)
              metric = find_or_create_metric(request, response, body)
              Legion::Extensions::Llm::Ledger::Helpers::ToolLink.attach(request: request, response: response, body: body)
              write_route_attempts(request, response, body)
              { result: :ok, request_id: request[:id], response_id: response[:id], metric_id: metric[:id] }
            end

            # FK backfill: link a response message row to an inference response row.
            def link(response_message_id:, response_id:, **)
              return { result: :ok } unless response_message_id && response_id

              message = Legion::Data::Models::LLM::Message.where(id: response_message_id).naked.first
              link_response_message!(message, response_id) if message
              { result: :ok }
            end

            private

            # rubocop:disable Legion/Extension/RunnerReturnHash

            # ─── Argument Normalization ────────────────────────────────────

            # ─── Body Resolution ───────────────────────────────────────────

            def resolve_body(payload, _metadata)
              payload.is_a?(Hash) ? payload : {}
            end

            def merge_official_fields(body, metadata, headers)
              fields = body.merge(
                resolve_context_fields(body, metadata, headers),
                resolve_compliance_fields(body, headers)
              )
              fields[:__ledger_trace] = stored_reference(value: correlation_id(fields), column: :correlation_id)
              fields
            end

            # A transport publication gets a new ID on every send. Let the
            # request-message key identify the question unless the producer
            # supplied a message ID in the same scope as the request.
            def question_reference(body:, context:, properties:, headers:, **)
              return context[:message_id] if present?(context[:request_id])
              return body[:message_id] || context[:message_id] if reference(body, :request_id, :request_ref) || present?(headers['x-legion-llm-request-id'])

              properties[:message_id] || body[:message_id] || context[:message_id]
            end

            # A daemon may keep the public client ID on the envelope while
            # identifying this execution independently for audit and usage.
            def client_reference(body:, context:, **)
              execution = context[:request_id]
              return unless execution.is_a?(String) && !execution.strip.empty? && execution == body[:exchange_id]
              return if context[:exchange_id] && context[:exchange_id] != execution

              stored_reference(value: body[:request_id], column: :correlation_ref) unless body[:request_id] == execution
            end

            # Client and trace references have separate storage limits.
            # Neither may be shortened into another reference.
            def stored_reference(value:, column:, **)
              return if value.nil?

              limit = Legion::Data::Models::LLM::MessageInferenceRequest.db_schema.fetch(column).fetch(:max_length)
              length = value.length if value.is_a?(String)
              reason = if !length || !value.valid_encoding? || value.include?("\0") || value.strip.empty?
                         :invalid
                       elsif length > limit
                         :too_long
                       end
              return value unless reason

              log.warn "[llm][ledger] action=omit_reference field=#{column} reason=#{reason} characters=#{length} max_characters=#{limit}"
              nil
            end

            def resolve_context_fields(body, metadata, headers)
              props = metadata[:properties] || {}
              ctx = Legion::Extensions::Llm::Ledger::Helpers::Common.execution_context(body: body, context: body[:message_context] || {})
              routing = body[:routing] || {}
              {
                __ledger_client_ref: client_reference(body: body, context: ctx),
                message_id:          question_reference(body: body, context: ctx, properties: props, headers: headers),
                correlation_id:      props[:correlation_id] || body[:correlation_id],
                conversation_id:     ctx[:conversation_id] || body[:conversation_id] || headers['x-legion-llm-conversation-id'],
                response_message_id: body[:response_message_id],
                request_id:          ctx[:request_id] || body[:request_id] || headers['x-legion-llm-request-id'],
                exchange_id:         ctx[:exchange_id] || body[:exchange_id],
                operation:           body[:operation] || body[:request_type] || headers['x-legion-llm-request-type'],
                provider:            routing[:provider] || body[:provider] || headers['x-legion-llm-provider'],
                provider_instance:   routing[:provider_instance] || routing[:instance] || body[:provider_instance],
                model_id:            routing[:model] || body[:model_id] || headers['x-legion-llm-model'],
                tier:                routing[:tier] || body[:tier] || headers['x-legion-llm-tier']
              }
            end

            def resolve_compliance_fields(body, headers)
              is_phi = headers['x-legion-contains-phi'] == 'true' || body.dig(:classification, :contains_phi) || false
              {
                retention_policy:     headers['x-legion-retention'] || body[:retention_policy],
                expires_at:           resolve_expires_at(headers: headers, body: body),
                contains_phi:         is_phi,
                contains_pii:         body.dig(:classification, :contains_pii) ? true : false,
                classification_level: classification_level(body)
              }
            end

            # ─── TTL / Retention ───────────────────────────────────────────

            def resolve_expires_at(headers:, body:)
              resolve_retention_expires_at(
                headers['x-legion-retention'] || body[:retention_policy],
                headers['x-legion-contains-phi'] == 'true' || body.dig(:classification, :contains_phi) || false
              )
            end

            def resolve_retention_expires_at(retention_label, contains_phi)
              retention = settings.fetch(:retention)
              unless retention.is_a?(Hash) && %i[default_days phi_ttl_days].all? { |key| retention[key].is_a?(Integer) && retention[key] >= 0 }
                raise ArgumentError, 'Ledger retention days must be nonnegative integers'
              end

              days = RETENTION_MAP.fetch(retention_label.to_s) { retention[:default_days] }
              days = [days, retention[:phi_ttl_days]].compact.min if contains_phi
              days ? Time.now.utc + (days * 86_400) : nil
            end

            # ─── Lifecycle Persistence ─────────────────────────────────────

            def find_or_create_conversation(body, _headers)
              identity = reference(body, :conversation_id)
              unless identity
                # Prompt and metering deliveries with the same request key
                # share one owner. A retry of a legacy request keeps its owner.
                ref = request_ref(body)
                existing = Legion::Data::Models::LLM::MessageInferenceRequest.where(uuid: stable_uuid(ref)).or(request_ref: ref)
                owners = existing.distinct.limit(2).select_map(:conversation_id)
                raise Sequel::NoMatchingRow, 'Ambiguous Ledger request owner' if owners.size > 1
                return { id: owners.first } unless owners.empty?

                identity = "legion.llm.ledger.unthreaded.request:#{ref}"
              end
              uuid = stable_uuid(identity)
              Legion::Extensions::Llm::Ledger::Runners::Conversations.find_or_create(
                uuid:  uuid,
                attrs: {
                  title:                   body[:title] || body[:conversation_title],
                  classification_level:    classification_level(body),
                  contains_phi:            body[:contains_phi] || false,
                  contains_pii:            body[:contains_pii] || false,
                  pii_types_json:          json_dump(Array(body.dig(:classification, :pii_types))),
                  jurisdictions_json:      json_dump(Array(body.dig(:classification, :jurisdictions) || body[:jurisdictions])),
                  retention_policy:        body[:retention_policy] || 'default',
                  expires_at:              body[:expires_at],
                  identity_canonical_name: body[:__identity_canonical_name] || Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.canonical_name(
                    body: body, headers: {}
                  ),
                  recorded_at:             recorded_at(body),
                  inserted_at:             Time.now.utc,
                  created_at:              Time.now.utc,
                  updated_at:              Time.now.utc
                }
              )
            end

            def input_uuid(body:, **)
              stable_uuid(reference(body, :message_id) || "request-message:#{request_ref(body)}")
            end

            def find_or_create_input_message(conversation:, body:, input:, **)
              seq = body[:message_seq] ? integer(body[:message_seq]) : next_message_seq(conversation)
              identity_refs = cached_identity_refs(body)
              Legion::Extensions::Llm::Ledger::Runners::Messages.find_or_create(
                uuid:  input_uuid(body: body),
                attrs: {
                  conversation_id:         conversation[:id],
                  seq:                     seq,
                  role:                    input.fetch(:role),
                  content_type:            'text',
                  content:                 input.fetch(:content),
                  input_tokens:            tokens(body)[:input_tokens],
                  output_tokens:           0,
                  identity_principal_id:   identity_refs[:principal_id],
                  identity_id:             identity_refs[:identity_id],
                  identity_canonical_name: body[:__identity_canonical_name] || Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.canonical_name(
                    body: body, headers: {}
                  ),
                  created_at:              recorded_at(body),
                  inserted_at:             Time.now.utc
                }
              )
            end

            def check_input!(message:, conversation:, body:, input:, **)
              identity = cached_identity_refs(body)
              facts = { identity_principal_id: identity[:principal_id], identity_id: identity[:identity_id],
                        identity_canonical_name: body[:__identity_canonical_name], content: input.fetch(:content) }
              reply = message[:message_inference_response_id] || (message[:role] == 'assistant' && message[:message_inference_request_id])
              return if !reply && message[:role] == input.fetch(:role) && message[:conversation_id] == conversation[:id] && !conflicting_facts?(message, facts)

              raise Sequel::NoMatchingRow, 'Ledger message owner changed'
            end

            # Reject an already-owned wire ID before creating a request or filling
            # an older metering row. The upserts still check races after this read.
            def check_message_refs!(conversation:, body:, input:, **)
              answer = reference(body, :response_message_id)
              answer = stable_uuid(answer) if answer
              # An assistant input can collide with a prior response even
              # when the producer omitted its own input ID.
              question = input_uuid(body: body) if input && (body[:message_id] || answer || input[:role] == 'assistant')
              return unless question || answer
              raise Sequel::NoMatchingRow, 'Ledger message roles conflict' if question == answer

              Legion::Data::Models::LLM::Message.where(uuid: [question, answer].compact).naked.each do |row|
                if row[:uuid] == question
                  check_input!(message: row, conversation: conversation, body: body, input: input)
                else
                  owner = { id: row[:message_inference_request_id], conversation_id: conversation[:id], request_ref: request_ref(body) }
                  unless row[:role] == 'assistant' && row[:conversation_id] == conversation[:id] &&
                         Legion::Data::Models::LLM::MessageInferenceRequest.where(owner).any?
                    raise Sequel::NoMatchingRow, 'Ledger response message owner changed'
                  end
                end
              end
            end

            # A retry may arrive after the reply was linked but its request
            # lost the input link. Never append a new input after that reply.
            def prior_input(request:, conversation:, body:, input:, **)
              return unless request && input && request[:conversation_id] == conversation[:id]

              models = Legion::Data::Models::LLM
              links = models::MessageInferenceResponse.where(message_inference_request_id: request[:id])
                                                      .exclude(response_message_id: nil).select(:id, :response_message_id).limit(2).naked.all
              return if links.empty?

              raise Sequel::NoMatchingRow, 'Ledger reply owner changed' unless links.one? && request[:request_ref] == request_ref(body)

              link = links.first
              reply = models::Message.where(id: link[:response_message_id], role: 'assistant', conversation_id: conversation[:id],
                                            message_inference_request_id: request[:id]).naked.first
              unless reply && reply[:parent_message_id] && [nil, link[:id]].include?(reply[:message_inference_response_id])
                raise Sequel::NoMatchingRow, 'Ledger reply has no unique input'
              end

              row = models::Message.where(id: reply[:parent_message_id], conversation_id: conversation[:id], uuid: input_uuid(body: body)).naked.first
              raise Sequel::NoMatchingRow, 'Ledger input link changed' unless row && row[:seq] + 1 == reply[:seq]

              # Older writers projected a previous question or the last tool
              # as a user. Only an exact capture can identify that old pair.
              if row[:role] == 'user' && input[:role] != 'user'
                original = request[:request_json]
                unless !body[:contains_phi] && present?(original) && original == request_payload_json(body)
                  raise Sequel::NoMatchingRow, 'Ledger input capture changed'
                end

                items = Array(body.dig(:request, :messages) || body[:messages])
                previous = items.reverse_each.find { |item| item.is_a?(Hash) && item[:role].to_s == 'user' } || items.last
                text = stringify_content(previous[:content] || body[:prompt] || body[:text])
                raise Sequel::NoMatchingRow, 'Ledger historical message changed' unless row[:content] == text

                input = { role: 'user', content: text }
              end
              check_input!(message: row, conversation: conversation, body: body, input: input)
              row
            end

            def find_or_create_request(conversation:, body:, audit:, input: nil, **)
              ref = request_ref(body)
              existing = Legion::Extensions::Llm::Ledger::Runners::Requests.fetch(ref: ref)
              if audit && !existing&.[](:latest_message_id)
                original = prior_input(request: existing, conversation: conversation, body: body, input: input)
                check_message_refs!(conversation: conversation, body: body, input: original || input)
              end
              existing = resolve_request_owner(record: existing, conversation: conversation, body: body, audit: audit)
              return enrich_request!(existing, body, original) if existing

              conv_id = conversation[:id]

              op = operation(body)
              identity_refs = cached_identity_refs(body)
              record = Legion::Extensions::Llm::Ledger::Runners::Requests.find_or_create(
                uuid:  stable_uuid(ref),
                attrs: {
                  conversation_id:         conv_id,
                  parent_request_id:       resolve_parent_request_id(body),
                  caller_principal_id:     identity_refs[:principal_id],
                  caller_identity_id:      identity_refs[:identity_id],
                  identity_canonical_name: body[:__identity_canonical_name] || Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.canonical_name(
                    body: body, headers: {}
                  ),
                  runtime_caller_type:     caller_type(body),
                  runtime_caller_class:    runtime_caller_class(body),
                  runtime_caller_client:   runtime_caller_client(body),
                  request_ref:             ref,
                  correlation_ref:         body[:__ledger_client_ref] || body[:__ledger_trace],
                  correlation_id:          body[:__ledger_trace],
                  exchange_ref:            body[:exchange_id],
                  request_type:            op,
                  operation:               op,
                  idempotency_key:         body[:idempotency_key] || ref,
                  status:                  'responded',
                  context_message_count:   Array(body.dig(:request, :messages) || body[:messages]).size,
                  request_capture_mode:    'full',
                  request_json:            request_payload_json(body),
                  classification_level:    classification_level(body),
                  cost_center:             billing(body)[:cost_center],
                  budget_key:              billing(body)[:budget_id] || billing(body)[:budget_key],
                  injected_tool_count:     Array(body.dig(:audit, :injected_tools) || body[:injected_tools]).size,
                  context_tokens:          body[:context_tokens] || body.dig(:tokens, :context_tokens),
                  request_content_hash:    resolve_request_content_hash(body),
                  curation_strategy:       body[:curation_strategy] || body.dig(:audit, :curation_strategy),
                  tool_policy:             body[:tool_policy] || body.dig(:audit, :tool_policy),
                  requested_at:            recorded_at(body),
                  inserted_at:             Time.now.utc
                }
              )
              record = resolve_request_owner(record: record, conversation: conversation, body: body, audit: audit)
              raise Sequel::NoMatchingRow, 'Ledger request disappeared' unless record

              enrich_request!(record, body)
            end

            def conflicting_facts?(record, facts)
              facts.any? { |key, value| present?(value) && present?(record[key]) && value != record[key] }
            end

            def check_request_owner!(record:, body:)
              identity = cached_identity_refs(body)
              facts = { caller_principal_id: identity[:principal_id], caller_identity_id: identity[:identity_id],
                        identity_canonical_name: body[:__identity_canonical_name], exchange_ref: body[:exchange_id],
                        request_content_hash: body[:request_content_hash] }
              return unless conflicting_facts?(record, facts)

              raise Sequel::NoMatchingRow, 'Ledger requests owner changed'
            end

            def resolve_request_owner(record:, conversation:, body:, audit:)
              return unless record

              if record[:conversation_id] == conversation[:id]
                check_request_owner!(record: record, body: body)
                return record
              end

              requests = Legion::Extensions::Llm::Ledger::Runners::Requests
              requests.invalidate(id: record[:id], uuid: record[:uuid], ref: record[:request_ref])
              ref = request_ref(body)
              model = Legion::Data::Models::LLM::MessageInferenceRequest
              matches = model.where(uuid: stable_uuid(ref)).or(request_ref: ref).limit(2).naked.all
              raise Sequel::NoMatchingRow, 'Ambiguous Ledger request owner' if matches.size > 1

              current = matches.first
              return unless current

              check_request_owner!(record: current, body: body)
              return current if current[:conversation_id] == conversation[:id]
              raise Sequel::NoMatchingRow, 'Ledger requests owner changed' unless current[:uuid] == stable_uuid(ref) && current[:request_ref] == ref

              # A no-ID metering delivery can lose a race to its audit.
              return current unless reference(body, :conversation_id)
              raise Sequel::NoMatchingRow, 'Ledger requests owner changed' unless audit && current[:latest_message_id].nil?

              # Older metering publications omitted the conversation. Bind
              # only that exact provisional request to its explicit audit.
              fallback = stable_uuid("legion.llm.ledger.unthreaded.request:#{ref}")
              owners = Legion::Data::Models::LLM::Conversation.where(id: current[:conversation_id], uuid: [fallback, 'default-conversation'])
              key = current.slice(:id, :uuid, :request_ref)
              model.where(key).where(conversation_id: owners.select(:id), latest_message_id: nil).update(conversation_id: conversation[:id])
              requests.invalidate(id: current[:id], uuid: current[:uuid], ref: ref)
              model.where(key).where(conversation_id: conversation[:id]).naked.first || raise(Sequel::NoMatchingRow, 'Ledger requests owner changed')
            end

            def find_or_create_response_message(conversation, request, body, _headers)
              uuid = stable_uuid(reference(body, :response_message_id) || "response-message:#{request_ref(body)}")
              latest = Legion::Extensions::Llm::Ledger::Runners::Messages.fetch(id: request[:latest_message_id])
              seq = latest ? latest.fetch(:seq) + 1 : next_message_seq(conversation)
              identity_refs = cached_identity_refs(body)
              Legion::Extensions::Llm::Ledger::Runners::Messages.find_or_create(
                uuid:  uuid,
                attrs: {
                  conversation_id:              conversation[:id],
                  parent_message_id:            latest&.[](:id),
                  message_inference_request_id: request[:id],
                  seq:                          seq,
                  role:                         'assistant',
                  content_type:                 'text',
                  content:                      response_content(body),
                  input_tokens:                 0,
                  output_tokens:                tokens(body)[:output_tokens],
                  identity_principal_id:        identity_refs[:principal_id],
                  identity_id:                  identity_refs[:identity_id],
                  identity_canonical_name:      body[:__identity_canonical_name] || Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.canonical_name(
                    body: body, headers: {}
                  ),
                  created_at:                   recorded_at(body),
                  inserted_at:                  Time.now.utc
                }
              )
            end

            def find_or_create_response(request, response_message, body, _headers)
              response_ref = reference(body, :provider_response_ref) ||
                             "response:#{request_ref(body)}:#{provider(body).to_s.empty? ? 'unknown' : provider(body)}"
              response_uuid = stable_uuid(response_ref)
              existing = Legion::Extensions::Llm::Ledger::Runners::Responses.fetch(uuid: response_uuid)
              if existing && existing[:message_inference_request_id] != request[:id]
                Legion::Extensions::Llm::Ledger::Runners::Responses.invalidate(id: existing[:id], uuid: existing[:uuid],
                                                                               request_id: existing[:message_inference_request_id])
                existing = Legion::Extensions::Llm::Ledger::Runners::Responses.fetch(uuid: response_uuid)
                raise Sequel::NoMatchingRow, 'Ledger responses owner changed' if existing && existing[:message_inference_request_id] != request[:id]
              end
              existing ||= Legion::Extensions::Llm::Ledger::Runners::Responses.fetch(request_id: request[:id])

              return enrich_response!(existing, response_message, body) if existing

              vis = visible_response(body)
              thinking = thinking_response(body)
              is_phi = body[:contains_phi] || false
              identity_refs = cached_identity_refs(body)

              record = Legion::Extensions::Llm::Ledger::Runners::Responses.find_or_create(
                uuid:  response_uuid,
                attrs: {
                  message_inference_request_id: request[:id],
                  response_message_id:          response_message&.[](:id),
                  provider:                     provider(body),
                  provider_instance:            provider_instance(body),
                  model_key:                    model_id(body),
                  tier:                         tier(body),
                  runner_ref:                   body[:worker_id] || body[:runner_ref],
                  provider_response_ref:        body[:provider_response_ref],
                  status:                       body[:error] ? 'error' : 'success',
                  finish_reason:                finish_reason(body),
                  latency_ms:                   integer(body[:latency_ms]),
                  wall_clock_ms:                integer(body[:wall_clock_ms]),
                  response_capture_mode:        'full',
                  response_json:                vis ? phi_protect(storage_json_dump(vis), is_phi) : nil,
                  response_thinking_json:       thinking ? phi_protect(storage_json_dump(thinking), is_phi) : nil,
                  dispatch_path:                dispatch_path(body: body),
                  error_category:               body[:error_category] || body.dig(:error, :category),
                  error_code:                   body[:error_code] || body.dig(:error, :code),
                  error_message:                body[:error_message] || body.dig(:error, :message),
                  response_content_hash:        resolve_response_content_hash(body),
                  route_attempts:               attempt_count(body: body),
                  escalation_chain_ref:         body[:escalation_chain_ref],
                  identity_principal_id:        identity_refs[:principal_id],
                  identity_id:                  identity_refs[:identity_id],
                  identity_canonical_name:      body[:__identity_canonical_name] || Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.canonical_name(
                    body: body, headers: {}
                  ),
                  responded_at:                 recorded_at(body),
                  inserted_at:                  Time.now.utc
                }
              )
              # If find_or_create returned a pre-existing record (race), enrich it
              enrich_response!(record, response_message, body)
            end

            def find_or_create_metric(request, response, body)
              metric_uuid = stable_uuid(reference(body, :metric_id, :metric_ref) || "metric:#{request_ref(body)}")
              existing = Legion::Extensions::Llm::Ledger::Runners::Metrics.fetch(uuid: metric_uuid)
              if existing && existing[:message_inference_request_id] != request[:id]
                Legion::Extensions::Llm::Ledger::Runners::Metrics.invalidate(id: existing[:id], uuid: existing[:uuid],
                                                                             request_id: existing[:message_inference_request_id])
                existing = Legion::Extensions::Llm::Ledger::Runners::Metrics.fetch(uuid: metric_uuid)
                raise Sequel::NoMatchingRow, 'Ledger metrics owner changed' if existing && existing[:message_inference_request_id] != request[:id]
              end
              return enrich_metric!(record: existing, body: body) if existing

              identity_refs = cached_identity_refs(body)
              usage = tokens(body)
              record = Legion::Extensions::Llm::Ledger::Runners::Metrics.find_or_create(
                uuid:  metric_uuid,
                attrs: {
                  message_inference_request_id:  request[:id],
                  message_inference_response_id: response[:id],
                  provider:                      provider(body),
                  model_key:                     model_id(body),
                  tier:                          tier(body),
                  latency_ms:                    integer(body[:latency_ms]),
                  wall_clock_ms:                 integer(body[:wall_clock_ms]),
                  cost_usd:                      cost_usd(body),
                  currency:                      body[:currency] || 'USD',
                  cost_center:                   billing(body)[:cost_center],
                  budget_key:                    billing(body)[:budget_id] || billing(body)[:budget_key],
                  identity_principal_id:         identity_refs[:principal_id],
                  identity_id:                   identity_refs[:identity_id],
                  identity_canonical_name:       body[:__identity_canonical_name] || Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.canonical_name(
                    body: body, headers: {}
                  ),
                  recorded_at:                   recorded_at(body),
                  inserted_at:                   Time.now.utc
                }.merge(usage, context_accounting_metric_columns(body), cache_token_columns(body: body))
              )
              enrich_metric!(record: record, body: body)
            end

            # ─── Enrichment ────────────────────────────────────────────────

            def enrich_request!(existing, body, latest_message = nil)
              updates = {}
              identity = cached_identity_refs(body)
              update_if_missing(updates, existing, :caller_principal_id, identity[:principal_id])
              update_if_missing(updates, existing, :caller_identity_id, identity[:identity_id])
              # A nested service can finish before its parent reaches Ledger.
              # Recheck an explicit reference on redelivery, never reparent.
              unless existing[:parent_request_id]
                parent = resolve_parent_request_id(body)
                updates[:parent_request_id] = parent if parent && parent != existing[:id]
              end
              update_if_missing(updates, existing, :exchange_ref, body[:exchange_id])
              update_if_missing(updates, existing, :correlation_ref, body[:__ledger_client_ref])
              update_if_missing(updates, existing, :correlation_id, body[:__ledger_trace]) if body[:__ledger_client_ref]
              update_if_missing(updates, existing, :latest_message_id, latest_message&.[](:id))
              update_if_missing(updates, existing, :runtime_caller_class, runtime_caller_class(body))
              update_if_missing(updates, existing, :runtime_caller_client, runtime_caller_client(body))
              update_if_missing(updates, existing, :identity_canonical_name,
                                cached_canonical_name(body))
              update_if_missing(updates, existing, :request_content_hash, resolve_request_content_hash(body))

              message_count = Array(body.dig(:request, :messages) || body[:messages]).size
              updates[:context_message_count] = message_count if existing[:context_message_count].to_i.zero? && message_count.positive?
              fill_json(updates: updates, existing: existing, key: :request_json) { request_payload_json(body) }

              return existing if updates.empty?

              Legion::Extensions::Llm::Ledger::Runners::Requests.enrich(record: existing, updates: updates)
            end

            def enrich_response!(existing, response_message, body)
              updates = {}
              update_if_missing(updates, existing, :response_message_id, response_message&.[](:id))
              update_if_missing(updates, existing, :tier, tier(body))
              update_if_missing(updates, existing, :provider_instance, provider_instance(body))
              update_if_missing(updates, existing, :finish_reason, finish_reason(body))
              count = attempt_count(body: body)
              path = dispatch_path(body: body)
              updates[:route_attempts] = count if count > existing[:route_attempts].to_i
              final_path = attempt_details(body: body).last&.[](:dispatch_path)
              detailed = %w[direct fleet].include?(final_path.to_s) && count == existing[:route_attempts].to_i
              richer = detailed || !%w[direct fleet].include?(existing[:dispatch_path].to_s) || count > existing[:route_attempts].to_i
              updates[:dispatch_path] = path if richer && path && existing[:dispatch_path].to_s != path.to_s
              update_if_missing(updates, existing, :identity_canonical_name,
                                cached_canonical_name(body))
              update_if_missing(updates, existing, :response_content_hash, resolve_response_content_hash(body))

              fill_json(updates: updates, existing: existing, key: :response_json) do
                visible = visible_response(body)
                phi_protect(storage_json_dump(visible), body[:contains_phi]) if visible
              end
              fill_json(updates: updates, existing: existing, key: :response_thinking_json) do
                thinking = thinking_response(body)
                phi_protect(storage_json_dump(thinking), body[:contains_phi]) if thinking
              end

              return existing if updates.empty?

              Legion::Extensions::Llm::Ledger::Runners::Responses.enrich(record: existing, updates: updates)
            end

            def enrich_metric!(record:, body:)
              usage = tokens(body).merge(cache_token_columns(body: body))
              updates = usage.select { |key, count| count.positive? && record[key].to_i.zero? }
              if updates.key?(:input_tokens) || updates.key?(:output_tokens)
                combined = updates.fetch(:input_tokens, record[:input_tokens].to_i) + updates.fetch(:output_tokens, record[:output_tokens].to_i)
                updates[:total_tokens] = combined if combined > record[:total_tokens].to_i
              end
              incoming = context_accounting(body)
              if !incoming.empty? && richer_context_accounting?(record[:context_accounting_status].to_s, incoming[:status].to_s)
                columns = context_accounting_metric_columns(body)
                updates.merge!(columns) unless columns[:context_accounting_json] == record[:context_accounting_json]
              end
              return record if updates.empty?

              Legion::Extensions::Llm::Ledger::Runners::Metrics.enrich(record: record, updates: updates)
            end

            # Legacy metering can carry provider cache usage only in reconciliation.
            # Cache and thinking counts are subsets, never additional billed tokens.
            def cache_token_columns(body:)
              usage = body[:tokens] || body
              reconciliation = context_accounting(body)[:reconciliation] || {}
              reads = integer(usage[:cache_read_tokens] || usage[:cached_input_tokens] || body[:cache_read_tokens])
              writes = integer(usage[:cache_write_tokens] || usage[:cache_creation_tokens] || body[:cache_write_tokens])
              {
                cached_input_tokens:   reads.positive? ? reads : integer(reconciliation[:provider_cached_input_tokens]),
                cache_creation_tokens: writes.positive? ? writes : integer(reconciliation[:provider_cache_creation_tokens])
              }
            end

            def attempt_details(body:)
              rows = body[:route_attempt_details]
              rows = body[:route_attempts] unless rows.is_a?(Array) && !rows.empty?
              rows = body.dig(:routing, :route_attempts) unless rows.is_a?(Array) && !rows.empty?
              rows.is_a?(Array) ? rows.select { |row| row.is_a?(Hash) && !row[:audit_omitted] } : []
            end

            def attempt_count(body:)
              count = body[:route_attempts] || body.dig(:audit, :route_attempts)
              [count.is_a?(Integer) || count.is_a?(String) ? count.to_i : 0, attempt_details(body: body).length].max
            end

            def dispatch_path(body:)
              # Older producers put the tier in dispatch_path. Only a transport
              # path can occupy this column. The final attempt is authoritative.
              [attempt_details(body: body).last&.[](:dispatch_path), body.dig(:routing, :dispatch_path),
               body[:dispatch_path], body[:tier]].find { |value| %w[direct fleet].include?(value.to_s) }
            end

            # ─── Route Attempts ────────────────────────────────────────────

            def write_route_attempts(request, response, body)
              attempts = attempt_details(body: body)
              return if attempts.empty?

              identity_refs = cached_identity_refs(body)
              attempts.each_with_index do |attempt, idx|
                attempt_no = (attempt[:attempt_no] || (idx + 1)).to_i
                uuid = stable_uuid("#{request[:uuid]}:attempt:#{attempt_no}")

                Legion::Extensions::Llm::Ledger::Runners::RouteAttempts.insert(
                  uuid:  uuid,
                  attrs: {
                    message_inference_request_id:  request[:id],
                    message_inference_response_id: response[:id],
                    attempt_no:                    attempt_no,
                    provider:                      attempt[:provider] || body[:provider],
                    model_key:                     attempt[:model] || attempt[:model_key] || body[:model_id],
                    tier:                          attempt[:tier] || body[:tier],
                    route_target:                  attempt[:route_target] || attempt[:provider_instance] || attempt[:instance],
                    status:                        (attempt[:status] || 'success').to_s,
                    failure_reason:                attempt[:failure_reason],
                    latency_ms:                    (attempt[:latency_ms] || 0).to_i,
                    operation:                     attempt[:operation],
                    dispatch_path:                 attempt[:dispatch_path],
                    idempotency_key:               attempt[:idempotency_key],
                    started_at:                    attempt[:started_at],
                    ended_at:                      attempt[:ended_at],
                    identity_principal_id:         identity_refs[:principal_id],
                    identity_id:                   identity_refs[:identity_id],
                    identity_canonical_name:       body[:__identity_canonical_name] || Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.canonical_name(
                      body: body, headers: {}
                    ),
                    inserted_at:                   Time.now.utc
                  }
                )
              end
            rescue Sequel::Error => e
              handle_exception(e, level: :error, handled: false, operation: 'prompts.route_attempts')
              raise
            end

            # ─── Context Accounting Events ─────────────────────────────────

            def write_context_accounting_events(request, response, metric, body)
              accounting = context_accounting(body)
              return unless accounting.is_a?(Hash)

              events = Array(accounting[:events])
              return if events.empty?

              request_reference = request[:request_ref]
              events.each_with_index do |event, index|
                normalized = event.transform_keys { |key| key.respond_to?(:to_sym) ? key.to_sym : key }
                event_uuid = stable_uuid("context-accounting:#{request_reference}:#{index}:#{normalized[:event_type]}:#{normalized[:component]}")

                Legion::Extensions::Llm::Ledger::Runners::ContextAccountingEvents.insert(
                  uuid:  event_uuid,
                  attrs: {
                    message_inference_request_id:  request[:id],
                    message_inference_response_id: response&.[](:id),
                    message_inference_metric_id:   metric&.[](:id),
                    conversation_ref:              body[:conversation_id].to_s,
                    request_ref:                   request_reference,
                    event_type:                    normalized[:event_type].to_s,
                    component:                     normalized[:component].to_s,
                    estimated_tokens_before:       normalized[:estimated_tokens_before].to_i,
                    estimated_tokens_after:        normalized[:estimated_tokens_after].to_i,
                    estimated_tokens_delta:        normalized[:estimated_tokens_delta].to_i,
                    message_count_before:          normalized[:message_count_before].to_i,
                    message_count_after:           normalized[:message_count_after].to_i,
                    metadata_json:                 normalized[:metadata] ? json_dump(normalized[:metadata]) : nil,
                    recorded_at:                   recorded_at(body),
                    inserted_at:                   Time.now.utc
                  }
                )
              end
            rescue StandardError => e
              handle_exception(e, level: :warn, handled: true, operation: 'prompts.context_accounting_events')
            end

            # ─── Link Helper ───────────────────────────────────────────────

            def link_response_message!(message, response_id)
              # The writer returns a detached hash. Check both owners in the update
              # so a stale delivery cannot move the link to another response.
              owner = Legion::Data::Models::LLM::MessageInferenceRequest.where(id:              message[:message_inference_request_id],
                                                                               conversation_id: message[:conversation_id])
              response = Legion::Data::Models::LLM::MessageInferenceResponse.where(id: response_id, response_message_id: message[:id],
                                                                                   message_inference_request_id: owner.select(:id))
              target = Legion::Data::Models::LLM::Message.where(message.slice(:id, :uuid, :conversation_id))
                                                         .where(role: 'assistant', message_inference_request_id: response.select(:message_inference_request_id))
              changed = target.where(message_inference_response_id: nil).update(message_inference_response_id: response_id)
              Legion::Extensions::Llm::Ledger::Runners::Messages.invalidate(id: message[:id], uuid: message[:uuid])
              return if changed.positive? || target.where(message_inference_response_id: response_id).any?

              raise Sequel::NoMatchingRow, 'Ledger response message owner changed'
            end

            # ─── Stable Identifiers ────────────────────────────────────────

            def stable_uuid(value)
              raw = value.to_s
              return raw if raw.length <= 36

              hex = Digest::SHA256.hexdigest(raw)[0, 32]
              "#{hex[0, 8]}-#{hex[8, 4]}-#{hex[12, 4]}-#{hex[16, 4]}-#{hex[20, 12]}"
            end

            # ─── Request Ref ───────────────────────────────────────────────

            def request_ref(body)
              body[:__ledger_request_ref] ||=
                reference(body, :request_id, :request_ref) ||
                correlation_id(body) ||
                (body[:__ledger_generated_request_ref] ||= SecureRandom.uuid)
            end

            # ─── Field Extractors ──────────────────────────────────────────

            def provider(body)
              (body[:provider] || body.dig(:routing, :provider)).to_s
            end

            def provider_instance(body)
              body[:provider_instance] || body.dig(:routing, :provider_instance) || body.dig(:routing, :instance)
            end

            def model_id(body)
              body[:model_id] || body[:model_key] || body.dig(:routing, :model)
            end

            def tier(body)
              body[:tier] || body.dig(:routing, :tier)
            end

            def operation(body)
              (body[:operation] || body[:request_type] || body.dig(:routing, :operation) ||
                body.dig(:headers, :'x-legion-llm-request-type') || 'chat').to_s
            end

            def correlation_id(body)
              reference(body, :correlation_id, :correlation_ref) || body.dig(:tracing, :correlation_id)
            end

            def tokens(body)
              raw = body[:tokens] || body
              input = integer(raw[:input_tokens] || raw[:input])
              output = integer(raw[:output_tokens] || raw[:output])
              thinking = integer(raw[:thinking_tokens] || raw[:thinking])
              total = integer(raw[:total_tokens] || raw[:total])
              total = input + output if total.zero?
              { input_tokens: input, output_tokens: output, thinking_tokens: thinking, total_tokens: total }
            end

            def cost_usd(body)
              raw = body[:cost_usd] || body.dig(:cost, :estimated_usd) || body.dig(:cost, :usd)
              raw.to_f
            end

            def billing(body)
              body[:billing] || body[:cost] || {}
            end

            def finish_reason(body)
              return body[:finish_reason] if body[:finish_reason]
              return nil unless body[:response].is_a?(Hash)

              body.dig(:response, :finish_reason) || body.dig(:response, :stop, :reason)
            end

            def classification_level(body)
              raw = body[:classification_level] || body.dig(:classification, :level)
              return 'internal' if raw.nil? || raw.to_s.empty?

              normalized = raw.to_s.downcase
              ALLOWED_CLASSIFICATION_LEVELS.include?(normalized) ? normalized : 'internal'
            end

            def caller_type(body)
              raw_type = body[:caller_type] ||
                         body.dig(:identity, :type) ||
                         body.dig(:caller, :requested_by, :type) ||
                         body.dig(:caller, :source)
              return Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.normalize_caller(body: body, headers: {})[:type] if present?(raw_type)

              nil
            end

            def runtime_caller_class(body)
              body.dig(:caller, :class) || body.dig(:caller, :caller_class) ||
                body.dig(:caller, :source_class) || body[:runtime_caller_class]
            end

            def runtime_caller_client(body)
              body.dig(:caller, :client) || body.dig(:caller, :user_agent) ||
                body[:runtime_caller_client]
            end

            def recorded_at(body)
              body[:recorded_at] || body[:timestamp] || body.dig(:timestamps, :returned) ||
                body.dig(:timestamps, :provider_end) || Time.now.utc
            end

            # ─── Response Extraction ───────────────────────────────────────

            def visible_response(body)
              response = body[:response] || body[:response_content] || body[:content]
              return nil if response.nil? || (response.is_a?(Hash) && response.empty?)

              if response.is_a?(String)
                clean, _thinking = extract_inline_thinking(response)
                return { content: clean }
              end
              return { content: response[:content] } if response.is_a?(Hash) && response.key?(:content)

              response.is_a?(Hash) ? response.except(:thinking) : { content: response.to_s }
            end

            def thinking_response(body)
              thinking = body[:response_thinking] || body[:thinking]
              thinking ||= body.dig(:response, :thinking) if body[:response].is_a?(Hash)
              if thinking
                return { content: thinking } if thinking.is_a?(String)

                return thinking
              end

              content_str = body[:response_content] || body[:response] || body[:content]
              return nil unless content_str.is_a?(String)

              _clean, extracted = extract_inline_thinking(content_str)
              extracted ? { content: extracted } : nil
            end

            def response_content(body)
              vis = visible_response(body)
              return nil unless vis

              stringify_content(vis[:content] || vis.dig(:message, :content))
            end

            # A client returning a tool result may include an earlier user in
            # the transcript. Only the terminal item belongs to this request.
            def request_input(body:, **)
              messages = body.dig(:request, :messages) || body[:messages]
              message = Array(messages).last
              if message.nil?
                content = body[:prompt] || body[:text]
                message = { role: 'user', content: content }
              end
              return unless message.is_a?(Hash)

              role = message[:role].to_s
              content = message[:content]
              if message[:type].to_s == 'function_call_output'
                role = 'tool'
                content = message[:output]
              elsif message[:tool_call_id] || TOOL_RESULT_TYPES.include?(message[:type].to_s) ||
                    (content.is_a?(Array) && content.any? { |part| part.is_a?(Hash) && TOOL_RESULT_TYPES.include?(part[:type].to_s) })
                role = 'tool'
              end
              role = 'user' if role.empty? && !message[:type]
              return if role.empty? || (role == 'user' && (!present?(content) || (content.is_a?(String) && content.strip.empty?)))

              { role: role, content: stringify_content(content) }
            end

            def request_payload(body)
              body[:request] || body[:messages]
            end

            # ─── Context Accounting ────────────────────────────────────────

            def context_accounting(body)
              raw = body[:context_accounting] || body.dig(:audit, :context_accounting)
              raw.is_a?(Hash) ? raw : {}
            end

            def context_accounting_metric_columns(body)
              accounting = context_accounting(body)
              tokens = accounting[:tokens] || {}
              counts = accounting[:counts] || {}
              {
                request_message_estimated_tokens:      integer(tokens[:request_message_estimated_tokens]),
                loaded_history_estimated_tokens:       integer(tokens[:loaded_history_estimated_tokens]),
                curated_history_estimated_tokens:      integer(tokens[:curated_history_estimated_tokens]),
                curation_saved_estimated_tokens:       integer(tokens[:curation_saved_estimated_tokens]),
                stripped_thinking_estimated_tokens:    integer(tokens[:stripped_thinking_estimated_tokens]),
                archived_history_estimated_tokens:     integer(tokens[:archived_history_estimated_tokens]),
                archive_saved_estimated_tokens:        integer(tokens[:archive_saved_estimated_tokens]),
                context_window_saved_estimated_tokens: integer(tokens[:context_window_saved_estimated_tokens]),
                rag_injected_estimated_tokens:         integer(tokens[:rag_injected_estimated_tokens]),
                system_prompt_estimated_tokens:        integer(tokens[:system_prompt_estimated_tokens]),
                baseline_system_estimated_tokens:      integer(tokens[:baseline_system_estimated_tokens]),
                tool_definition_estimated_tokens:      integer(tokens[:tool_definition_estimated_tokens]),
                final_context_estimated_tokens:        integer(tokens[:final_context_estimated_tokens]),
                loaded_history_message_count:          integer(counts[:loaded_history_message_count]),
                curated_history_message_count:         integer(counts[:curated_history_message_count]),
                archived_history_message_count:        integer(counts[:archived_history_message_count]),
                stripped_thinking_message_count:       integer(counts[:stripped_thinking_message_count]),
                context_window_message_count_before:   integer(counts[:context_window_message_count_before]),
                context_window_message_count_after:    integer(counts[:context_window_message_count_after]),
                rag_entry_count:                       integer(counts[:rag_entry_count]),
                tool_definition_count:                 integer(counts[:tool_definition_count]),
                context_accounting_status:             (accounting[:status] || 'missing').to_s,
                context_accounting_json:               accounting.empty? ? nil : storage_json_dump(accounting)
              }
            end

            # ─── Upsert Guards ─────────────────────────────────────────────

            def update_if_missing(updates, existing, key, value)
              updates[key] = value if existing[key].nil? && upsert_guard?(value)
            end

            def fill_json(updates:, existing:, key:, **)
              stored = existing[key]
              return unless stored.nil? || ['', '{}', 'null'].include?(stored)

              value = yield
              updates[key] = value if upsert_guard?(value)
            end

            def upsert_guard?(value)
              return false if value.nil?
              return false if value.is_a?(String) && value.strip.empty?
              return false if value.to_s == '{}'

              true
            end

            def richer_context_accounting?(existing_status, incoming_status)
              CONTEXT_ACCOUNTING_STATUS_RANK.fetch(incoming_status, 0) >=
                CONTEXT_ACCOUNTING_STATUS_RANK.fetch(existing_status, 0)
            end

            # ─── Content Hashing ───────────────────────────────────────────

            def resolve_request_content_hash(body)
              return body[:request_content_hash] if present?(body[:request_content_hash])

              compute_content_hash(body.dig(:request, :content) || body.dig(:audit, :request_content))
            end

            def resolve_response_content_hash(body)
              return body[:response_content_hash] if present?(body[:response_content_hash])

              compute_content_hash(body[:response_content] || body.dig(:audit, :response_content))
            end

            def compute_content_hash(content)
              return nil if content.nil? || content.to_s.empty?

              Digest::SHA256.hexdigest(json_dump(content))[0..31]
            end

            # ─── Parent Request Resolution ─────────────────────────────────

            def resolve_parent_request_id(body)
              parent_ref = body[:parent_request_id] || body.dig(:context, :parent_request_id) ||
                           body.dig(:caller, :parent_request_ref)
              return nil unless present?(parent_ref)

              if parent_ref.is_a?(Integer)
                parent_ref
              else
                parent = Legion::Extensions::Llm::Ledger::Helpers::Common.unique_request(request_ref: parent_ref)
                parent&.[](:id)
              end
            end

            # ─── PHI Protection ────────────────────────────────────────────

            def phi_protect(json_string, is_phi)
              return json_string unless is_phi && crypt_available?

              Legion::Crypt.encrypt(json_string)
            rescue StandardError => e
              handle_exception(e, level: :warn, handled: true, operation: 'prompts.phi_encrypt')
              json_string
            end

            def crypt_available?
              defined?(Legion::Crypt) && Legion::Crypt.respond_to?(:encrypt)
            end

            # ─── Thinking Extraction ───────────────────────────────────────

            def extract_inline_thinking(text)
              extraction = Legion::Extensions::Llm::Responses::ThinkingExtractor.extract(text)
              [extraction.content, extraction.thinking]
            end

            # ─── JSON / String Utilities ───────────────────────────────────

            def json_dump(value)
              Legion::JSON.dump(value) # rubocop:disable Legion/HelperMigration/DirectJson
            end

            def storage_json_dump(value)
              Legion::JSON.dump(value) # rubocop:disable Legion/HelperMigration/DirectJson
            end

            def stringify_content(content)
              return nil if content.nil?
              return content if content.is_a?(String)

              json_dump(content)
            end

            def request_payload_json(body)
              payload = request_payload(body)
              return nil unless payload

              is_phi = body[:contains_phi] || false
              phi_protect(storage_json_dump(payload), is_phi)
            end

            # ─── Sequence / Utility ────────────────────────────────────────

            def next_message_seq(conversation)
              Legion::Data::Models::LLM::Message.where(conversation_id: conversation[:id]).max(:seq).to_i + 1
            end

            def cached_identity_refs(body)
              body[:__identity_refs] ||
                Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.resolve_refs(body: body, headers: {})
            end

            def cached_canonical_name(body)
              body[:__identity_canonical_name] ||
                Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.canonical_name(body: body, headers: {})
            end

            def reference(body, *keys)
              keys.lazy.map { |key| body[key] }.find { |value| present?(value) }&.to_s
            end

            def present?(value)
              !value.nil? && !(value.respond_to?(:empty?) && value.empty?)
            end

            def integer(value, default: 0)
              return default if value.nil?

              value.to_i
            end

            # ─── Legacy Interface Support ──────────────────────────────────
            # These methods preserve the old runner's interface so existing specs
            # that test private methods via .send still pass.

            def official_context_payload(body, ctx, props, headers)
              {
                message_id:          props[:message_id] || body[:message_id] || ctx[:message_id],
                correlation_id:      props[:correlation_id] || body[:correlation_id],
                conversation_id:     ctx[:conversation_id] || body[:conversation_id] || headers['x-legion-llm-conversation-id'],
                response_message_id: body[:response_message_id],
                request_id:          ctx[:request_id] || body[:request_id] || headers['x-legion-llm-request-id'],
                exchange_id:         ctx[:exchange_id] || body[:exchange_id]
              }
            end

            def official_identity_payload(body, headers)
              normalized = Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution.normalize_caller(body: body, headers: headers)
              {
                caller_identity:       normalized[:identity],
                caller_type:           normalized[:type],
                __header_principal_id: normalized[:principal_id],
                __header_identity_id:  normalized[:identity_id]
              }.compact
            end

            # rubocop:enable Legion/Extension/RunnerReturnHash

            include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                        Legion::Extensions::Helpers.const_defined?(:Lex, false)
          end
        end
      end
    end
  end
end
