# frozen_string_literal: true

require 'digest'
require 'legion/json'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Helpers
          module Common
            extend self
            include Legion::JSON::Helper

            private

            def stable_uuid(value)
              raw = value.to_s
              return raw if raw.length <= 36

              deterministic_uuid(raw)
            end

            def deterministic_uuid(value)
              hex = Digest::SHA256.hexdigest(value.to_s)[0, 32]
              "#{hex[0, 8]}-#{hex[8, 4]}-#{hex[12, 4]}-#{hex[16, 4]}-#{hex[20, 12]}"
            end

            def sha256_ref(value)
              return nil if value.nil?

              raw = value.is_a?(String) ? value : json_dump(value)
              Digest::SHA256.hexdigest(raw)[0, 64]
            end

            def present?(value)
              !value.nil? && !(value.respond_to?(:empty?) && value.empty?)
            end
          end
        end
      end
    end
  end
end
