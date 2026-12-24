# frozen_string_literal: true

require 'legion/settings/helper'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Actor
          class Reconciliation < Legion::Extensions::Actors::Every
            include Legion::Settings::Helper

            def runner_class = self.class
            def runner_function = 'run'

            def time
              policy = settings[:reconciliation]
              seconds = policy[:interval_seconds] if policy.is_a?(Hash)
              unless seconds.is_a?(Numeric) && seconds.real? && seconds.finite? && seconds.positive?
                raise ArgumentError,
                      'Invalid Ledger reconciliation interval'
              end

              seconds
            end

            def run(**)
              tools = Legion::Extensions::Llm::Ledger::Runners::Reconciliation.link_orphaned_tool_calls
              metering = Legion::Extensions::Llm::Ledger::Runners::Reconciliation.link_metering_messages
              tools[:result] == :error ? tools : metering
            end

            def run_now?
              false
            end

            def use_runner?
              false
            end

            def check_subtask?
              false
            end

            def generate_task?
              false
            end
          end
        end
      end
    end
  end
end
