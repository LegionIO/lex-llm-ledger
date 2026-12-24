# frozen_string_literal: true

require 'spec_helper'
require 'legion/data/models/llm/conversation_compaction'
require 'open3'
require 'rbconfig'
require 'legion/cache'
require 'legion/extensions/llm/ledger'

RSpec.describe Legion::Extensions::Llm::Ledger::Runners::RetentionPurge do
  let(:cutoff) { Time.utc(2026, 1, 2) }
  let(:retention) { Legion::Extensions::Llm::Ledger.default_settings.fetch(:retention) }

  around do |example|
    Legion::Settings.with_overlay(extensions: { llm: { ledger: { retention: retention } } }) { example.run }
  end

  before do
    allow(Time).to receive(:now).and_return(cutoff)
  end

  it 'allows the runner to load before a database is connected' do
    env = { 'LEGION_DNS_BOOTSTRAP' => 'false' }
    _, errors, status = Open3.capture3(env, RbConfig.ruby, '-Ilib', '-rlegion/extensions/llm/ledger/runners/retention_purge', '-e', 'exit 0')
    expect(status).to be_success, errors
  end

  it 'limits each invocation, starting with the oldest expiry and breaking ties by ID' do
    retention.merge!(purge_batch_size: 2, purge_max_batches: 1)
    live = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff + 60)
    permanent = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, retention_policy: 'permanent')
    due = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff)
    older = Array.new(3) { Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff - 10) }

    expect(described_class.purge_expired).to include(result: :ok, deleted: 2)
    expect(Legion::Data::Models::LLM::Conversation.order(:id).select_map(:id)).to eq([live, permanent, due, older.last])
    expect(described_class.purge_expired).to include(result: :ok, deleted: 2)
    expect(described_class.purge_expired).to include(result: :ok, deleted: 0)
    expect(Legion::Data::Models::LLM::Conversation.order(:id).select_map(:id)).to eq([live, permanent])
  end

  it 'fails invalid work limits before changing an expired row' do
    id = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff - 1)
    invalid_values = [nil, 0, -1, 1.5, '25', 1_001]
    %i[purge_batch_size purge_max_batches].each do |key|
      original = retention[key]
      invalid_values.each do |invalid|
        retention[key] = invalid
        expect { described_class.purge_expired }.to raise_error(ArgumentError, /#{key}/)
      end
      retention[key] = original
    end
    expect(Legion::Data::Models::LLM::Conversation[id]).not_to be_nil
  end

  it 'counts only deleted rows when another constraint preserves a selected conversation' do
    keep = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff - 2)
    Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff - 1)
    db = Legion::Data::Models::LLM::Conversation.db
    db.transaction(rollback: :always) do
      db.run("CREATE TRIGGER keep_expired BEFORE DELETE ON llm_conversations WHEN OLD.id = #{keep} BEGIN SELECT RAISE(IGNORE); END;")
      expect(described_class.purge_expired).to include(result: :ok, deleted: 1)
      expect(Legion::Data::Models::LLM::Conversation.select_map(:id)).to eq([keep])
    end
  end

  it 'rechecks expiration after selection on adapters without DELETE RETURNING' do
    keep = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff - 2)
    remove = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff - 1)
    db = Legion::Data::Models::LLM::Conversation.db
    allow(db).to receive(:sqlite_version).and_return(33_400)
    renewed = false
    allow(db).to receive(:execute_dui).and_wrap_original do |operation, sql, *args, &block|
      if !renewed && sql.start_with?('DELETE')
        renewed = true
        Legion::Data::Models::LLM::Conversation.where(id: keep).update(expires_at: cutoff + 60)
      end
      operation.call(sql, *args, &block)
    end

    expect(described_class.purge_expired).to include(result: :ok, deleted: 1)
    expect(renewed).to be(true)
    expect(Legion::Data::Models::LLM::Conversation[keep]).not_to be_nil
    expect(Legion::Data::Models::LLM::Conversation[remove]).to be_nil
  end

  it 'reports the completed batch if a later database statement fails' do
    retention.merge!(purge_batch_size: 1, purge_max_batches: 3)
    first = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff - 2)
    blocked = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff - 1)
    db = Legion::Data::Models::LLM::Conversation.db
    db.transaction(rollback: :always) do
      db.run("CREATE TRIGGER refuse_row BEFORE DELETE ON llm_conversations WHEN OLD.id = #{blocked} BEGIN SELECT RAISE(ABORT, 'blocked'); END;")
      expect(described_class.purge_expired).to include(result: :error, deleted: 1, error: /blocked/)
      expect(Legion::Data::Models::LLM::Conversation[first]).to be_nil
      expect(Legion::Data::Models::LLM::Conversation[blocked]).not_to be_nil
    end
  end

  context 'with the PostgreSQL child budget' do
    let(:db) { Legion::Data::Models::LLM::Conversation.db }

    before do
      allow(db).to receive(:database_type).and_return(:postgres)
      retention.merge!(purge_batch_size: 1, purge_max_batches: 2, purge_max_children: 2)
    end

    it 'counts all three cascades, preserves oversized evidence and advances across equal expirations' do
      keep = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff)
      request = Legion::Data::Models::LLM::MessageInferenceRequest.insert(uuid: SecureRandom.uuid, conversation_id: keep)
      metric = Legion::Data::Models::LLM::MessageInferenceMetric.insert(uuid: SecureRandom.uuid, message_inference_request_id: request)
      Legion::Data::Models::LLM::Message.insert(uuid: SecureRandom.uuid, conversation_id: keep, role: 'user', seq: 1)
      Legion::Data::Models::LLM::ConversationCompaction.insert(uuid: SecureRandom.uuid, conversation_id: keep)
      2.times { Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff) }
      allow(described_class.log).to receive(:warn)

      expect(described_class.purge_expired).to include(result: :ok, deleted: 2, deferred: 1)
      expect(described_class.log).to have_received(:warn).with(include('deferred=1', 'reason=purge_max_children limit=2')).once
      expect(Legion::Data::Models::LLM::Conversation.select_map(:id)).to eq([keep])
      expect(Legion::Data::Models::LLM::MessageInferenceMetric[metric].message_inference_request_id).to eq(request)
    end

    it 'shares the child budget across a batch and starts a fresh budget on the next page' do
      retention.merge!(purge_batch_size: 3, purge_max_batches: 1)
      owners = Array.new(3) { Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff) }
      owners.each { |id| Legion::Data::Models::LLM::MessageInferenceRequest.insert(uuid: SecureRandom.uuid, conversation_id: id) }

      expect(described_class.purge_expired).to include(result: :ok, deleted: 2, deferred: 0)
      expect(Legion::Data::Models::LLM::Conversation.select_map(:id)).to eq([owners.last])
      expect(described_class.purge_expired).to include(result: :ok, deleted: 1, deferred: 0)
    end

    it 'preserves a renewed owner between the child count and deletion' do
      id = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff)
      allow(db).to receive(:execute).and_wrap_original do |operation, sql, *args, &block|
        Legion::Data::Models::LLM::Conversation.where(id: id).update(expires_at: cutoff + 60) if sql.start_with?('DELETE')
        operation.call(sql, *args, &block)
      end

      expect(described_class.purge_expired).to include(result: :ok, deleted: 0, deferred: 0)
      expect(Legion::Data::Models::LLM::Conversation.where(id: id, expires_at: cutoff + 60).count).to eq(1)
    end

    it 'rejects invalid child budgets before a delete' do
      id = Legion::Data::Models::LLM::Conversation.insert(uuid: SecureRandom.uuid, expires_at: cutoff)
      [nil, 0, -1, 1.5, '25', 25_001].each do |value|
        retention[:purge_max_children] = value
        expect { described_class.purge_expired }.to raise_error(ArgumentError, /purge_max_children/)
      end
      expect(Legion::Data::Models::LLM::Conversation[id]).not_to be_nil
    end
  end

  context 'with the shared cache connected' do
    let(:cache) { {} }
    let(:uuid) { SecureRandom.uuid }
    let(:conversation) do
      Legion::Extensions::Llm::Ledger::Runners::Conversations.find_or_create(uuid: uuid, attrs: { expires_at: cutoff - 1 })
    end

    before do
      allow(Legion::Cache).to receive(:connected?).and_return(true)
      allow(Legion::Cache).to receive(:set) { |key, value, **| cache[key] = value }
      allow(Legion::Cache).to receive(:get) { |key| cache[key] }
      allow(Legion::Cache).to receive(:delete) { |key, **| cache.delete(key) }
      expect(conversation[:uuid]).to eq(uuid)
      expect(cache.size).to eq(2)
    end

    it 'retires both the ID and UUID lookup so the next use creates a fresh conversation' do
      expect(described_class.purge_expired).to include(result: :ok, deleted: 1)
      expect(cache).to be_empty
      expect(Legion::Extensions::Llm::Ledger::Runners::Conversations.fetch(id: conversation[:id])).to be_nil
      expect(Legion::Extensions::Llm::Ledger::Runners::Conversations.fetch(uuid: uuid)).to be_nil
      replacement = Legion::Extensions::Llm::Ledger::Runners::Conversations.find_or_create(uuid: uuid)
      expect(replacement[:id]).not_to eq(conversation[:id])
    end

    it 'keeps every lookup for a deferred owner while retiring the next expired conversation' do
      allow(Legion::Data::Models::LLM::Conversation.db).to receive(:database_type).and_return(:postgres)
      retention.merge!(purge_batch_size: 1, purge_max_batches: 1, purge_max_children: 1)
      2.times { Legion::Data::Models::LLM::MessageInferenceRequest.insert(uuid: SecureRandom.uuid, conversation_id: conversation[:id]) }
      before = cache.dup
      other = Legion::Extensions::Llm::Ledger::Runners::Conversations.find_or_create(uuid: SecureRandom.uuid, attrs: { expires_at: cutoff })

      expect(described_class.purge_expired).to include(result: :ok, deleted: 1, deferred: 1)
      expect(cache).to eq(before)
      expect(Legion::Data::Models::LLM::Conversation[other[:id]]).to be_nil
    end

    it 'retires route and context lookups only on commit and rejects a late refill without a current request' do
      models = Legion::Data::Models::LLM
      runners = Legion::Extensions::Llm::Ledger::Runners
      request = models::MessageInferenceRequest.insert(uuid: SecureRandom.uuid, conversation_id: conversation.fetch(:id))
      route = models::RouteAttempt.create(message_inference_request_id: request, attempt_no: 1, status: 'success')
      event = models::ContextAccountingEvent.create(message_inference_request_id: request, request_ref: 'fixture', event_type: 'estimate', component: 'system')
      records = { runners::RouteAttempts => route, runners::ContextAccountingEvents => event }
      records.each { |reader, row| expect(reader.fetch(id: row.id)).to include(uuid: row.uuid) }
      warm = cache.dup
      expect(warm.size).to eq(6)
      models::Conversation.db.transaction(rollback: :always) do
        expect(described_class.purge_expired).to include(result: :ok, deleted: 1)
        expect(cache).to eq(warm)
      end
      expect(cache).to eq(warm)
      expect(described_class.purge_expired).to include(result: :ok, deleted: 1)
      expect(cache).to be_empty
      cache.merge!(warm)
      records.each do |reader, row|
        expect(reader.fetch(id: row.id)).to be_nil
        expect(reader.fetch(uuid: row.uuid)).to be_nil
      end
    end

    it 'invalidates only after the enclosing transaction commits' do
      db = Legion::Data::Models::LLM::Conversation.db
      db.transaction(rollback: :always) do
        described_class.purge_expired
        expect(cache.size).to eq(2)
      end
      expect(Legion::Data::Models::LLM::Conversation[conversation[:id]]).not_to be_nil
      expect(cache.size).to eq(2)
      db.transaction do
        described_class.purge_expired
        expect(cache.size).to eq(2)
      end
      expect(cache).to be_empty
    end
  end
end
