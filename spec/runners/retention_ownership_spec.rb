# frozen_string_literal: true

require 'spec_helper'
require 'legion/cache'
require 'legion/extensions/llm/ledger'
require 'legion/data/models/llm/conversation_compaction'

RSpec.describe Legion::Extensions::Llm::Ledger::Runners::RetentionPurge, 'retention ownership' do
  let(:retention) { Legion::Extensions::Llm::Ledger.default_settings.fetch(:retention) }
  let(:due) { Time.now.utc - 120 }
  let(:cache) { {} }

  around do |example|
    Legion::Settings.with_overlay(extensions: { llm: { ledger: { retention: retention } } }) { example.run }
  end

  before do
    allow(Legion::Cache).to receive(:connected?).and_return(true)
    allow(Legion::Cache).to receive(:set) { |key, value, **| cache[key] = value }
    allow(Legion::Cache).to receive(:get) { |key| cache[key] }
    allow(Legion::Cache).to receive(:delete) { |key, **| cache.delete(key) }
  end

  def unthreaded(reference:, expires_at:, **)
    payload = { request_id: reference, expires_at: expires_at, __identity_canonical_name: 'fixture' }
    Legion::Extensions::Llm::Ledger::Runners::Prompts.send(:find_or_create_conversation, payload, {})
  end

  def graph(owner:, **)
    messages = Legion::Extensions::Llm::Ledger::Runners::Messages
    requests = Legion::Extensions::Llm::Ledger::Runners::Requests
    responses = Legion::Extensions::Llm::Ledger::Runners::Responses
    metrics = Legion::Extensions::Llm::Ledger::Runners::Metrics
    message = messages.find_or_create(uuid: 'sample-message', attrs: { conversation_id: owner, role: 'user', seq: 1 })
    request = requests.find_or_create(uuid: 'sample-ref', attrs: { conversation_id: owner, request_ref: 'sample-ref', latest_message_id: message[:id] })
    response = responses.find_or_create(uuid: 'sample-response', attrs: { message_inference_request_id: request[:id] })
    metric = metrics.find_or_create(uuid: 'sample-metric', attrs: { message_inference_request_id: request[:id], message_inference_response_id: response[:id] })
    { message: message, request: request, response: response, metric: metric }
  end

  it 'partitions new unthreaded requests and keeps a legacy retry on its recorded owner' do
    legacy = Legion::Data::Models::LLM::Conversation.insert(uuid: 'default-conversation', expires_at: due)
    Legion::Data::Models::LLM::MessageInferenceRequest.insert(uuid: 'legacy-request', request_ref: 'legacy-request', conversation_id: legacy)
    first = unthreaded(reference: 'subject-one', expires_at: due)
    second = unthreaded(reference: 'subject-two', expires_at: nil)
    expect([first[:id], second[:id], legacy].uniq.size).to eq(3)
    expect(unthreaded(reference: 'subject-one', expires_at: nil)[:id]).to eq(first[:id])
    expect(unthreaded(reference: 'legacy-request', expires_at: nil)[:id]).to eq(legacy)
    expect(described_class.purge_expired).to include(deleted: 1, deferred: 1)
    expect(Legion::Data::Models::LLM::Conversation.where(id: [legacy, second[:id]]).count).to eq(2)
  end

  it 'holds a large transitive graph and makes progress on a small unrelated owner' do
    retention.merge!(purge_batch_size: 1, purge_max_batches: 1, purge_max_children: 3)
    old = Legion::Data::Models::LLM::Conversation.insert(uuid: 'large', expires_at: due)
    request = Legion::Data::Models::LLM::MessageInferenceRequest.insert(uuid: 'one', conversation_id: old)
    3.times do |i|
      Legion::Data::Models::LLM::MessageInferenceResponse.insert(uuid: "response-#{i}", message_inference_request_id: request)
    end
    other = Legion::Data::Models::LLM::Conversation.insert(uuid: 'small', expires_at: due + 1)
    expect(described_class.purge_expired).to include(deleted: 1, deferred: 1)
    expect(Legion::Data::Models::LLM::Conversation[other]).to be_nil
    expect(Legion::Data::Models::LLM::MessageInferenceResponse.where(message_inference_request_id: request).count).to eq(3)
  end

  it 'will not detach a request held by a live conversation' do
    old = Legion::Data::Models::LLM::Conversation.insert(uuid: 'retired', expires_at: due)
    retained = Legion::Data::Models::LLM::Conversation.insert(uuid: 'live', expires_at: Time.now.utc + 300)
    parent = Legion::Data::Models::LLM::MessageInferenceRequest.insert(uuid: 'parent', conversation_id: old)
    child = Legion::Data::Models::LLM::MessageInferenceRequest.insert(uuid: 'child', conversation_id: retained, parent_request_id: parent)
    expect(described_class.purge_expired).to include(deleted: 0, deferred: 1)
    expect(Legion::Data::Models::LLM::MessageInferenceRequest[child][:parent_request_id]).to eq(parent)
  end

  it 'retires aliases across an owner replacement without caching a stale enrichment' do
    old = Legion::Data::Models::LLM::Conversation.insert(uuid: 'owner', expires_at: due)
    before = graph(owner: old)
    expect(cache).not_to be_empty
    expect(described_class.purge_expired).to include(deleted: 1)
    expect(cache).to be_empty
    replacement = Legion::Data::Models::LLM::Conversation.insert(uuid: 'owner', expires_at: Time.now.utc + 600)
    fresh = graph(owner: replacement)
    [
      [Legion::Extensions::Llm::Ledger::Runners::Requests, :request, { status: 'late' }],
      [Legion::Extensions::Llm::Ledger::Runners::Responses, :response, { status: 'late' }],
      [Legion::Extensions::Llm::Ledger::Runners::Metrics, :metric, { total_tokens: 99 }]
    ].each do |runner, key, updates|
      expect { runner.enrich(record: before[key], updates: updates) }.to raise_error(Sequel::NoMatchingRow)
      expect(runner.fetch(uuid: before[key][:uuid])[:id]).to eq(fresh[key][:id])
      expect(runner.fetch(id: before[key][:id])).to be_nil
    end
    expect(Legion::Extensions::Llm::Ledger::Runners::Requests.fetch(ref: 'sample-ref')[:conversation_id]).to eq(replacement)
    expect(Legion::Extensions::Llm::Ledger::Runners::Responses.fetch(request_id: before[:request][:id])).to be_nil
    expect(Legion::Extensions::Llm::Ledger::Runners::Metrics.fetch(request_id: before[:request][:id])).to be_nil
    expect(Legion::Extensions::Llm::Ledger::Runners::Messages.fetch(uuid: 'sample-message')[:id]).to eq(fresh[:message][:id])
  end

  it 'preserves a live owner link and cascades a tool linked to its own expired owner' do
    old = Legion::Data::Models::LLM::Conversation.insert(uuid: 'outgoing', expires_at: due)
    live = Legion::Data::Models::LLM::Conversation.insert(uuid: 'renewed', expires_at: due + 600)
    response = graph(owner: old).fetch(:response)
    tools = Legion::Data::Models::LLM::ToolCall
    tool = tools.insert(uuid: 'both-links', conversation_id: live, message_inference_response_id: response[:id], tool_name: 'fixture')
    expect(described_class.purge_expired).to include(deleted: 0, deferred: 1)
    expect(tools[tool][:conversation_id]).to eq(live)
    tools.where(id: tool).update(conversation_id: old)
    expect(described_class.purge_expired).to include(deleted: 1, deferred: 0)
    expect(tools[tool]).to be_nil
    expect(Legion::Data::Models::LLM::Conversation[live]).not_to be_nil
  end

  it 'rejects a due UTC wall clock even when the adapter stamped it with a local offset' do
    local = (due + (6 * 3600)).getlocal('-06:00')
    [local, local.iso8601].each do |stamp|
      expect(Legion::Extensions::Llm::Ledger::Helpers::Common.current_conversation?(record: { id: 1, expires_at: stamp })).to be(false)
    end
  end

  it 'does not accept an expired cache fill that arrives after the old owner has been removed' do
    old = Legion::Data::Models::LLM::Conversation.insert(uuid: 'same-owner', expires_at: due)
    graph(owner: old)
    Legion::Extensions::Llm::Ledger::Runners::Conversations.fetch(id: old)
    expired_aliases = cache.dup
    expect(described_class.purge_expired).to include(deleted: 1)

    replacement = Legion::Data::Models::LLM::Conversation.insert(uuid: 'same-owner', expires_at: Time.now.utc + 600)
    fresh = graph(owner: replacement)
    cache.merge!(expired_aliases)
    expect(Legion::Extensions::Llm::Ledger::Runners::Conversations.fetch(uuid: 'same-owner')[:id]).to eq(replacement)
    expect(Legion::Extensions::Llm::Ledger::Runners::Messages.fetch(uuid: 'sample-message')[:id]).to eq(fresh[:message][:id])
    expect(Legion::Extensions::Llm::Ledger::Runners::Requests.fetch(ref: 'sample-ref')[:id]).to eq(fresh[:request][:id])
    expect(Legion::Extensions::Llm::Ledger::Runners::Responses.fetch(uuid: 'sample-response')[:id]).to eq(fresh[:response][:id])
    expect(Legion::Extensions::Llm::Ledger::Runners::Metrics.fetch(uuid: 'sample-metric')[:id]).to eq(fresh[:metric][:id])
  end
end
