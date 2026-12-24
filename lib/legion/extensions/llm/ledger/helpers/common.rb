# frozen_string_literal: true

require 'digest'
require 'time'
require 'legion/json'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Helpers
          module Common
            extend self
            include Legion::JSON::Helper

            # Expired aliases and old ID-only values cannot establish that an
            # owner still exists. A cache miss falls back to the named model.
            def self.current_conversation?(record:, **)
              return false unless record.is_a?(Hash) && record[:id].is_a?(Integer) && record.key?(:expires_at)

              expires = record[:expires_at]
              return true if expires.nil?

              instant = expires.is_a?(String) ? Time.parse(expires) : expires.to_time
              # Data 077 stores a wall clock without a zone. Sequel may
              # attach the machine offset on read. A cache hit must be
              # current by both that UTC wall clock and the actual instant.
              now = Time.now.utc
              instant > now && instant + instant.utc_offset > now
            end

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
