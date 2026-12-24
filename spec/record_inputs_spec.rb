# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Ledger::Helpers::RecordInputs do
  let(:runners) { Legion::Extensions::Llm::Ledger::Runners }
  let(:models) { Legion::Data::Models::LLM }
  let(:flat) do
    { 'message_id' => 'delivery', 'correlation_id' => 'trace', 'routing_key' => 'audit.example',
      'x-legion-retention' => 'session_only', 'legion_protocol_version' => '2', 'x-legion-future-header' => 'preserved',
      'messages' => [{ 'role' => 'user', 'content' => 'Decoded' }] }.freeze
  end
  let(:explicit) do
    { 'headers'    => { 'x-legion-retention': 'days_30', 'new-delivery-header' => 'kept' },
      'properties' => { 'message_id' => 'supplied', 'app_id' => 'writer', 'future' => { 'nested' => 7 } },
      'opaque'     => %w[a b] }.freeze
  end

  # Stop immediately after the native writer has normalized the record.
  # The other examples also assert real inserts and failure propagation.
  def captured(**, &)
    allow(described_class).to receive(:normalize_insert_args).and_wrap_original do |original, **args|
      throw :normalized, original.call(**args)
    end
    catch(:normalized, &)
  end

  {
    Metering: :write_metering_record, Prompts: :write_prompt_record, Tools: :write_tool_record,
    Skills: :write_skill_record, RegistryAvailability: :write_registry_availability_record, Escalations: :write_escalation_record
  }.each do |name, operation|
    context name.to_s do
      let(:writer) { runners.const_get(name, false) }

      it 'shares one native envelope for both positional hashes and keyword calls' do
        before = Legion::JSON.dump([flat, explicit])
        direct = captured { writer.insert(payload: flat, metadata: explicit) }
        expect(captured { writer.public_send(operation, flat, explicit) }).to eq(direct)
        expect(captured { writer.public_send(operation, flat, metadata: explicit) }).to eq(direct)
        expect(captured { writer.public_send(operation, flat, {}, metadata: explicit) }).to eq(direct)
        expect(captured { writer.public_send(operation, { wrong: true }, explicit, payload: flat) }).to eq(direct)
        expect(captured { writer.public_send(operation, { wrong: true }, {}, payload: flat, metadata: explicit) }).to eq(direct)
        expect(captured { writer.public_send(operation, { wrong: true }, {}, **{ 'payload' => flat, 'metadata' => explicit }) }).to eq(direct)
        expect(captured { writer.insert(**{ 'payload' => flat, 'metadata' => explicit }) }).to eq(direct)
        body, metadata = direct
        expect(body.dig(:messages, 0, :content)).to eq('Decoded')
        expect(metadata[:headers]).to eq('x-legion-retention' => 'days_30', 'new-delivery-header' => 'kept')
        expect(metadata[:properties]).to eq(message_id: 'supplied', app_id: 'writer', future: { 'nested' => 7 })
        expect(metadata['opaque']).to eq(%w[a b])
        expect(Legion::JSON.dump([flat, explicit])).to eq(before)
      end

      it 'supports inline headers, including unknown names, without replacing explicit properties' do
        bare = captured { writer.public_send(operation, flat) }
        expect(bare.last.fetch(:headers)).to eq('x-legion-retention' => 'session_only', 'legion_protocol_version' => '2',
                                                'x-legion-future-header' => 'preserved')
        record = captured { writer.public_send(operation, flat, metadata: { headers: {} }) }
        expect(record.first).to eq(bare.first)
        envelope = captured { writer.public_send(operation, flat, { headers: {}, properties: { app_id: 'origin' } }) }
        expect(envelope.last.fetch(:headers)).to eq(bare.last.fetch(:headers))
        expect(envelope.last.fetch(:properties)).to eq(app_id: 'origin')
        flattened = captured { writer.public_send(operation, **flat) }
        expect(flattened).to eq(captured { writer.insert(**flat) })
        expect(flattened.last.fetch(:properties)).to include(message_id: 'delivery', correlation_id: 'trace', routing_key: 'audit.example')
        collision = captured { writer.public_send(operation, **flat, metadata: explicit) }
        expect(collision.last.fetch(:properties)).to include(message_id: 'supplied', correlation_id: 'trace', app_id: 'writer')
      end

      it 'rejects invalid decoded shapes before persistence' do
        expect { writer.public_send(operation, 'not decoded') }.to raise_error(ArgumentError, /decoded Ledger record/)
        expect { writer.public_send(operation, {}) }.to raise_error(ArgumentError, /decoded Ledger record/)
        expect { writer.public_send(operation, [], {}) }.to raise_error(ArgumentError, /decoded Ledger record/)
        expect { writer.public_send(operation, flat, {}, {}) }.to raise_error(ArgumentError)
        expect { writer.public_send(operation, flat, []) }.to raise_error(ArgumentError, /metadata/)
        expect { writer.public_send(operation, flat, metadata: { headers: false }) }.to raise_error(ArgumentError, /headers/)
        expect { writer.insert(payload: flat, metadata: { 'properties' => [] }) }.to raise_error(ArgumentError, /properties/)
      end
    end
  end

  it 'uses the keyword policy and the correct nested body at the actual storage boundary' do
    data = flat.merge('request_id' => 'request-1', 'conversation_id' => 'thread-1', 'response_content' => 'Confirmed')
    runners::Prompts.write_prompt_record(data, { headers: { 'x-legion-retention' => 'days_90' } }, metadata: explicit)
    expect(models::Conversation.first.retention_policy).to eq('days_30')
    expect(models::Message.order(:seq).select_map(:content)).to eq(%w[Decoded Confirmed])
    expect(models::MessageInferenceRequest.first.correlation_id).to eq('trace')
  end

  it 'keeps the framework settings reader and the single set of extension defaults' do
    [runners::Messages, runners::Prompts, runners::RetentionPurge].each do |reader|
      expect(reader.method(:settings).owner).to eq(Legion::Settings::Helper)
      expect(reader.segments.map(&:to_sym)).to eq(%i[llm ledger])
      expect((reader.methods(false) | reader.public_instance_methods(false)) & %i[segments settings]).to be_empty
    end
    expect(Legion::Extensions::Llm::Ledger.const_defined?(:Settings, false)).to be(false)
  end

  it 'preserves a flat business metadata field when the caller did not supply transport metadata' do
    data = flat.merge('event_id' => 'one', 'event_type' => 'offering.available', 'occurred_at' => Time.now.utc.iso8601,
                      'metadata' => { 'observed_by' => 'reader' })
    expect(runners::RegistryAvailability.write_registry_availability_record(**data)).to include(result: :ok)
    row = Legion::Extensions::Llm::Ledger::Data::Model::LlmRegistryAvailabilityRecord.first
    expect(row.values.values_at(:message_id, :correlation_id, :routing_key)).to eq(%w[delivery trace audit.example])
    expect(Legion::JSON.load(row.metadata_json)).to eq(observed_by: 'reader')
  end

  it 'preserves the original persistence error and normalizes one time for metering' do
    failure = Sequel::DatabaseError.new('storage unavailable')
    expect(described_class).to receive(:normalize_insert_args).once.and_call_original
    allow(runners::Prompts).to receive(:find_or_create_request).and_raise(failure)
    expect do
      runners::Metering.write_metering_record({ request_id: 'meter-example', input_tokens: 2, output_tokens: 1, total_tokens: 3 })
    end.to(raise_error { |error| expect(error).to equal(failure) })
  end
end
