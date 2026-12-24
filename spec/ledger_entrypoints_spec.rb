# frozen_string_literal: true

require 'spec_helper'
require 'open3'

RSpec.describe Legion::Extensions::Llm::Ledger, 'Ruby writer compatibility' do
  let(:runners) { Legion::Extensions::Llm::Ledger::Runners }
  let(:models) { Legion::Data::Models::LLM }
  let(:meta) { { headers: { 'x-legion-retention' => 'session_only' }, properties: { message_id: 'event-id', correlation_id: 'request-id' } } }
  let(:prompt) do
    { conversation_id: 'owner-id', request_id: 'request-id', messages: [{ role: 'user', content: 'Question' }], response_content: 'Answer',
      routing: { provider: 'fixture', model: 'test' }, tokens: { input: 4, output: 3, total: 7 } }
  end

  it 'shares one request and metric across positional metering, keyword audit and flat redelivery' do
    meter = { conversation_id: 'owner-id', request_id: 'request-id', provider: 'fixture', model_id: 'test', input_tokens: 4, output_tokens: 3, total_tokens: 7 }
    expect(runners::Metering.write_metering_record(meter, meta)).to include(result: :ok)
    expect(runners::Prompts.write_prompt_record(payload: prompt, metadata: meta)).to include(result: :ok)
    expect(runners::Prompts.write_prompt_record(**prompt)).to include(result: :ok)
    expect(models::Conversation.first[:retention_policy]).to eq('session_only')
    expect(models::MessageInferenceRequest.count).to eq(1)
    expect(models::MessageInferenceMetric.select_map(:total_tokens)).to eq([7])
    expect(models::Message.order(:id).select_map(:role)).to eq(%w[user assistant])
    expect(models::MessageInferenceResponse.first[:response_message_id]).to eq(models::Message.first(role: 'assistant').id)
  end

  it 'links tool deliveries to the same response and preserves the provider call on duplicate delivery' do
    runners::Prompts.write_prompt_record(prompt, meta)
    tool = { request_id: 'request-id', conversation_id: 'owner-id',
             tool_call: { id: 'call-id', index: 1, name: 'fixture', source: { type: 'mcp' }, arguments: {}, status: 'success', result: 'done' } }
    expect(runners::Tools.write_tool_record(tool, meta)).to include(result: :ok)
    expect(runners::Tools.insert(payload: tool, metadata: meta)).to include(result: :duplicate)
    expect(models::ToolCall.count).to eq(1)
    expect(models::ToolCall.first[:message_inference_response_id]).to eq(models::MessageInferenceResponse.first.id)
  end

  it 'accepts the optional positional metadata on skill and registry records' do
    skill = { request_id: 'request-id', skill: { name: 'fixture', version: '1' }, duration_ms: 16 }
    expect(runners::Skills.write_skill_record(skill)).to include(result: :ok)
    expect(models::SkillEvent.first[:duration_ms]).to eq(16)
    entry = { event_id: 'first', event_type: 'offering.available', occurred_at: Time.now.utc.iso8601 }
    expect(runners::RegistryAvailability.write_registry_availability_record(entry, meta)).to include(result: :ok)
    expect(runners::RegistryAvailability.write_registry_availability_record(entry, meta)).to include(result: :duplicate)
    expect(Legion::Extensions::Llm::Ledger::Data::Model::LlmRegistryAvailabilityRecord.first[:message_id]).to eq('event-id')
  end

  it 'preserves registry transport identifiers on flat calls to the earlier writer name' do
    event = { event_id: 'flat-event', event_type: 'offering.available', occurred_at: Time.now.utc.iso8601,
              message_id: 'flat-message', correlation_id: 'flat-request' }
    expect(runners::RegistryAvailability.write_registry_availability_record(**event)).to include(result: :ok)
    row = Legion::Extensions::Llm::Ledger::Data::Model::LlmRegistryAvailabilityRecord.first
    expect(row.values.values_at(:message_id, :correlation_id)).to eq(%w[flat-message flat-request])
  end

  it 'rejects undecoded data and preserves the existing keyword-only runner aliases' do
    {
      Metering: :write_metering_record, Prompts: :write_prompt_record, Tools: :write_tool_record, Skills: :write_skill_record,
      RegistryAvailability: :write_registry_availability_record, Escalations: :write_escalation_record
    }.each do |name, method|
      writer = runners.const_get(name, false)
      expect(writer).to respond_to(method)
      inventory = writer.public_instance_methods(false) | writer.methods(false)
      if %i[Skills RegistryAvailability Escalations].include?(name)
        expect(inventory).to include(method)
        expect(writer.instance_method(method).parameters).to eq(writer.instance_method(:insert).parameters)
      else
        expect(inventory).not_to include(method)
      end
      expect { writer.public_send(method, 'undecoded', meta) }.to raise_error(ArgumentError, /decoded Ledger record/)
    end
    expect(models::MessageInferenceRequest.count).to be_zero
  end

  it 'loads both accounting writers and native cache readiness without relying on discovery' do
    program = <<~RUBY
      require 'legion/extensions/llm/ledger'
      abort unless Legion::Extensions::Llm::Ledger::Runners::RouteAttempts.respond_to?(:insert)
      abort unless Legion::Extensions::Llm::Ledger::Runners::ContextAccountingEvents.respond_to?(:insert)
      abort if Legion::Extensions::Llm::Ledger::Runners::Messages.cache_connected?
      abort unless Sequel::DATABASES.empty?
    RUBY
    _, error, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', program)
    expect(status).to be_success, error
  end
end
