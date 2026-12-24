# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'legion/data/models/llm/conversation_compaction'

RSpec.describe 'Ledger maintenance progress' do
  let(:purge) { Legion::Extensions::Llm::Ledger::Runners::RetentionPurge }
  let(:reconcile) { Legion::Extensions::Llm::Ledger::Runners::Reconciliation }
  let(:tools) { Legion::Data::Models::LLM::ToolCall }
  let(:requests) { Legion::Data::Models::LLM::MessageInferenceRequest }
  let(:messages) { Legion::Data::Models::LLM::Message }
  let(:conversations) { Legion::Data::Models::LLM::Conversation }
  let(:compactions) { Legion::Data::Models::LLM::ConversationCompaction }
  let(:owner) { conversations.create(expires_at: Time.now.utc - 60) }
  let(:other) { conversations.create(expires_at: Time.now.utc + 3600) }
  let(:policy) { { purge_batch_size: 1, purge_max_batches: 1, purge_max_children: 1 } }

  let(:reconcile_settings) { { batch_size: 2, lookback_seconds: 300, interval_seconds: 90 } }

  around do |example|
    Legion::Settings.with_overlay(extensions: { llm: { ledger: { retention: policy, reconciliation: reconcile_settings } } }) { example.run }
  end

  it 'keeps the Ledger scan separate from a previously registered LLM parent' do
    script = <<~RUBY
      require 'legion/settings'
      require 'legion/extensions/llm/ledger/helpers/sweep_window'
      Legion::Settings::Extensions.register_extension('lex-llm')
      window = Legion::Extensions::Llm::Ledger::Helpers::SweepWindow.allocate
      scope = { reconciliation: { batch_size: 71 }, ledger: { reconciliation: { batch_size: 3 } } }
      Legion::Settings.with_overlay(extensions: { llm: scope }) do
        abort 'wrong scan owner' unless window.settings[:reconciliation][:batch_size] == 3
      end
    RUBY
    _, errors, status = Open3.capture3({ 'LEGION_DNS_BOOTSTRAP' => 'false' }, RbConfig.ruby, '-Ilib', '-e', script)
    expect(status).to be_success, errors
  end

  it 'rejects an invalid policy before selecting any scan rows' do
    actor = Legion::Extensions::Llm::Ledger::Actor::Reconciliation.allocate
    Legion::Settings.with_overlay(extensions: { llm: { ledger: { reconciliation: nil } } }) do
      expect(tools).not_to receive(:max)
      expect { actor.time }.to raise_error(ArgumentError, /interval/)
      expect { reconcile.link_orphaned_tool_calls }.to raise_error(ArgumentError, /reconciliation settings/)
    end
  end

  it 'preserves a failed tool pass when the metering scan finds no work' do
    actor = Legion::Extensions::Llm::Ledger::Actor::Reconciliation.allocate
    allow(tools).to receive(:where).and_raise(Sequel::Error, 'tool scan failed')
    expect(reconcile).to receive(:link_metering_messages).and_call_original
    expect(actor.run).to eq(result: :error, error: 'tool scan failed')
  end

  it 'returns the first failure after both scans and keeps the empty success shape' do
    actor = Legion::Extensions::Llm::Ledger::Actor::Reconciliation.allocate
    expect(actor.run).to eq(result: :ok, linked: 0)
    allow(requests).to receive(:where).and_raise(Sequel::Error, 'metering scan failed')
    expect(actor.run).to eq(result: :error, error: 'metering scan failed')
    allow(tools).to receive(:where).and_raise(Sequel::Error, 'tool scan failed')
    expect(actor.run).to eq(result: :error, error: 'tool scan failed')
  end

  it 'routes both scheduled repairs to the actor and honors the configured cadence' do
    actor = Legion::Extensions::Llm::Ledger::Actor::Reconciliation.allocate
    expect(actor.runner_class).to eq(actor.class)
    expect(actor.time).to eq(90)
    request = pending(key: 'both')
    reply = response(request: request)
    user = question(key: 'both')
    call = orphan(key: 'both')
    actor.public_send(actor.runner_function)
    expect(call.refresh.message_inference_response_id).to eq(reply.id)
    expect(request.refresh.latest_message_id).to eq(user.id)
  end

  it 'rechecks the selected response before linking a tool' do
    request = pending(key: 'updated')
    reply = response(request: request)
    tool = orphan(key: 'updated')
    prior = reply.values.slice(:id, :access_scope, :identity_principal_id, :identity_id)
    reply.update(access_scope: 'private')
    linked = Legion::Extensions::Llm::Ledger::Helpers::ToolLink.link(
      row: tool.values, conversation_id: owner.id, index: 1, response_id: reply.id, request: request.values, response: prior
    )
    expect(linked).to eq(0)
    expect(tool.refresh.message_inference_response_id).to be_nil
  end

  it 'preserves the time window until the last selected page' do
    now = Time.now.utc
    2.times { |i| pending(key: "early-#{i}") }
    last = pending(key: 'edge', inserted_at: now - 250)
    user = question(key: 'edge')
    expect(reconcile.link_metering_messages).to include(linked: 0)
    allow(Time).to receive(:now).and_return(now + 150)
    expect(reconcile.link_metering_messages).to include(linked: 1)
    expect(last.refresh.latest_message_id).to eq(user.id)
  end

  def question(key:, **attributes)
    messages.create({ uuid: "request-message:#{key}", role: 'user', seq: 1, conversation_id: owner.id }.merge(attributes))
  end

  def pending(key:, **attributes)
    requests.create({ request_ref: key, conversation_id: owner.id, inserted_at: Time.now.utc }.merge(attributes))
  end

  def response(request:)
    Legion::Data::Models::LLM::MessageInferenceResponse.create(message_inference_request_id: request.id)
  end

  def orphan(key:, **attributes)
    ref = "call-#{key}"
    uuid = Legion::Extensions::Llm::Ledger::Helpers::ToolLink.uuid(request_ref: key, tool_ref: ref, index: 1)
    tools.create({ uuid: uuid, conversation_id: owner.id, tool_call_index: 1, tool_name: 'sample', provider_tool_call_ref: ref,
                   inserted_at: Time.now.utc }.merge(attributes))
  end

  it 'advances past deferred owners and wraps to recheck a previously oversized compaction graph' do
    older = compactions.create(conversation_id: owner.id)
    compactions.create(conversation_id: owner.id)
    small = conversations.create(expires_at: owner.expires_at)
    compactions.create(conversation_id: small.id)
    expect(purge.purge_expired).to include(result: :ok, deleted: 0, deferred: 1)
    expect(purge.purge_expired).to include(result: :ok, deleted: 1)
    expect(conversations[small.id]).to be_nil
    expect(compactions.count).to eq(2)
    older.delete
    expect(purge.purge_expired).to include(result: :ok, deleted: 1)
    expect(compactions.count).to eq(0)
  end

  it 'does not advance an aborted page or select a renewed owner' do
    2.times { compactions.create(conversation_id: owner.id) }
    small = conversations.create(expires_at: owner.expires_at)
    compactions.create(conversation_id: small.id)
    conversations.db.transaction(rollback: :always) { purge.purge_expired }
    expect(purge.purge_expired).to include(deleted: 0, deferred: 1)
    small.update(expires_at: Time.now.utc + 600)
    expect(purge.purge_expired).to include(deleted: 0)
    expect(conversations[small.id]).not_to be_nil
  end

  it 'holds cross-owner message links and retires all three redundant links only for the selected owner' do
    policy[:purge_max_children] = 10
    parent = pending(key: 'tool')
    question = messages.create(conversation_id: owner.id, role: 'user', seq: 1)
    answer = messages.create(conversation_id: owner.id, role: 'assistant', seq: 2)
    retained = messages.create(conversation_id: other.id, role: 'user', seq: 1)
    compactions.create(conversation_id: owner.id, replaces_message_from_id: question.id, replaces_message_to_id: answer.id)
    tool = tools.create(conversation_id: owner.id, message_inference_response_id: response(request: parent).id,
                        requested_by_message_id: retained.id, result_message_id: answer.id, tool_name: 'sample')
    expect(purge.purge_expired).to include(deleted: 0, deferred: 1)
    expect(tool.refresh.requested_by_message_id).to eq(retained.id)
    tool.update(requested_by_message_id: question.id)
    expect(purge.purge_expired).to include(result: :ok, deleted: 1, deferred: 0)
    expect(tools[tool.id]).to be_nil
    expect(messages.order(:id).select_map(:id)).to eq([retained.id])
  end

  it 'reaches a metering request beyond the first page and picks up a late first message on the following pass' do
    count = reconcile_settings[:batch_size]
    count.times { |i| pending(key: "unlinked-#{i}") }
    target = pending(key: 'late')
    message = question(key: 'late')
    expect(reconcile.link_metering_messages).to eq(result: :ok, linked: 0)
    expect(reconcile.link_metering_messages).to eq(result: :ok, linked: 1)
    expect(target.refresh.latest_message_id).to eq(message.id)
    early = question(key: 'unlinked-0', seq: 2)
    expect(reconcile.link_metering_messages).to eq(result: :ok, linked: 1)
    expect(requests.first(request_ref: 'unlinked-0').latest_message_id).to eq(early.id)
  end

  it 'reaches a tool after a full unmatched page' do
    count = reconcile_settings[:batch_size]
    count.times { |i| orphan(key: "other-#{i}") }
    answer = response(request: pending(key: 'target'))
    target = orphan(key: 'target')
    expect(reconcile.link_orphaned_tool_calls).to eq(result: :ok, linked: 0)
    expect(reconcile.link_orphaned_tool_calls).to eq(result: :ok, linked: 1)
    expect(target.refresh.message_inference_response_id).to eq(answer.id)
  end

  it 'pages request candidates within a busy tool owner' do
    count = reconcile_settings[:batch_size]
    count.times { |i| pending(key: "other-#{i}") }
    answer = response(request: pending(key: 'target'))
    target = orphan(key: 'target')
    expect(reconcile.link_orphaned_tool_calls).to eq(result: :ok, linked: 0)
    expect(reconcile.link_orphaned_tool_calls).to eq(result: :ok, linked: 1)
    expect(target.refresh.message_inference_response_id).to eq(answer.id)
  end

  it 'leaves mismatched scopes and identities unlinked' do
    request = pending(key: 'private', caller_principal_id: 17)
    response(request: request)
    question(key: 'private', access_scope: 'private')
    tool = orphan(key: 'private', identity_principal_id: 28)
    expect(reconcile.link_metering_messages).to eq(result: :ok, linked: 0)
    expect(reconcile.link_orphaned_tool_calls).to eq(result: :ok, linked: 0)
    expect(request.refresh.latest_message_id).to be_nil
    expect(tool.refresh.message_inference_response_id).to be_nil
  end

  it 'does not attach a message or tool after the original record moves' do
    request = pending(key: 'moved')
    message = question(key: 'moved')
    tool = orphan(key: 'moved')
    answer = response(request: request)
    requests.where(id: request.id).update(conversation_id: other.id)
    tools.where(id: tool.id).update(conversation_id: other.id)
    expect(reconcile.send(:attach_message, request: request, source: messages.where(id: message.id), message: message)).to eq(0)
    expect(Legion::Extensions::Llm::Ledger::Helpers::ToolLink.link(row: tool.values, conversation_id: owner.id, index: 1, response_id: answer.id)).to eq(0)
    expect(request.refresh.latest_message_id).to be_nil
    expect(tool.refresh.values).to include(conversation_id: other.id, message_inference_response_id: nil)
  end
end
