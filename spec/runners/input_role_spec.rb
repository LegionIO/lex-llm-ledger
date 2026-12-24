# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Ledger::Runners::Prompts, 'terminal input' do
  let(:models) { Legion::Data::Models::LLM }
  let(:runners) { Legion::Extensions::Llm::Ledger::Runners }
  let(:question) { { role: 'user', content: 'Earlier question' } }
  let(:action) { { role: 'assistant', content: '', tool_calls: [{ id: 'call-1', name: 'fixture' }] } }
  let(:result) { { role: 'tool', tool_call_id: 'call-1', content: 'Tool value' } }
  let(:usage) { { input: 4, output: 3, total: 7 } }
  let(:base) { { conversation_id: 'fixture-thread', request_id: 'current', response_content: 'Answer', tokens: usage } }

  def pair(result:, **)
    request = models::MessageInferenceRequest[result.fetch(:request_id)]
    response = models::MessageInferenceResponse[result.fetch(:response_id)]
    [request, models::Message[request.latest_message_id], models::Message[response.response_message_id]]
  end

  %i[meter audit].each do |first|
    it "preserves the exact tool result and one usage record on retry with #{first} first" do
      audit = base.merge(messages: [question, action, result], message_context: { request_id: 'current', message_id: 17 }, message_seq: 7)
      meter = { request_id: 'current', input_tokens: 4, output_tokens: 3, total_tokens: 7 }
      order = first == :meter ? %i[meter audit] : %i[audit meter]
      delivered = []
      2.times do |pass|
        order.each do |event|
          metadata = { properties: { message_id: "publication-#{pass}-#{event}" } }
          delivered << if event == :audit
                         described_class.write_prompt_record(audit, metadata)
                       else
                         runners::Metering.write_metering_record(meter, metadata)
                       end
        end
      end
      expect(delivered.uniq.size).to eq(1)
      request, source, reply = pair(result: delivered.first)
      expect(Legion::JSON.load(request.request_json)).to eq(audit[:messages])
      expect(source.values).to include(uuid: '17', seq: 7, role: 'tool', content: 'Tool value', tool_call_id: nil)
      expect(reply.values).to include(parent_message_id: source.id, role: 'assistant', content: 'Answer', seq: 8)
      expect(models::Message.count).to eq(2)
      expect(models::MessageInferenceMetric.select_map(:total_tokens)).to eq([7])
    end
  end

  it 'keeps the terminal result rather than a previous user in a nested transcript' do
    transcript = [question, action, result, result.merge(tool_call_id: 'call-2', content: 'Second')]
    audit = base.merge(request: { messages: transcript })
    request, source, reply = pair(result: described_class.insert(payload: audit))
    expect(Legion::JSON.load(request.request_json)).to eq(audit[:request])
    expect(source.values).to include(role: 'tool', content: 'Second')
    expect(reply.parent_message_id).to eq(source.id)
  end

  it 'keeps tool blocks out of user previews, including mixed typed returns' do
    block = { type: 'tool_result', tool_use_id: 'call-1', content: 'Tool value' }
    [[block], [block, { type: 'text', text: 'Mixed' }]].each_with_index do |content, index|
      audit = base.merge(request_id: "typed-#{index}", messages: [action, { role: 'user', content: content }])
      request, source, = pair(result: described_class.insert(**audit))
      expect(Legion::JSON.load(request.request_json)).to eq(audit[:messages])
      expect(source.role).to eq('tool')
      expect(Legion::JSON.load(source.content)).to eq(content)
    end
  end

  it 'preserves a raw function output and a later explicit user turn as separate inputs' do
    output = { type: 'function_call_output', call_id: 'call-1', output: false }
    audit = base.merge(messages: [output])
    _, source, = pair(result: described_class.insert(**audit))
    expect(source.values).to include(role: 'tool', content: 'false')
    follow = audit.merge(request_id: 'next', messages: [output, { role: 'user', content: 'Now' }])
    _, latest, reply = pair(result: described_class.insert(**follow))
    expect(latest.values).to include(role: 'user', content: 'Now', seq: 3)
    expect(reply.parent_message_id).to eq(latest.id)
  end

  it 'does not invent a question for an empty capture or reuse an earlier sequence' do
    described_class.insert(**base, messages: [question])
    audit = base.merge(request_id: 'second', messages: [])
    answer = described_class.insert(**audit)
    expect(described_class.insert(**audit)).to eq(answer)
    request, source, reply = pair(result: answer)
    expect(source).to be_nil
    expect(request.latest_message_id).to be_nil
    expect(reply.values).to include(role: 'assistant', parent_message_id: nil, seq: 3)
    expect(models::Message.order(:seq).select_map(:role)).to eq(%w[user assistant assistant])
    expect { described_class.insert(**audit, messages: [result]) }.to raise_error(Sequel::NoMatchingRow)
    expect(models::Message.count).to eq(3)
    expect(reply.refresh.parent_message_id).to be_nil
  end

  it 'keeps legacy plain prompts and linked historical rows unchanged' do
    audit = base.merge(prompt: 'Legacy')
    record = described_class.insert(**audit)
    request, source, reply = pair(result: record)
    expect(source.values).to include(role: 'user', content: 'Legacy')
    captured = [action, result]
    request.update(request_json: Legion::JSON.dump(captured), context_message_count: 2)
    source.update(content: result[:content])
    expect(described_class.insert(**base, messages: captured)).to eq(record)
    expect(source.refresh.values).to include(role: 'user', content: result[:content])
    expect(request.refresh.latest_message_id).to eq(source.id)
    expect(reply.refresh.parent_message_id).to eq(source.id)
    expect(models::Message.count).to eq(2)
  end

  it 'refuses to reuse a user or an assistant response as a tool input' do
    described_class.insert(**base, messages: [question], message_id: 'source', response_message_id: 'reply')
    %w[source reply].each do |id|
      audit = base.merge(request_id: "new-#{id}", message_id: id, messages: [action, result])
      expect { described_class.insert(**audit) }.to raise_error(Sequel::NoMatchingRow)
    end
    response = { role: 'assistant', content: 'Answer' }
    audit = base.merge(request_id: 'new-answer', message_id: 'reply', messages: [response])
    expect { described_class.insert(**audit) }.to raise_error(Sequel::NoMatchingRow)
    expect(models::MessageInferenceRequest.count).to eq(1)
    expect(models::Message.count).to eq(2)
  end

  it 'reuses a pre-upgrade reply parent only when an interrupted replay supplies the exact historical capture' do
    data = base.merge(messages: [question, action, result], message_id: 'original-input')
    original = described_class.insert(payload: data)
    request, source, reply = pair(result: original)
    source.update(role: 'user', content: question[:content])
    request.update(latest_message_id: nil)
    runners::Requests.invalidate(id: request.id, uuid: request.uuid, ref: request.request_ref)

    changed = data.merge(messages: [question, action, result.merge(content: 'Different result')])
    expect { described_class.insert(payload: changed) }.to raise_error(Sequel::NoMatchingRow)
    expect { described_class.insert(payload: data.merge(message_id: 'different-input')) }.to raise_error(Sequel::NoMatchingRow)
    expect(request.refresh.latest_message_id).to be_nil
    expect(described_class.insert(payload: data)).to eq(original)
    expect(request.refresh.latest_message_id).to eq(source.id)
    expect(source.refresh.values).to include(role: 'user', content: question[:content], seq: 1)
    expect(reply.refresh.values).to include(role: 'assistant', parent_message_id: source.id, seq: 2)
    expect(models::MessageInferenceMetric.select_map(:total_tokens)).to eq([7])
    expect(models::Message.count).to eq(2)
  end

  it 'rejects a generated assistant input ID that already identifies a reply before creating a request' do
    described_class.insert(**base, messages: [question], response_message_id: 'request-message:later')
    incoming = base.merge(request_id: 'later', messages: [{ role: 'assistant', content: 'Answer' }])
    expect { described_class.insert(**incoming) }.to raise_error(Sequel::NoMatchingRow)
    expect(models::MessageInferenceRequest.count).to eq(1)
    expect(models::MessageInferenceMetric.count).to eq(1)
    expect(models::Message.count).to eq(2)
  end
end
