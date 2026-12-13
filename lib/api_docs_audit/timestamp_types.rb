# frozen_string_literal: true

#
# Copyright (C) 2026 - present Instructure, Inc.
#
# This file is part of Canvas.
#
# Canvas is free software: you can redistribute it and/or modify it under
# the terms of the GNU Affero General Public License as published by the Free
# Software Foundation, version 3 of the License.
#
# Canvas is distributed in the hope that it will be useful, but WITHOUT ANY
# WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR
# A PARTICULAR PURPOSE. See the GNU Affero General Public License for more
# details.
#
# You should have received a copy of the GNU Affero General Public License along
# with this program. If not, see <http://www.gnu.org/licenses/>.
#

module ApiDocsAudit
  # Fields documented as a plain string whose column is a timestamp or a date
  # (design D1 of type-timestamps-and-nested-objects). Needs no responses, so
  # the lint can report them.
  class TimestampTypes
    KIND = "string_should_be_datetime"

    def initialize(docs:, columns:)
      @docs = docs
      @columns = columns
    end

    # { model => [fields] } documented as a string, with no format, in every
    # definition of the name
    def string_fields
      @string_fields ||= @docs.definitions.keys.sort.each_with_object({}) do |model, found|
        fields = @docs.definitions[model].reject(&:malformed).flat_map do |definition|
          definition.properties.select { |_, schema| self.class.plain_string?(schema) }.keys
        end
        found[model] = fields.uniq.sort unless fields.empty?
      end
    end

    # A string, or a string or null, with no format that already says what it holds
    def self.plain_string?(schema)
      return false unless schema.is_a?(Hash) && !schema.key?("$ref") && !schema.key?("format")

      types = Array(schema["type"]).flat_map { |type| type.to_s.downcase.split("|") }.map(&:strip) - ["null"]
      types == ["string"]
    end

    # string_should_be_datetime findings, observed "datetime" or "date". A
    # column on the model's own table is "auto". Without a table of the
    # model's name, the column is used when every table with one of that name
    # holds the same kind, for review.
    def findings(models = string_fields.keys)
      return [] unless @columns

      models.flat_map do |model|
        string_fields.fetch(model, []).filter_map { |field| column_finding(model, field) }
      end
    end

    private

    def column_finding(model, field)
      table = @columns.table_for(model)
      if table
        type = @columns.type_for(model, field)
        return nil unless ColumnTypes::TIMESTAMP_FAMILIES.include?(type)

        return finding(model, field, type, "auto", "#{table}.#{field}")
      end

      tables = @columns.tables_with(field)
      types = tables.values.uniq
      return nil unless types.size == 1 && ColumnTypes::TIMESTAMP_FAMILIES.include?(types.first)

      finding(model, field, types.first, "review", tables.keys.sort.map { |name| "#{name}.#{field}" }.join(", "))
    end

    def finding(model, field, type, apply, source)
      Comparison::Finding.new(action: nil, kind: KIND, apply:, evidence: "column", model:, field:, documented: "string", observed: type, source:)
    end
  end
end
