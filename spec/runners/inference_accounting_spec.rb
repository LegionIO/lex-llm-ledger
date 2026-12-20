# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Ledger::Runners::Prompts, 'inference accounting' do
  let(:db) { Legion::Data::Models::LLM::MessageInferenceRequest.db }
  let(:metering) { Legion::Extensions::Llm::Ledger::Runners::Metering }
  let(:attempts) do
    [
      { provider: 'local', provider_instance: 'first', tier: 'local', model: 'fast', status: 'failure', dispatch_path: 'direct' },
      { provider: 'hosted', provider_instance: 'second', tier: 'cloud', model: 'deep', status: 'success', dispatch_path: 'direct' }
    ]
  end
  let(:base) do
    { request_id: 'req-usage', conversation_id: 'conversation-usage',
      provider: 'hosted', provider_instance: 'second', model_id: 'deep', tier: 'cloud', request_type: 'chat' }
  end
  let(:meter) { base.merge(input_tokens: 110, output_tokens: 17, total_tokens: 127, thinking_tokens: 11) }
  let(:audit) do
    base.merge(
      messages: [{ role: 'user', content: 'Check this.' }], response_content: 'Done.',
      tokens: { input_tokens: 110, output_tokens: 17, total: 127, thinking_tokens: 11, cache_read_tokens: 80, cache_write_tokens: 7 },
      routing: { tier: 'cloud', provider: 'hosted', model: 'deep', instance: 'second', route_attempts: attempts },
      route_attempts: 2, route_attempt_details: attempts, dispatch_path: 'cloud'
    )
  end

  def expect_accounting
    expect(db[:llm_message_inference_requests].count).to eq(1)
    expect(db[:llm_message_inference_responses].count).to eq(1)
    expect(db[:llm_message_inference_metrics].count).to eq(1)
    expect(db[:llm_message_inference_responses].first).to include(tier: 'cloud', provider_instance: 'second', dispatch_path: 'direct', route_attempts: 2)
    expect(db[:llm_message_inference_metrics].first).to include(input_tokens: 110, output_tokens: 17, thinking_tokens: 11, total_tokens: 127,
                                                                cached_input_tokens: 80, cache_creation_tokens: 7)
    expect(db[:llm_route_attempts].order(:attempt_no).select_map(%i[route_target tier status dispatch_path])).to eq(
      [%w[first local failure direct], %w[second cloud success direct]]
    )
  end

  %i[prompt_first metering_first].each do |order|
    it "keeps the actual path, attempted routes and cache counts under #{order} and sparse replays" do
      described_class.insert(payload: audit) if order == :prompt_first
      metering.insert(payload: meter)
      described_class.insert(payload: audit)
      described_class.insert(payload: audit)
      metering.insert(payload: meter.merge(route_attempts: 0, cache_read_tokens: 0, cache_write_tokens: 0))
      expect_accounting
    end
  end

  it 'counts attempts from nested routing details when no separate count is sent' do
    described_class.insert(payload: audit.except(:route_attempts, :route_attempt_details))
    expect_accounting
    expect(db[:llm_messages].where(role: 'assistant').get(:output_tokens)).to eq(17)
  end

  it 'preserves the explicit path and cache columns on standalone metering events' do
    metering.insert(payload: meter.merge(cache_read_tokens: 80, cache_write_tokens: 7, route_attempts: 2, dispatch_path: 'direct'))
    expect(db[:llm_message_inference_responses].first).to include(tier: 'cloud', dispatch_path: 'direct', route_attempts: 2)
    expect(db[:llm_message_inference_metrics].first).to include(cached_input_tokens: 80, cache_creation_tokens: 7, total_tokens: 127)
    expect(db[:llm_route_attempts].count).to eq(0)
  end

  it 'records metering-only attempts and fills later failure details exactly once' do
    metering.insert(payload: meter.merge(route_attempt_details: attempts, cache_read_tokens: 80, cache_write_tokens: 7))
    expect_accounting
    details = [attempts.first.merge(failure_reason: 'retryable'), attempts.last]
    described_class.insert(payload: audit.merge(route_attempt_details: details))
    metering.insert(payload: meter.merge(route_attempt_details: attempts))
    expect(db[:llm_route_attempts].where(attempt_no: 1).get(:failure_reason)).to eq('retryable')
    expect_accounting
  end

  it 'uses provider reconciliation when older metering events lack cache fields' do
    metering.insert(payload: meter)
    event = meter.merge(context_accounting: { status: 'provider_reconciled', reconciliation: { provider_cached_input_tokens: 80 } })
    metering.insert(payload: event)
    expect(db[:llm_message_inference_metrics].first[:cached_input_tokens]).to eq(80)
    expect(db[:llm_message_inference_responses].first[:dispatch_path]).to be_nil
  end

  it 'propagates a route write failure and repairs the missing detail on redelivery' do
    writer = Legion::Extensions::Llm::Ledger::Runners::RouteAttempts
    allow(writer).to receive(:insert).and_raise(Sequel::DatabaseError, 'unavailable')
    expect { described_class.insert(payload: audit) }.to raise_error(Sequel::DatabaseError, 'unavailable')
    allow(writer).to receive(:insert).and_call_original
    described_class.insert(payload: audit)
    expect_accounting
  end

  it 'fills a sparse prompt metric without counting thinking or cached tokens twice' do
    described_class.insert(payload: audit.merge(tokens: { input_tokens: 110 }))
    metering.insert(payload: meter.except(:total_tokens).merge(cache_read_tokens: 80, cache_write_tokens: 7))
    expect_accounting
  end

  it 'prefers provider cache evidence over placeholder zeroes and takes a detailed path over a same-count hint' do
    metering.insert(payload: meter.merge(route_attempts: 2, dispatch_path: 'fleet'))
    described_class.insert(payload: audit.merge(
      tokens:             audit[:tokens].merge(cache_read_tokens: 0, cache_write_tokens: 0),
      context_accounting: { status: 'provider_reconciled', reconciliation: { provider_cached_input_tokens: 80, provider_cache_creation_tokens: 7 } }
    ))
    expect_accounting
  end

  it 'retains a Fleet attempt and ignores omitted detail projections' do
    event = meter.merge(dispatch_path: 'fleet', tier: 'fleet', route_attempts: 1, route_attempt_details: { audit_omitted: true })
    metering.insert(payload: event)
    expect(db[:llm_message_inference_responses].first).to include(route_attempts: 1, dispatch_path: 'fleet', tier: 'fleet')
    expect(db[:llm_route_attempts].count).to eq(0)
  end
end
