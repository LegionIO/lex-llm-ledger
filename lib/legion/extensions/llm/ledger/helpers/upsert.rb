# frozen_string_literal: true

require 'sequel'

module Legion
  module Extensions
    module Llm
      module Ledger
        module Helpers
          # Resolves the `insert_conflict` options for a lock-free, coalescing
          # upsert keyed on uuid.
          #
          # On a uuid conflict every incoming column is merged with COALESCE so a
          # redelivery or later enrichment fills gaps without ever clobbering a
          # populated column with a blank one — the audit row only ever gains data.
          #
          #   string/text: COALESCE(NULLIF(existing, ''), excluded)  # '' counts as empty
          #   other types: COALESCE(existing, excluded)              # NULLIF on non-text errors on PG
          #
          # When there is nothing to coalesce (only uuid supplied) the options
          # degrade to `DO NOTHING` — an empty `DO UPDATE SET` is invalid SQL.
          #
          # No lock, no rescue, no retry: the same logical row carries a stable
          # uuid and merges in place, so the composite-unique collision that used
          # to nack-and-loop cannot occur.
          module Upsert
            extend self

            EMPTY_STRING_TYPES = %i[string text blob].freeze

            # Options hash to splat into Dataset#insert_conflict. `target: :uuid`
            # always; `update:` only when there is at least one non-uuid column.
            # Works for both model-backed tables (pass db: model.db,
            # table: model.table_name) and raw tables without a Sequel::Model.
            def upsert_conflict_opts(db:, table:, attrs:)
              update = upsert_coalesce_update(
                table:        table,
                attrs:        attrs,
                column_types: upsert_column_types(db: db, table: table)
              )
              update.empty? ? { target: :uuid } : { target: :uuid, update: update }
            end

            # Column => COALESCE expression for every column in `attrs` except uuid.
            def upsert_coalesce_update(table:, attrs:, column_types:)
              attrs.each_key.with_object({}) do |column, update|
                next if column == :uuid

                existing = Sequel[table][column]
                incoming = Sequel[:excluded][column]

                update[column] =
                  if EMPTY_STRING_TYPES.include?(column_types[column])
                    Sequel.function(:coalesce, Sequel.function(:nullif, existing, ''), incoming)
                  else
                    Sequel.function(:coalesce, existing, incoming)
                  end
              end
            end

            # Column-name => Sequel type symbol, memoized per table.
            def upsert_column_types(db:, table:)
              @upsert_column_types ||= {}
              @upsert_column_types[table] ||=
                db.schema(table).each_with_object({}) do |(name, info), types|
                  types[name] = info[:type]
                end
            end
          end
        end
      end
    end
  end
end
