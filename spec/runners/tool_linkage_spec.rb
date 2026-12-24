# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Ledger::Runners::Tools, 'request correlation' do
  let(:db) { Legion::Data::Models::LLM::ToolCall.db }
  let(:prompts) { Legion::Extensions::Llm::Ledger::Runners::Prompts }
  let(:metering) { Legion::Extensions::Llm::Ledger::Runners::Metering }
  let(:reconciliation) { Legion::Extensions::Llm::Ledger::Runners::Reconciliation }
  let(:base) do
    { conversation_id: 'shared', request_id: 'current', model_id: 'weather', provider: 'example', request_type: 'chat',
      input_tokens: 20, output_tokens: 5, total_tokens: 25 }
  end
  let(:tool) do
    { id: 'call-1', name: 'lookup', index: 1, status: 'success', arguments: { hour: 10 },
      source: { type: 'registry', server: 'legion' }, result: 'rain' }
  end
  let(:prompt) { base.merge(messages: [{ role: 'user', content: 'Forecast?' }], response_content: 'Rain.', tools_used: [tool]) }

  def persist(call: tool, event: base)
    described_class.insert(payload: event.merge(tool_call: call))
  end

  def rows
    db[:llm_tool_calls].order(:id).all
  end

  it 'links early tools to the exact prompt even when another request has the same conversation and tool ID' do
    persist
    other = prompts.insert(payload: prompt.merge(request_id: 'other'))
    expect(rows.first[:message_inference_response_id]).to be_nil
    persist(event: base.merge(request_id: 'other'))
    current = prompts.insert(payload: prompt)
    expect(rows.map { |row| row[:message_inference_response_id] }).to eq([current[:response_id], other[:response_id]])
    expect(rows.map { |row| row[:conversation_id] }.uniq).to eq([db[:llm_conversations].get(:id)])
    expect(rows.map { |row| row[:tool_call_index] }).to eq([1, 1])
    expect(db[:llm_tool_call_attempts].count).to eq(2)
  end

  it 'links a late unindexed call when another writer has already claimed its proposed slot' do
    first = tool.except(:index).merge(id: 'legacy-a', name: 'read')
    second = tool.except(:index).merge(id: 'legacy-b', name: 'find')
    persist(call: first)
    parent = metering.insert(payload: base)
    persist(call: second)
    expect(rows.last).to include(tool_call_index: 1, message_inference_response_id: parent[:response_id])
    prompts.insert(payload: prompt.merge(tools_used: [first, second]))
    expect(rows.map { |row| row[:message_inference_response_id] }).to eq([parent[:response_id]] * 2)
    expect(rows.map { |row| row[:tool_call_index] }.sort).to eq([1, 2])
    expect(rows.map { |row| row[:tool_name] }).to eq(%w[read find])
    expect(persist(call: first)).to eq(result: :duplicate)
    expect(persist(call: second)).to eq(result: :duplicate)
    expect(db[:llm_tool_call_attempts].count).to eq(2)
  end

  it 'does not overwrite a different call when two executions supply the same index' do
    parent = prompts.insert(payload: prompt)
    persist
    other = tool.merge(id: 'call-2', name: 'find', result: 'cloudy')
    persist(call: other)
    persist(call: other)
    expect(rows.map { |row| row[:message_inference_response_id] }).to eq([parent[:response_id]] * 2)
    expect(rows.map { |row| row[:provider_tool_call_ref] }).to eq(%w[call-1 call-2])
    expect(rows.map { |row| row[:tool_call_index] }).to eq([1, 2])
    expect(db[:llm_tool_call_attempts].count).to eq(2)
  end

  it 'fills open positions when an orphan is linked before the lower positions arrive' do
    third = tool.except(:index).merge(id: 'third')
    persist(call: third)
    prompts.insert(payload: prompt.merge(tools_used: [{ id: 'first' }, { id: 'second' }, third]))
    persist(call: tool.except(:index).merge(id: 'first'))
    persist(call: tool.except(:index).merge(id: 'second'))
    expect(db[:llm_tool_calls].order(:tool_call_index).select_map(:provider_tool_call_ref)).to eq(%w[first second third])
    expect(db[:llm_tool_calls].order(:tool_call_index).select_map(:tool_call_index)).to eq([1, 2, 3])
  end

  it 'keeps multiple unindexed calls in prompt order when all tool events arrive first' do
    first = tool.except(:index).merge(id: 'a')
    second = tool.except(:index).merge(id: 'b')
    persist(call: second)
    persist(call: first)
    prompts.insert(payload: prompt.merge(tools_used: [first, second]))
    expect(db[:llm_tool_calls].order(:tool_call_index).select_map(:provider_tool_call_ref)).to eq(%w[a b])
  end

  it 'preserves the server order under reversed tool delivery, repeated IDs and duplicate events' do
    first = tool.merge(index: 1)
    second = tool.merge(index: 2, result: 'sun')
    parent = prompts.insert(payload: prompt.merge(tools_used: [first, second]))
    persist(call: second)
    persist(call: first)
    expect(persist(call: second)).to eq(result: :duplicate)
    expect(rows.map { |row| row[:tool_call_index] }).to eq([2, 1])
    expect(rows.map { |row| row[:message_inference_response_id] }.uniq).to eq([parent[:response_id]])
    expect(db[:llm_tool_call_attempts].count).to eq(2)
  end

  it 'links an early tool from metering without requiring a prompt payload' do
    persist
    metering.insert(payload: base.merge(tool_call_ids: ['call-1']))
    expect(rows.first[:message_inference_response_id]).to eq(db[:llm_message_inference_responses].get(:id))
    expect(rows.first[:conversation_id]).to eq(db[:llm_conversations].get(:id))
    expect(persist).to eq(result: :duplicate)
    expect(db[:llm_tool_call_attempts].count).to eq(1)
  end

  it 'never attaches to the newest conversation turn on a timer, even if it is the only one' do
    prompts.insert(payload: prompt.merge(request_id: 'previous'))
    persist
    expect(reconciliation.link_orphaned_tool_calls).to eq(result: :ok, linked: 0)
    expect(rows.first[:message_inference_response_id]).to be_nil
    metering.insert(payload: base)
    expect(reconciliation.link_metering_messages).to eq(result: :ok, linked: 0)
    expect(db[:llm_message_inference_requests].where(request_ref: 'current').get(:latest_message_id)).to be_nil
    expect(reconciliation.link_orphaned_tool_calls).to eq(result: :ok, linked: 1)
    expect(reconciliation.link_orphaned_tool_calls).to eq(result: :ok, linked: 0)
    expect(rows.first[:message_inference_response_id]).to eq(db[:llm_message_inference_responses].order(:id).last[:id])
  end

  it 'can fill a missing attempt or exact parent when an older producer redelivers' do
    old = tool.except(:index)
    persist(call: old)
    parent = prompts.insert(payload: prompt.except(:tools_used))
    db[:llm_tool_call_attempts].delete
    expect(persist(call: old)).to eq(result: :duplicate)
    expect(rows.first[:message_inference_response_id]).to eq(parent[:response_id])
    expect(db[:llm_tool_call_attempts].count).to eq(1)
  end

  it 'distinguishes an audit preview from a full result and preserves the original digest' do
    full = 'rain or sun'
    digest = Digest::SHA256.hexdigest(full)
    persist(call: tool.merge(result: 'rain', result_chars: full.length, result_truncated: true, result_sha256: digest))
    expect(Legion::JSON.load(rows.first[:tool_result_json])).to eq(truncated: true, preview: 'rain', original_chars: full.length, sha256: digest)
    expect(db[:llm_tool_call_attempts].get(:result_ref)).to eq(digest)
  end

  it 'preserves a false result in both rows' do
    persist(call: tool.merge(result: false))
    expect(rows.first[:tool_result_json]).to eq('false')
    expect(db[:llm_tool_call_attempts].get(:attempt_output_json)).to eq('false')
  end

  it 'recognizes the original client placeholder while keeping sourced tool results intact' do
    legacy = { id: 'old-call', name: 'read', status: 'success', finished_at: Time.now }
    marker = 'Passthrough to client: read'
    persist(call: legacy, event: base.merge(result: marker))
    persist(call: legacy.merge(id: 'actual', source: { type: 'registry' }), event: base.merge(result: marker))
    prompts.insert(payload: prompt.merge(tools_used: [{ id: 'old-call', source: 'client' }, { id: 'actual', source: 'registry' }]))
    expect(rows.first).to include(status: 'pending', tool_source_type: 'client', tool_result_json: nil, completed_at: nil)
    expect(rows.last).to include(status: 'success', tool_source_type: 'registry', tool_result_json: Legion::JSON.dump(marker))
    expect(db[:llm_tool_call_attempts].select_map(:tool_call_id)).to eq([rows.last[:id]])
    expect(rows.map { |row| row[:tool_call_index] }).to eq([1, 2])
  end

  it 'retains a client handoff without inventing an executed attempt' do
    client = tool.except(:result).merge(source: { type: 'client' }, status: 'pending')
    persist(call: client)
    parent = prompts.insert(payload: prompt.merge(tools_used: [client.merge(source: 'client')]))
    expect(rows.first).to include(status: 'pending', tool_source_type: 'client', tool_result_json: nil, message_inference_response_id: parent[:response_id])
    expect(db[:llm_tool_call_attempts].count).to eq(0)
  end
end
