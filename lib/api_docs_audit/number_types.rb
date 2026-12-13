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
  # Fields documented as integer that hold floats, found from the schema and
  # the code rather than from responses, which may only ever hold whole numbers
  # (design D8), and model names defined twice with different properties
  # (design D9).
  class NumberTypes
    INTEGER = %w[integer int].freeze
    NUMBER = %w[number float double numeric].freeze

    # values: an EnumValues, for its model resolution (design D2) and parsing
    def initialize(docs:, values:, columns: nil)
      @docs = docs
      @values = values
      @columns = columns
    end

    # { model => [fields] } documented as integer and never as a number, in
    # every definition of the name
    def integer_fields
      @integer_fields ||= @docs.definitions.keys.sort.each_with_object({}) do |model, found|
        fields = @docs.definitions[model].reject(&:malformed).flat_map do |definition|
          definition.properties.select { |_, schema| integer?(schema) }.keys
        end
        found[model] = fields.uniq.sort unless fields.empty?
      end
    end

    # integer_should_be_number findings. A field on the model's own table or
    # in its own files is "auto". Without a table or class of its name, a
    # column is used when every table with one of that name holds floats, and
    # code when any file under app/models assigns it with to_f; those are
    # "review".
    def findings(models = integer_fields.keys)
      models.flat_map do |model|
        fields = integer_fields.fetch(model, [])
        fields.filter_map { |field| column_finding(model, field) || code_finding(model, field) }
      end
    end

    # duplicate_model findings: a name defined in more than one file with
    # properties that differ
    def duplicates
      @docs.definitions.sort.filter_map do |model, definitions|
        definitions = definitions.reject(&:malformed)
        next if definitions.map(&:file).uniq.size < 2 || definitions.map(&:properties).uniq.size < 2

        source = definitions.map { |definition| "#{definition.file}:#{definition.line}" }.join(", ")
        build("duplicate_model", "static", model, nil, nil, nil, source)
      end
    end

    private

    def integer?(schema)
      return false unless schema.is_a?(Hash)

      types = Array(schema["type"]).map { |type| type.to_s.downcase }
      types.intersect?(INTEGER) && !types.intersect?(NUMBER)
    end

    def column_finding(model, field)
      return nil unless @columns

      table = @columns.table_for(model)
      if table
        return nil unless @columns.type_for(model, field) == "number"

        return finding(model, field, "column", "auto", "#{table}.#{field}")
      end

      tables = @columns.tables_with(field)
      return nil if tables.empty? || tables.values.uniq != ["number"]

      finding(model, field, "column", "review", tables.keys.sort.map { |name| "#{name}.#{field}" }.join(", "))
    end

    def code_finding(model, field)
      files = @values.model_files(model)
      files ? scoped_code(model, field, files) : tree_code(model, field)
    end

    def scoped_code(model, field, files)
      files.each do |path|
        line = @values.float_fields(path)[field]
        return finding(model, field, "code", "auto", "#{path}:#{line}") if line
      end
      nil
    end

    def tree_code(model, field)
      found = tree_files.fetch(field, []).filter_map do |path|
        line = @values.float_fields(path)[field]
        "#{path}:#{line}" if line
      end
      found.empty? ? nil : finding(model, field, "code", "review", found.join(", "))
    end

    # { field => files } under app/models with a line naming the field and
    # to_f, for the integer fields of models without a class, from one search
    def tree_files
      @tree_files ||= begin
        fields = integer_fields.reject { |model, _| @values.model_files(model) }.values.flatten.uniq
        pattern = /\b(#{fields.map { |field| Regexp.escape(field) }.join("|")})\b.*\bto_f\b/
        found = Hash.new { |hash, field| hash[field] = [] }
        @values.tree_lines(["to_f"]) do |path, line|
          next unless path.start_with?("app/models/")

          line.scan(pattern) { |(field)| found[field] << path unless found[field].include?(path) }
        end
        found
      end
    end

    def finding(model, field, evidence, apply, source)
      build("integer_should_be_number", evidence, model, field, "integer", "number", source, apply:)
    end

    def build(kind, evidence, model, field, documented, observed, source, apply: "review")
      Comparison::Finding.new(action: nil, kind:, apply:, evidence:, model:, field:, documented:, observed:, source:)
    end
  end
end
