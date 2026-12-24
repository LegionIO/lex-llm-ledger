# frozen_string_literal: true

require 'legion/settings'
require 'legion/settings/helper'
require 'legion/extensions/llm/ledger/helpers/common'

module Legion
  module Extensions
    module Llm
      module Ledger
        def self.default_settings(**)
          {
            cache_ttl:      {
              identity: 3600, conversations: 300, messages: 120, requests: 120,
              responses: 120, metrics: 120, route_attempts: 120, context_accounting_events: 60
            },
            reconciliation: { interval_seconds: 120, batch_size: 200, lookback_seconds: 300 },
            retention:      {
              default_days:       90,
              phi_ttl_days:       30,
              purge_batch_size:   25,
              purge_max_batches:  100,
              purge_max_children: 5_000
            },
            tool_write:     {
              response_retry_attempts: 3,
              response_retry_delay:    1
            }
          }
        end
      end
    end
  end
end

# Only cache readers need standalone defaults. The host owns inherited
# retention and reconciliation. Direct maintenance requires its own policy.
Legion::Settings.merge_settings(:extensions, llm: { ledger: Legion::Extensions::Llm::Ledger.default_settings.slice(:cache_ttl) })
