# frozen_string_literal: true

require 'spec_helper'
require 'open3'

RSpec.describe Legion::Extensions::Llm::Ledger, 'cache lifetimes' do
  it 'reads the active settings on each fill without registering cache readiness as an operation' do
    reader = Legion::Extensions::Llm::Ledger::Runners::Messages
    expect(reader.public_instance_methods(false) | reader.methods(false)).not_to include(:cache_available?)
    conversation = Legion::Data::Models::LLM::Conversation.create(uuid: 'owner')
    row = Legion::Data::Models::LLM::Message.create(conversation_id: conversation.id, seq: 1, role: 'user')
    allow(reader).to receive(:cache_connected?).and_return(true)
    allow(reader).to receive(:cache_get).and_return(nil)
    writes = []
    allow(reader).to receive(:cache_set) { |_, _, ttl:| writes << ttl }

    reader.fetch(id: row.id)
    Legion::Settings.with_overlay(extensions: { llm: { ledger: { cache_ttl: { messages: 11 } } } }) do
      reader.fetch(id: row.id)
    end
    reader.fetch(id: row.id)
    original = described_class.default_settings[:cache_ttl][:messages]
    expect(writes).to eq([original, original, 11, 11, original, original])
  end

  it 'preserves explicit Ledger values and fills defaults on a direct load with only the LLM parent registered' do
    program = <<~RUBY
      require 'legion/settings'
      Legion::Settings.load(config_dir: Dir.home)
      Legion::Settings::Extensions.register_extension('lex-llm', segments: [:llm])
      named = { cache_ttl: { messages: 31 }, retention: { default_days: 17 }, reconciliation: { batch_size: 22 } }
      Legion::Settings.merge_settings(:extensions, llm: { cache_ttl: { messages: 7 }, ledger: named })
      require 'legion/extensions/llm/ledger/runners/messages'
      require 'legion/extensions/llm/ledger/helpers/identity_resolution'
      require 'legion/extensions/llm/ledger/runners/prompts'
      require 'legion/extensions/llm/ledger/runners/retention_purge'

      reader = Legion::Extensions::Llm::Ledger::Runners::Messages
      identity = Legion::Extensions::Llm::Ledger::Helpers::IdentityResolution
      defaults = Legion::Extensions::Llm::Ledger.default_settings[:cache_ttl]
      abort unless reader.settings[:cache_ttl][:messages] == 31
      abort unless identity.settings[:cache_ttl][:identity] == defaults.fetch(:identity)
      abort unless Legion::Settings[:extensions][:llm][:cache_ttl][:messages] == 7
      abort unless Legion::Extensions::Llm::Ledger::Runners::Prompts.settings[:retention] == { default_days: 17 }
      abort unless Legion::Extensions::Llm::Ledger::Runners::RetentionPurge.settings[:reconciliation] == { batch_size: 22 }
      abort if reader.cache_connected?
      abort unless Sequel::DATABASES.empty?
    RUBY
    _, error, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', program)
    expect(status).to be_success, error
  end
end
