# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Ledger::Runners::Prompts, 'service delivery order' do
  let(:ref) { 'service-reference' }
  let(:conversation) { 'explicit-conversation' }

  def deliver(event:, owner: nil, exchange: 'exchange', principal: 11, **fields)
    data = {
      request_id: ref, conversation_id: owner, exchange_id: exchange, operation: 'chat',
      routing: { provider: 'fixture', model: 'test', tier: 'direct' }, tokens: { input: 10, output: 11, total: 21 }
    }
    if event == :audit
      data[:request] = { messages: [{ role: 'user', content: 'Question' }] }
      data[:response] = { message: { role: 'assistant', content: 'Answer' } }
    end
    headers = { 'x-legion-identity-db-principal-id' => principal.to_s, 'x-legion-identity-db-identity-id' => principal.to_s }
    runner = event == :audit ? described_class : Legion::Extensions::Llm::Ledger::Runners::Metering
    runner.insert(payload: data.merge(fields), metadata: { headers: headers })
  end

  def expect_complete_pair
    owner = Legion::Data::Models::LLM::Conversation.first(uuid: conversation)
    records = Legion::Data::Models::LLM::MessageInferenceRequest.where(request_ref: ref)
    expect(records.count).to eq(1)
    row = records.first
    expect(row[:conversation_id]).to eq(owner.id)
    expect(row[:request_json]).not_to be_nil
    messages = Legion::Data::Models::LLM::Message.where(conversation_id: owner.id)
    expect(messages.where(role: 'user', id: row[:latest_message_id]).count).to eq(1)
    responses = Legion::Data::Models::LLM::MessageInferenceResponse.where(message_inference_request_id: row.id)
    expect(responses.exclude(response_json: nil).count).to eq(1)
    reply = responses.first
    assistants = messages.where(role: 'assistant', message_inference_request_id: row.id)
    expect(assistants.count).to eq(1)
    expect(assistants.first.values).to include(id: reply[:response_message_id], message_inference_response_id: reply.id)
    expect(Legion::Data::Models::LLM::MessageInferenceMetric.where(message_inference_request_id: row.id).count).to eq(1)
  end

  [%i[meter audit], %i[audit meter]].each do |order|
    it "keeps one full exchange with #{order.first} first, missing meter ID and replay" do
      2.times do
        order.each do |event|
          outcome = deliver(event: event, owner: (conversation if event == :audit))
          expect(outcome[:result]).to eq(:ok)
        end
      end
      expect_complete_pair
    end
  end

  %i[body header].each do |origin|
    it "keeps the question stable across envelope IDs with a request reference in the #{origin}" do
      data = { conversation_id: conversation, operation: 'chat', routing: { provider: 'fixture', model: 'test' },
               request: { messages: [{ role: 'user', content: 'A question' }] }, response: { message: { role: 'assistant', content: 'An answer' } } }
      headers = {}
      if origin == :header
        headers['x-legion-llm-request-id'] = ref
      else
        data[:request_ref] = ref
      end
      pair = described_class.insert(payload: data, metadata: { headers: headers, properties: { message_id: 'first-delivery' } })
      request = Legion::Data::Models::LLM::MessageInferenceRequest[pair[:request_id]]
      original = request[:latest_message_id]
      request.update(latest_message_id: nil)
      Legion::Extensions::Llm::Ledger::Runners::Requests.invalidate(id: request.id, uuid: request[:uuid], ref: ref)

      expect(described_class.insert(payload: data, metadata: { headers: headers, properties: { message_id: 'next-delivery' } })).to eq(pair)
      expect(request.refresh[:latest_message_id]).to eq(original)
      expect(Legion::Data::Models::LLM::Message.count).to eq(2)
      expect_complete_pair
    end
  end

  it 'reuses the question after publication under a new transport ID, even before the first link is visible' do
    context = { request_id: ref, conversation_id: conversation }
    deliver(event: :meter, owner: conversation)
    pair = deliver(event: :audit, owner: conversation, message_context: context, message_id: 'delivery-a')
    request = Legion::Data::Models::LLM::MessageInferenceRequest[pair[:request_id]]
    original = request[:latest_message_id]
    request.update(latest_message_id: nil)
    Legion::Extensions::Llm::Ledger::Runners::Requests.invalidate(id: request.id, uuid: request[:uuid], ref: ref)

    expect(deliver(event: :audit, owner: conversation, message_context: context, message_id: 'delivery-b')).to eq(pair)
    expect(request.refresh[:latest_message_id]).to eq(original)
    expect(Legion::Data::Models::LLM::Message.count).to eq(2)
    expect(Legion::Data::Models::LLM::Message.first(role: 'assistant')[:parent_message_id]).to eq(original)
    expect(Legion::Data::Models::LLM::MessageInferenceMetric.sum(:total_tokens)).to eq(21)
    expect_complete_pair
  end

  it 'preserves a producer-supplied question ID in the request context' do
    context = { request_id: ref, message_id: 'logical-question' }
    deliver(event: :audit, owner: conversation, message_context: context, message_id: 'transport-envelope')
    expect(Legion::Data::Models::LLM::Message.first(role: 'user')[:uuid]).to eq('logical-question')
    expect_complete_pair
  end

  it 'rejects a stale enrichment before a competing exchange can overwrite the winning request' do
    meter = deliver(event: :meter, owner: conversation, exchange: nil)
    requests = Legion::Extensions::Llm::Ledger::Runners::Requests
    stale = requests.fetch(id: meter[:request_id])
    winner = { exchange_ref: 'first', request_json: '[]' }
    2.times { requests.enrich(record: stale, updates: winner) }
    expect do
      requests.enrich(record: stale, updates: { exchange_ref: 'other', request_json: '{}' })
    end.to raise_error(Sequel::NoMatchingRow)
    expect(Legion::Data::Models::LLM::MessageInferenceRequest[meter[:request_id]].values).to include(winner)
    expect(Legion::Data::Models::LLM::MessageInferenceMetric.sum(:total_tokens)).to eq(21)
  end

  it 'preserves separate turns with identical questions and answers' do
    first = deliver(event: :audit, owner: conversation)
    other = deliver(event: :audit, owner: conversation, request_id: 'another', exchange: 'next')
    expect(first[:request_id]).not_to eq(other[:request_id])
    expect(Legion::Data::Models::LLM::Message.count).to eq(4)
    expect(Legion::Data::Models::LLM::MessageInferenceMetric.sum(:total_tokens)).to eq(42)
  end

  it 'does not attach a changed question to an earlier user message or reuse an assistant as input' do
    deliver(event: :audit, owner: conversation, message_id: 'user-one', response_message_id: 'reply-one')
    %w[user-one reply-one].each do |id|
      changed = { messages: [{ role: 'user', content: 'Different question' }] }
      expect do
        deliver(event: :audit, owner: conversation, request_id: "another-#{id}", exchange: 'next', message_id: id, request: changed)
      end.to raise_error(Sequel::NoMatchingRow)
    end
    expect do
      deliver(event: :audit, owner: conversation, request_id: 'other-answer', exchange: 'next', response_message_id: 'reply-one')
    end.to raise_error(Sequel::NoMatchingRow)
    expect do
      deliver(event: :audit, owner: conversation, request_id: 'other-person', exchange: 'next', message_id: 'user-one', principal: 12)
    end.to raise_error(Sequel::NoMatchingRow)
    expect(Legion::Data::Models::LLM::MessageInferenceRequest.count).to eq(1)
    expect(Legion::Data::Models::LLM::Message.count).to eq(2)
    expect_complete_pair
  end

  it 'checks the earlier answer before filling a metering-only record' do
    deliver(event: :audit, owner: conversation, response_message_id: 'original-answer')
    meter = deliver(event: :meter, owner: conversation, request_id: 'only-meter', exchange: 'next')
    row = Legion::Data::Models::LLM::MessageInferenceRequest[meter[:request_id]]
    initial = row.values.dup
    expect do
      deliver(event: :audit, owner: conversation, request_id: 'only-meter', exchange: 'next', response_message_id: 'original-answer')
    end.to raise_error(Sequel::NoMatchingRow)
    expect(row.refresh.values).to eq(initial)
    expect(Legion::Data::Models::LLM::Message.count).to eq(2)
    deliver(event: :audit, owner: conversation, request_id: 'only-meter', exchange: 'next', response_message_id: 'its-own-answer')
    expect(row.refresh[:latest_message_id]).not_to be_nil
    expect(Legion::Data::Models::LLM::Message.count).to eq(4)
  end

  it 'rejects an exchange conflict on the same conversation, including a first-write race' do
    deliver(event: :meter, owner: conversation)
    requests = Legion::Extensions::Llm::Ledger::Runners::Requests
    expect { deliver(event: :audit, owner: conversation, exchange: 'other') }.to raise_error(Sequel::NoMatchingRow)
    allow(requests).to receive(:fetch).and_call_original
    allow(requests).to receive(:fetch).with(ref: ref).and_return(nil)
    expect { deliver(event: :audit, owner: conversation, exchange: 'other') }.to raise_error(Sequel::NoMatchingRow)
    expect(Legion::Data::Models::LLM::MessageInferenceRequest.first[:request_json]).to be_nil
    expect(Legion::Data::Models::LLM::Message.count).to eq(0)
    deliver(event: :audit, owner: conversation)
    expect_complete_pair
  end

  it 'keeps the original message pair when a failed publication is retried in a new envelope' do
    metrics = Legion::Extensions::Llm::Ledger::Runners::Metrics
    allow(metrics).to receive(:find_or_create).and_raise(Sequel::DatabaseError, 'interrupted')
    expect { deliver(event: :audit, owner: conversation, message_id: 'first') }.to raise_error(Sequel::DatabaseError)
    allow(metrics).to receive(:find_or_create).and_call_original
    deliver(event: :audit, owner: conversation, message_id: 'retry', response_message_id: 'fresh-envelope')
    deliver(event: :meter)
    expect_complete_pair
    expect(Legion::Data::Models::LLM::Message.count).to eq(2)
    expect(Legion::Data::Models::LLM::MessageInferenceMetric.first[:total_tokens]).to eq(21)
  end

  it 'rejects a competing response for an already linked assistant' do
    pair = deliver(event: :audit, owner: conversation)
    responses = Legion::Data::Models::LLM::MessageInferenceResponse
    message_id = responses[pair[:response_id]][:response_message_id]
    other = responses.insert(uuid: 'alternate', message_inference_request_id: pair[:request_id], response_message_id: message_id)
    expect { described_class.link(response_message_id: message_id, response_id: other) }.to raise_error(Sequel::NoMatchingRow)
    expect(Legion::Data::Models::LLM::Message[message_id][:message_inference_response_id]).to eq(pair[:response_id])
  end

  it 'refuses a link when the response no longer belongs to the message request' do
    pair = deliver(event: :audit, owner: conversation)
    reply = Legion::Data::Models::LLM::MessageInferenceResponse[pair[:response_id]]
    message = Legion::Data::Models::LLM::Message[reply[:response_message_id]]
    message.update(message_inference_response_id: nil)
    other = Legion::Data::Models::LLM::MessageInferenceRequest.insert(uuid: 'another-turn', conversation_id: message[:conversation_id])
    reply.update(message_inference_request_id: other)
    expect { described_class.link(response_message_id: message.id, response_id: reply.id) }.to raise_error(Sequel::NoMatchingRow)
    expect(message.refresh[:message_inference_response_id]).to be_nil
  end

  it 'repairs an existing assistant and invalidates both cached lookup keys' do
    cache = {}
    allow(Legion::Cache).to receive(:connected?).and_return(true)
    allow(Legion::Cache).to receive(:set) { |key, value, **| cache[key] = value.dup }
    allow(Legion::Cache).to receive(:get) { |key| cache[key] }
    allow(Legion::Cache).to receive(:delete) { |key, **| cache.delete(key) }
    pair = deliver(event: :audit, owner: conversation)
    reply = Legion::Data::Models::LLM::MessageInferenceResponse[pair[:response_id]]
    message = Legion::Data::Models::LLM::Message[reply[:response_message_id]]
    messages = Legion::Extensions::Llm::Ledger::Runners::Messages
    expect(messages.fetch(id: message.id)[:message_inference_response_id]).to eq(reply.id)
    message.update(message_inference_response_id: nil)
    messages.invalidate(id: message.id, uuid: message[:uuid])
    expect(messages.fetch(id: message.id)[:message_inference_response_id]).to be_nil
    expect(messages.fetch(uuid: message[:uuid])[:message_inference_response_id]).to be_nil
    expect(described_class.link(response_message_id: message.id, response_id: reply.id)).to eq(result: :ok)
    expect(message.refresh[:message_inference_response_id]).to eq(reply.id)
    expect(messages.fetch(uuid: message[:uuid])[:message_inference_response_id]).to eq(reply.id)
    expect(messages.fetch(id: message.id)[:message_inference_response_id]).to eq(reply.id)
  end

  it 'attaches the exact older request without moving others from the mixed owner' do
    owner = Legion::Data::Models::LLM::Conversation.insert(uuid: 'default-conversation')
    model = Legion::Data::Models::LLM::MessageInferenceRequest
    original = model.insert(uuid: ref, request_ref: ref, conversation_id: owner)
    other = model.insert(uuid: 'other', request_ref: 'other', conversation_id: owner)
    expect(deliver(event: :audit, owner: conversation)[:request_id]).to eq(original)
    expect(model[other][:conversation_id]).to eq(owner)
    expect_complete_pair
  end

  [{ owner: 'different' }, { exchange: 'different' }, { principal: 12 }].each do |conflict|
    it "rejects a different #{conflict.keys.first} before writing either message" do
      deliver(event: :meter, **conflict)
      original = Legion::Data::Models::LLM::MessageInferenceRequest.first(request_ref: ref).values
      expect { deliver(event: :audit, owner: conversation) }.to raise_error(Sequel::NoMatchingRow)
      expect(Legion::Data::Models::LLM::MessageInferenceRequest.first(request_ref: ref).values).to eq(original)
      expect(Legion::Data::Models::LLM::Message.count).to eq(0)
    end
  end
  it 'does not fill an unrelated request if the competing insert wins after the first lookup' do
    deliver(event: :meter, owner: 'unrelated')
    row = Legion::Data::Models::LLM::MessageInferenceRequest.first(request_ref: ref)
    original = row.values.dup
    requests = Legion::Extensions::Llm::Ledger::Runners::Requests
    allow(requests).to receive(:fetch).and_call_original
    allow(requests).to receive(:fetch).with(ref: ref).and_return(nil)
    expect { deliver(event: :audit, owner: conversation) }.to raise_error(Sequel::NoMatchingRow)
    expect(row.refresh.values).to eq(original)
    expect(Legion::Data::Models::LLM::Message.count).to eq(0)
  end

  it 'repairs a first-write race against a meter with no conversation ID' do
    original = deliver(event: :meter)
    requests = Legion::Extensions::Llm::Ledger::Runners::Requests
    allow(requests).to receive(:fetch).and_call_original
    allow(requests).to receive(:fetch).with(ref: ref).and_return(nil)
    paired = deliver(event: :audit, owner: conversation)
    expect(paired.values_at(:request_id, :response_id, :metric_id)).to eq(original.values_at(:request_id, :response_id, :metric_id))
    expect_complete_pair
  end
end
