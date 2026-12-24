# frozen_string_literal: true

RSpec.describe Legion::Extensions::Llm::Ledger::Runners::Skills do
  it 'preserves one skill event when a flat message is repeated in an envelope' do
    message = { event_id: 'skill-1', request_id: 'request-2', skill: { name: 'summarize' }, duration_ms: 7 }
    expect(described_class.insert(**message)).to eq(result: :ok)
    expect(described_class.write_skill_record(payload: message)).to eq(result: :ok)
    expect(Legion::Data::Models::LLM::SkillEvent.where(uuid: 'skill-1').select_map(%i[skill_name duration_ms])).to eq([['summarize', 7]])
  end
end
