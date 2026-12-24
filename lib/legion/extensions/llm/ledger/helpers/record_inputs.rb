# frozen_string_literal: true

require 'legion/extensions/llm/utils'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Helpers
          # Keep positional Ruby entry points inherited. Existing runner
          # aliases stay keyword-only in the host catalog.
          module RecordInputs
            # Subscription has already decoded a flat delivery. Direct Ruby callers
            # can supply a decoded payload with its complete delivery metadata.
            def self.normalize_insert_args(payload:, metadata:, message:, **)
              payload = message.fetch('payload', payload)
              metadata = message.fetch('metadata', metadata)
              flat = payload.nil?
              record = flat ? message.except('metadata', 'payload') : payload
              raise ArgumentError, 'expected a decoded Ledger record' unless record.is_a?(Hash) && !record.empty?
              raise ArgumentError, 'expected Ledger metadata' unless metadata.nil? || metadata.is_a?(Hash)

              body = Legion::Extensions::Llm::Utils.deep_symbolize_keys(record)
              envelope = metadata || {}
              headers = envelope.fetch(:headers) { envelope['headers'] }
              properties = envelope.fetch(:properties) { envelope['properties'] }
              raise ArgumentError, 'expected Ledger headers' unless headers.nil? || headers.is_a?(Hash)
              raise ArgumentError, 'expected Ledger properties' unless properties.nil? || properties.is_a?(Hash)

              headers = headers.to_h.transform_keys(&:to_s)
              if headers.empty?
                body.each do |key, value|
                  name = key.to_s
                  headers[name] = value if name.start_with?('x-legion-') || name == 'legion_protocol_version'
                end
              end
              properties = properties.to_h.transform_keys { |key| key.is_a?(String) ? key.to_sym : key }
              if flat
                # Subscription#process_message places the delivery IDs and routing
                # key on the record. Explicit properties always take precedence.
                properties = body.slice(:message_id, :correlation_id, :routing_key).merge(properties)
                body[:metadata] = envelope if !envelope.empty? && envelope.keys.none? { |key| %w[headers properties].include?(key.to_s) }
              end
              [body, envelope.except('headers', 'properties').merge(headers: headers, properties: properties)]
            end

            module Metering
              def write_metering_record(payload = nil, metadata = {}, **message)
                insert(payload: payload, metadata: metadata, **message)
              end
            end

            module Prompts
              def write_prompt_record(payload = nil, metadata = {}, **message)
                insert(payload: payload, metadata: metadata, **message)
              end
            end

            module Tools
              def write_tool_record(payload = nil, metadata = {}, **message)
                insert(payload: payload, metadata: metadata, **message)
              end
            end

            module Skills
              def write_skill_record(payload = nil, metadata = {}, **message)
                insert(payload: payload, metadata: metadata, **message)
              end
            end

            module RegistryAvailability
              def write_registry_availability_record(payload = nil, metadata = {}, **message)
                insert(payload: payload, metadata: metadata, **message)
              end
            end

            module Escalations
              def write_escalation_record(payload = nil, metadata = {}, **message)
                insert(payload: payload, metadata: metadata, **message)
              end
            end
          end
        end
      end
    end
  end
end
