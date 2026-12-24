# frozen_string_literal: true

RSpec.describe Legion::Extensions::Llm::Ledger::Runners::Metering do
  let(:payload) do
    {
      message_context:   {
        conversation_id:   'conv_123',
        message_id:        'msg_005',
        parent_message_id: 'msg_004',
        message_seq:       5,
        request_id:        'req_abc',
        exchange_id:       'exch_001'
      },
      request_type:      'chat',
      tier:              'fleet',
      provider:          'ollama',
      provider_instance: 'local',
      model_id:          'qwen3.5:27b',
      node_id:           'laptop-matt-01',
      worker_id:         'gpu-h100-01',
      agent_id:          'gaia',
      task_id:           'task_abc',
      input_tokens:      42,
      output_tokens:     28,
      thinking_tokens:   0,
      total_tokens:      70,
      latency_ms:        1245,
      wall_clock_ms:     1300,
      cost_usd:          0.0,
      routing_reason:    'fleet_gpu_available',
      recorded_at:       '2026-04-08T14:30:01.300Z',
      billing:           {
        cost_center: 'engineering-platform',
        budget_id:   'budget_q1_2026'
      }
    }
  end

  let(:metadata) do
    {
      properties: {
        message_id:     'meter_abc123',
        correlation_id: 'req_abc'
      }
    }
  end

  describe '.find' do
    def publish_execution(ref:, client:, trace: nil, conversation: 'owner', parent: nil, exchange: ref)
      event = payload.merge(request_id: client, exchange_id: exchange, parent_request_id: parent,
                            message_context: { conversation_id: conversation, request_id: ref })
      result = described_class.insert(payload: event, metadata: { properties: { correlation_id: trace } })
      expect(result[:result]).to eq(:ok)
      Legion::Data::Models::LLM::MessageInferenceRequest[result.fetch(:request_id)]
    end

    def paired_event(execution:, client: 'client-turn')
      payload.merge(request_id: client, exchange_id: execution,
                    message_context: { conversation_id: 'owner', request_id: client, exchange_id: execution })
    end

    it 'uses one execution across matching audit, meter and tool deliveries without changing the public header' do
      [%w[a first], %w[b second]].each do |token, label|
        execution = "exch_#{token * 24}"
        event = paired_event(execution: execution)
        tool = event.merge(tool_call: { id: 'reused', index: 1, name: 'check', status: 'success', result: label, source: { type: 'mcp' } })
        header = { headers: { 'x-legion-llm-request-id' => 'client-turn' } }
        tools = Legion::Extensions::Llm::Ledger::Runners::Tools
        tools.insert(payload: tool, metadata: header)
        meter = described_class.insert(payload: event, metadata: header)
        prompt = Legion::Extensions::Llm::Ledger::Runners::Prompts.insert(payload: event, metadata: header)
        tools.insert(payload: tool, metadata: header)

        expect(meter.values_at(:request_id, :metric_id)).to eq(prompt.values_at(:request_id, :metric_id))
        expect(event.dig(:message_context, :request_id)).to eq('client-turn')
        expect(described_class.find(request_ref: execution).dig(:metric, :message_inference_request_id)).to eq(meter[:request_id])
        expect(Legion::Data::Models::LLM::ToolCall.where(message_inference_response_id: prompt[:response_id]).count).to eq(1)
      end
      expect(Legion::Data::Models::LLM::MessageInferenceMetric.count).to eq(2)
      expect(Legion::Data::Models::LLM::ToolCall.count).to eq(2)
      expect(described_class.find(request_ref: 'client-turn')).to eq(result: :not_found)
    end

    it 'retains the old context for unpaired or conflicting exchange fields' do
      event = paired_event(execution: "exch_#{'f' * 24}")
      result = described_class.insert(payload: event.merge(exchange_id: 'unmatched'))
      request = Legion::Data::Models::LLM::MessageInferenceRequest[result[:request_id]]
      expect(request.request_ref).to eq('client-turn')
      expect(described_class.find(request_ref: event[:exchange_id])).to eq(result: :not_found)
    end

    it 'rechecks a named parent on redelivery and requires a unique external reference' do
      execution = "exch_#{'a' * 24}"
      child = payload.merge(request_id: 'child', message_context: { request_id: 'child', conversation_id: 'service' },
                            caller: { parent_request_ref: 'client-turn' })
      before = described_class.insert(payload: child)
      current = Legion::Data::Models::LLM::MessageInferenceRequest[before[:request_id]]
      expect(current.parent_request_id).to be_nil
      parent = described_class.insert(payload: paired_event(execution: execution))
      described_class.insert(payload: child)
      expect(current.refresh.parent_request_id).to eq(parent[:request_id])

      described_class.insert(payload: paired_event(execution: "exch_#{'b' * 24}"))
      external = publish_execution(ref: 'unresolved', client: 'third', parent: 'client-turn')
      exact = publish_execution(ref: 'known', client: 'fourth', parent: execution)
      expect(external.parent_request_id).to be_nil
      expect(exact.parent_request_id).to eq(parent[:request_id])
      expect(current.refresh.parent_request_id).to eq(parent[:request_id])
    end

    it 'separates the full client reference from the transport correlation and deduplicates redelivery' do
      client = 'q' * 128
      first = publish_execution(ref: 'exch_one', client: client, trace: 'broker')
      repeat = publish_execution(ref: 'exch_one', client: client, trace: 'broker')
      expect(repeat.id).to eq(first.id)
      expect(first.values).to include(correlation_ref: client, correlation_id: 'broker', request_ref: 'exch_one', exchange_ref: 'exch_one')
      expect(described_class.find(request_ref: client)).to eq(described_class.find(request_ref: 'exch_one'))
      expect(described_class.find(request_ref: client)).to include(result: :ok)
      expect(described_class.find(request_ref: client[0, 64])).to eq(result: :not_found)
      expect(described_class.find(request_ref: 'broker')).to eq(result: :not_found)
    end

    it 'reevaluates a previously unique client reference and keeps both execution IDs addressable' do
      first = publish_execution(ref: 'exch_first', client: 'client')
      expect(described_class.find(request_ref: 'client')).to include(result: :ok)
      second = publish_execution(ref: 'exch_second', client: 'client', conversation: 'other')
      expect(described_class.find(request_ref: 'client')).to eq(result: :not_found)
      [first, second].each do |record|
        found = described_class.find(request_ref: record.request_ref)
        expect(found.dig(:metric, :message_inference_request_id)).to eq(record.id)
      end
      expect(Legion::Data::Models::LLM::MessageInferenceMetric.count).to eq(2)
    end

    it 'keeps canonical writes separate from colliding external references' do
      parent = publish_execution(ref: 'exch_parent', client: 'external')
      child = publish_execution(ref: 'exch_child', client: 'different', parent: 'exch_parent')
      expect(child.parent_request_id).to eq(parent.id)
      expect(Legion::Extensions::Llm::Ledger::Runners::Requests.fetch(ref: 'external')).to be_nil
      original = publish_execution(ref: 'external', client: 'external', exchange: nil)
      expect(original.id).not_to eq(parent.id)
      expect(described_class.find(request_ref: 'external')).to eq(result: :not_found)
      expect(described_class.find(request_ref: 'exch_parent')).to include(result: :ok)
    end

    it 'preserves old direct and UUID-only references without promoting tracing values' do
      legacy = 'legacy' * 10
      row = publish_execution(ref: legacy, client: nil, trace: 'earlier', exchange: nil)
      expect(described_class.find(request_ref: legacy)).to include(result: :ok)
      row.update(request_ref: nil)
      expect(described_class.find(request_ref: legacy)).to include(result: :ok)
      expect(described_class.find(request_ref: 'earlier')).to eq(result: :not_found)
      publish_execution(ref: 'exch_legacy', client: nil, trace: 'mirrored')
      expect(described_class.find(request_ref: 'mirrored')).to eq(result: :not_found)
    end

    it 'keeps each reference independent at the column boundary and reports invalid metadata without logging it' do
      schema = Legion::Data::Models::LLM::MessageInferenceRequest.db_schema
      trace = 'Ω' * schema.fetch(:correlation_id).fetch(:max_length)
      client = 'Ω' * schema.fetch(:correlation_ref).fetch(:max_length)
      logger = Legion::Extensions::Llm::Ledger::Runners::Prompts.log
      warnings = []
      allow(logger).to receive(:warn) { |line| warnings << line }

      first = publish_execution(ref: 'exch_maximum', client: client, trace: trace)
      expect(first.values).to include(correlation_ref: client, correlation_id: trace)
      expect(warnings).to be_empty

      second = publish_execution(ref: 'exch_invalid_trace', client: 'valid-client', trace: "#{trace}1")
      expect(second.values).to include(correlation_ref: 'valid-client', correlation_id: nil)
      expect(described_class.find(request_ref: 'valid-client')).to include(result: :ok)
      third = publish_execution(ref: 'exch_invalid_client', client: "#{client}1", trace: 'valid-trace')
      expect(third.values).to include(correlation_ref: 'valid-trace', correlation_id: 'valid-trace')
      expect(described_class.find(request_ref: 'valid-trace')).to eq(result: :not_found)
      expect(described_class.find(request_ref: client).dig(:metric, :message_inference_request_id)).to eq(first.id)
      expect(warnings).to include(a_string_including('field=correlation_id', 'reason=too_long'),
                                  a_string_including('field=correlation_ref', 'reason=too_long'))
      expect(warnings.join).not_to include('Ω')
    end

    it 'keeps the first valid trace on redelivery and allows a later valid trace to fill an absent value' do
      first = publish_execution(ref: 'exch_malformed', client: 'reference', trace: "bad\0suffix")
      expect(first.correlation_id).to be_nil
      second = publish_execution(ref: 'exch_malformed', client: 'reference', trace: 'retained')
      third = publish_execution(ref: 'exch_malformed', client: 'reference', trace: 'q' * 129)
      expect(second.id).to eq(first.id)
      expect(third.values).to include(id: first.id, correlation_ref: 'reference', correlation_id: 'retained')
      expect(Legion::Data::Models::LLM::MessageInferenceMetric.count).to eq(1)
    end

    it 'never shortens an invalid client reference and requires the execution to agree' do
      [' ', "nul\0suffix", 'q' * 129].each_with_index do |value, index|
        row = publish_execution(ref: "invalid_#{index}", client: value)
        expect(row.correlation_ref).to be_nil
      end
      publish_execution(ref: 'exch_wrong', client: 'wrong', exchange: 'different')
      expect(described_class.find(request_ref: 'wrong')).to eq(result: :not_found)
      expect(described_class.find(request_ref: 'q' * 128)).to eq(result: :not_found)
    end

    it 'withholds a previously matched client reference after expiry or loss of shared access' do
      expired = publish_execution(ref: 'exch_expired', client: 'expiring')
      hidden = publish_execution(ref: 'exch_hidden', client: 'restricted', conversation: 'separate')
      expect(described_class.find(request_ref: 'expiring')).to include(result: :ok)
      expect(described_class.find(request_ref: 'restricted')).to include(result: :ok)
      Legion::Data::Models::LLM::Conversation[expired.conversation_id].update(expires_at: Time.now.utc - 60)
      hidden.update(access_scope: 'private')
      expect(described_class.find(request_ref: 'expiring')).to eq(result: :not_found)
      expect(described_class.find(request_ref: 'restricted')).to eq(result: :not_found)
    end
  end

  describe '.insert' do
    it 'inserts official lifecycle metric rows and returns ok' do
      result = described_class.insert(payload: payload, metadata: metadata)
      expect(result).to include(result: :ok)

      request = Legion::Data::Models::LLM::MessageInferenceRequest.first
      response = Legion::Data::Models::LLM::MessageInferenceResponse.first
      metric = Legion::Data::Models::LLM::MessageInferenceMetric.first

      expect(request[:request_ref]).to eq('req_abc')
      expect(request[:operation]).to eq('chat')
      expect(response[:provider]).to eq('ollama')
      expect(response[:provider_instance]).to eq('local')
      expect(response[:model_key]).to eq('qwen3.5:27b')
      expect(response[:dispatch_path]).to eq('fleet')
      expect(metric[:input_tokens]).to eq(42)
      expect(metric[:output_tokens]).to eq(28)
      expect(metric[:thinking_tokens]).to eq(0)
      expect(metric[:total_tokens]).to eq(70)
      expect(metric[:latency_ms]).to eq(1245)
      expect(metric[:wall_clock_ms]).to eq(1300)
      expect(metric[:cost_center]).to eq('engineering-platform')
      expect(metric[:budget_key]).to eq('budget_q1_2026')
    end

    it 'is idempotent on second insert with same message_id' do
      described_class.insert(payload: payload, metadata: metadata)
      result = described_class.insert(payload: payload, metadata: metadata)

      expect(result).to include(result: :ok)
      expect(Legion::Data::Models::LLM::MessageInferenceMetric.count).to eq(1)
    end

    it 'handles nil billing block' do
      payload.delete(:billing)
      result = described_class.insert(payload: payload, metadata: metadata)
      expect(result).to include(result: :ok)

      row = Legion::Data::Models::LLM::MessageInferenceMetric.first
      expect(row[:cost_center]).to be_nil
      expect(row[:budget_key]).to be_nil
    end

    it 'stores zero thinking_tokens' do
      payload[:thinking_tokens] = 0
      described_class.insert(payload: payload, metadata: metadata)
      row = Legion::Data::Models::LLM::MessageInferenceMetric.first
      expect(row[:thinking_tokens]).to eq(0)
    end

    it 'converts nil token values to zero' do
      payload[:thinking_tokens] = nil
      described_class.insert(payload: payload, metadata: metadata)
      row = Legion::Data::Models::LLM::MessageInferenceMetric.first
      expect(row[:thinking_tokens]).to eq(0)
    end

    it 'prefers current transport publisher identity over stale caller ids' do
      payload[:caller] = {
        requested_by: {
          id:       'system:system',
          identity: 'system',
          type:     'service'
        }
      }
      payload[:identity] = { identity: 'matt@example.com', type: 'human' }
      metadata[:headers] = {
        'x-legion-identity'    => 'matt@example.com',
        'x-legion-caller-type' => 'human'
      }

      result = described_class.insert(payload: payload, metadata: metadata)
      expect(result[:result]).to eq(:ok)

      row = Legion::Data::Models::LLM::MessageInferenceRequest.first
      expect(row[:identity_canonical_name]).to eq('matt@example.com')
      expect(row[:runtime_caller_type]).to eq('human')
    end

    it 'prefers normalized event identity over ambiguous display identity' do
      payload[:caller] = { requested_by: { identity: 'system', type: 'service' } }
      payload[:identity] = { identity: 'matt@example.com', type: 'human' }

      result = described_class.insert(payload: payload, metadata: metadata)
      expect(result[:result]).to eq(:ok)

      row = Legion::Data::Models::LLM::MessageInferenceRequest.first
      expect(row[:identity_canonical_name]).to eq('matt@example.com')
      expect(row[:runtime_caller_type]).to eq('human')
    end
  end

  # PRESERVATION CONTRACT — verify runtime invariants before the runner rewrite.
  # Each spec must continue to pass after persistence is extracted into helpers.
  describe 'preservation contract' do
    # All assertions use Legion::Data::Models::LLM::X directly.

    let(:metering_metadata) do
      { properties: { message_id: 'meter_abc123', correlation_id: 'req-ordered' } }
    end

    let(:prompt_metadata) do
      {
        properties: { message_id: 'audit_prompt_123', correlation_id: 'req-ordered', content_encoding: 'identity' },
        headers:    {
          'x-legion-retention'        => 'default',
          'x-legion-contains-phi'     => 'false',
          'x-legion-classification'   => 'internal',
          'x-legion-llm-request-type' => 'chat'
        }
      }
    end

    let(:prompt_payload) do
      {
        message_context: { conversation_id: 'conv_123', request_id: request_id },
        routing:         { provider: 'ollama', model: 'qwen3.5:27b', tier: 'fleet', instance: 'local' },
        tokens:          { input: 42, output: 28, total: 70 },
        request:         { messages: [{ role: 'user', content: 'Hello' }] },
        response:        { message: { role: 'assistant', content: 'Hi' } }
      }
    end

    let(:metering_payload) do
      {
        message_context: { conversation_id: 'conv_123', request_id: request_id },
        request_type:    'chat',
        provider:        'ollama',
        model_id:        'qwen3.5:27b',
        input_tokens:    42,
        output_tokens:   28,
        total_tokens:    70
      }
    end

    let(:thin_metering_payload) do
      { provider: 'ollama', model_id: 'qwen3.5:27b', input_tokens: 10, output_tokens: 5, total_tokens: 15 }
    end
    let(:thin_metering_metadata) { { properties: { message_id: 'thin-1' } } }

    context 'cross-runner ordering invariants' do
      let(:request_id) { 'req-ordered' }

      let(:prompts) { Legion::Extensions::Llm::Ledger::Runners::Prompts }
      let(:request_row) { Legion::Data::Models::LLM::MessageInferenceRequest.first }
      let(:response_row) { Legion::Data::Models::LLM::MessageInferenceResponse.first }
      let(:audit) do
        prompt_payload.except(:request, :response).merge(
          messages: [{ role: 'user', content: 'First' }, { role: 'assistant', content: 'Second' }, { role: 'user', content: 'Last' }],
          response_content: 'Answer', response_thinking: { content: 'Synthetic fixture' }
        )
      end

      it 'fills the original JSON and message count when the prompt follows metadata-only metering' do
        described_class.insert(payload: metering_payload, metadata: metering_metadata)
        prompts.insert(payload: audit, metadata: prompt_metadata)
        prompts.insert(payload: audit, metadata: prompt_metadata)
        described_class.insert(payload: metering_payload, metadata: metering_metadata)

        expect(request_row[:context_message_count]).to eq(3)
        expect(Legion::JSON.load(request_row[:request_json])).to eq(audit[:messages])
        expect(Legion::JSON.load(response_row[:response_json])).to eq(content: 'Answer')
        expect(Legion::JSON.load(response_row[:response_thinking_json])).to eq(audit[:response_thinking])
        expect(Legion::Data::Models::LLM::Message.count).to eq(2)
        expect(Legion::Data::Models::LLM::MessageInferenceMetric.count).to eq(1)
      end

      it 'completes a request upsert when metering inserts between the audit lookup and insert' do
        requests = Legion::Extensions::Llm::Ledger::Runners::Requests
        # A stale lookup forces the real UUID conflict path on the request only.
        described_class.insert(payload: metering_payload, metadata: metering_metadata)
        allow(requests).to receive(:fetch).and_call_original
        allow(requests).to receive(:fetch).with(ref: request_id).and_return(nil)
        prompts.insert(payload: prompt_payload, metadata: prompt_metadata)

        expect(Legion::JSON.load(request_row[:request_json])).to eq(prompt_payload[:request])
        expect(request_row[:context_message_count]).to eq(1)
        expect(Legion::JSON.load(response_row[:response_json])).to eq(prompt_payload[:response])
      end

      it 'leaves an existing audit intact when a different payload arrives for the same reference' do
        prompts.insert(payload: audit, metadata: prompt_metadata)
        described_class.insert(payload: metering_payload, metadata: metering_metadata)
        prompts.insert(payload: prompt_payload, metadata: prompt_metadata)

        expect(request_row[:context_message_count]).to eq(3)
        expect(Legion::JSON.load(request_row[:request_json])).to eq(audit[:messages])
        expect(Legion::JSON.load(response_row[:response_json])).to eq(content: 'Answer')
      end

      it 'protects late payloads the same way as first delivery' do
        stub_const('Legion::Crypt', Module.new)
        allow(Legion::Crypt).to receive(:encrypt).and_return('protected')
        prompt_metadata[:headers]['x-legion-contains-phi'] = 'true'
        described_class.insert(payload: metering_payload, metadata: metering_metadata)
        prompts.insert(payload: audit, metadata: prompt_metadata)

        expect(request_row[:request_json]).to eq('protected')
        expect(response_row[:response_json]).to eq('protected')
        expect(response_row[:response_thinking_json]).to eq('protected')
      end

      it 'keeps one request, one response, one metric for prompt-first' do
        Legion::Extensions::Llm::Ledger::Runners::Prompts.insert(
          payload:  prompt_payload,
          metadata: prompt_metadata
        )
        described_class.insert(payload: metering_payload, metadata: metering_metadata)

        expect(Legion::Data::Models::LLM::MessageInferenceRequest.count).to eq(1)
        expect(Legion::Data::Models::LLM::MessageInferenceResponse.count).to eq(1)
        expect(Legion::Data::Models::LLM::MessageInferenceMetric.count).to eq(1)
      end

      it 'keeps one request, one response, one metric for metering-first' do
        described_class.insert(payload: metering_payload, metadata: metering_metadata)
        Legion::Extensions::Llm::Ledger::Runners::Prompts.insert(
          payload:  prompt_payload,
          metadata: prompt_metadata
        )

        expect(Legion::Data::Models::LLM::MessageInferenceRequest.count).to eq(1)
        expect(Legion::Data::Models::LLM::MessageInferenceResponse.count).to eq(1)
        expect(Legion::Data::Models::LLM::MessageInferenceMetric.count).to eq(1)
      end
    end

    context 'idempotency and redelivery' do
      let(:request_id) { 'req-audit-1' }

      it 'is idempotent when the same metering payload is delivered twice' do
        2.times { described_class.insert(payload: metering_payload, metadata: metering_metadata) }
        expect(Legion::Data::Models::LLM::MessageInferenceMetric.count).to eq(1)
      end

      it 'is idempotent when the same prompt payload is delivered twice' do
        2.times do
          Legion::Extensions::Llm::Ledger::Runners::Prompts.insert(
            payload:  prompt_payload,
            metadata: prompt_metadata
          )
        end
        expect(Legion::Data::Models::LLM::MessageInferenceRequest.count).to eq(1)
      end
    end

    context 'string-keyed headers resolution' do
      let(:request_id) { 'req-headers-1' }

      it 'continues to resolve routing fields from string-keyed headers' do
        payload = { request_id: request_id, input_tokens: 10, output_tokens: 5 }
        metadata = {
          headers:    {
            'x-legion-llm-provider' => 'vllm',
            'x-legion-llm-model'    => 'gemma-4-31b-it',
            'x-legion-llm-tier'     => 'direct'
          },
          properties: { message_id: 'hdr-1' }
        }

        result = described_class.insert(payload: payload, metadata: metadata)
        metric = Legion::Data::Models::LLM::MessageInferenceMetric.first

        expect(result[:result]).to eq(:ok)
        expect(metric.provider).to eq('vllm')
        expect(metric.model_key).to eq('gemma-4-31b-it')
        expect(metric.tier).to eq('direct')
      end
    end

    context 'thin metering payloads' do
      it 'does not create llm_messages rows for thin metering-only payloads' do
        described_class.insert(payload: thin_metering_payload, metadata: thin_metering_metadata)
        expect(Legion::Data::Models::LLM::Message.count).to eq(0)
      end

      it 'preserves orphaned lifecycle behavior for thin metering with no correlating ids' do
        described_class.insert(payload: thin_metering_payload, metadata: thin_metering_metadata)

        expect(Legion::Data::Models::LLM::MessageInferenceRequest.count).to eq(1)
        expect(Legion::Data::Models::LLM::MessageInferenceResponse.count).to eq(1)
        expect(Legion::Data::Models::LLM::MessageInferenceMetric.count).to eq(1)
      end
    end

    context 'kwargs contract' do
      let(:request_id) { 'req-kwargs-1' }

      it 'accepts kwargs entrypoints for metering writes' do
        result = described_class.insert(payload: metering_payload, metadata: metering_metadata, ignored: 'ok')
        expect(result[:result]).to eq(:ok)
      end
    end

    context 'route attempt preservation' do
      let(:request_id) { 'req-route-1' }

      it 'does not create route attempts for metering without route_attempt_details' do
        described_class.insert(payload: metering_payload, metadata: metering_metadata)
        expect(Legion::Data::Models::LLM::RouteAttempt.count).to eq(0)
      end
    end

    context 'conversation dedup' do
      let(:request_id) { 'req-conv-dedup-1' }

      it 'preserves mixed conversation id semantics across identifier formats' do
        conv_a_payload = metering_payload.merge(
          message_context: { conversation_id: 'conv_23b2e22115f141b5', request_id: 'req-conv-a' },
          provider:        'ollama'
        )
        conv_a_metadata = { properties: { message_id: 'conv-a-m', correlation_id: 'req-conv-a' } }
        conv_b_payload = metering_payload.merge(
          message_context: { conversation_id: '7bf0dcda-c2c3-4e3a-92af-665af3292c56', request_id: 'req-conv-b' },
          provider:        'ollama'
        )
        conv_b_metadata = { properties: { message_id: 'conv-b-m', correlation_id: 'req-conv-b' } }

        described_class.insert(payload: conv_a_payload, metadata: conv_a_metadata)
        described_class.insert(payload: conv_b_payload, metadata: conv_b_metadata)

        expect(Legion::Data::Models::LLM::Conversation.count).to eq(2)
      end
    end
  end
end
