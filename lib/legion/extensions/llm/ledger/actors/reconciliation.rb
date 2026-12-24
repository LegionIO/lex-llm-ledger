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
              seconds = settings[:reconciliation][:interval_seconds]
              unless seconds.is_a?(Numeric) && seconds.real? && seconds.finite? && seconds.positive?
                raise ArgumentError,
                      'Invalid Ledger reconciliation interval'
              end

              seconds
            end

            def run(**)
              Legion::Extensions::Llm::Ledger::Runners::Reconciliation.link_orphaned_tool_calls
              Legion::Extensions::Llm::Ledger::Runners::Reconciliation.link_metering_messages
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
