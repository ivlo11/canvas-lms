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
  # JSON type families for database columns, read from a schema dump such as
  # db/structure.sql, or from db/migrate when there is none, so a documented
  # type can be checked even when no spec returned the field. Timestamp and
  # date columns are "datetime" and "date", which the API returns as ISO 8601
  # strings (design D1 of type-timestamps-and-nested-objects).
  class ColumnTypes
    # The JSON type of each family that isn't one itself
    JSON_TYPES = { "datetime" => "string", "date" => "string" }.freeze
    TIMESTAMP_FAMILIES = %w[datetime date].freeze
    MIGRATIONS = "db/migrate/*.rb"
    # Rails column types in migrations
    MIGRATION_FAMILIES = {
      "bigint" => "integer",
      "integer" => "integer",
      "float" => "number",
      "decimal" => "number",
      "numeric" => "number",
      "boolean" => "boolean",
      "string" => "string",
      "text" => "string",
      "timestamp" => "datetime",
      "datetime" => "datetime",
      "date" => "date",
      "uuid" => "string",
    }.freeze
    NAME = /[:"'](\w+)["']?/
    TABLE_BLOCK = /^\s*(create_table|change_table)\(?\s*#{NAME.source}/
    TABLE_COLUMN = /^\s*t\.(\w+)(?:\(\s*|\s+)#{NAME.source}(?:\s*,\s*:(\w+))?/
    TIMESTAMPS = /^\s*t\.timestamps\b/
    TABLE_CHANGE = /^\s*(add_column|change_column|remove_column)\(?\s*#{NAME.source}\s*,\s*#{NAME.source}(?:\s*,\s*:(\w+))?/
    RENAME = /^\s*(rename_column|rename_table|drop_table)\(?\s*#{NAME.source}(?:\s*,\s*#{NAME.source})?(?:\s*,\s*#{NAME.source})?/

    # Column types from every migration in source (a Source), oldest first.
    # Only the up direction counts: a down method is skipped.
    def self.from_migrations(source)
      columns = new("")
      source.files(MIGRATIONS).sort_by { |path| File.basename(path) }.each { |path| columns.migrate(source.read(path)) }
      columns
    end

    def migrate(text)
      table = nil
      down = nil
      text.each_line do |line|
        indent = line[/\A */].size
        if down
          down = nil if line.match?(/\A {#{down}}end\b/)
          next
        end
        next down = indent if line.match?(/^\s*def (down|self\.down)\b/)

        if (match = TABLE_BLOCK.match(line))
          table = match[2]
        elsif table && line.match?(TIMESTAMPS)
          table_column(table, "timestamps", nil, nil)
        elsif table && (match = TABLE_COLUMN.match(line))
          table_column(table, match[1], match[2], match[3])
        elsif (match = TABLE_CHANGE.match(line))
          change(match[1], match[2], match[3], match[4])
        elsif (match = RENAME.match(line))
          rename(match[1], match[2], match[3], match[4])
        end
      end
    end
    CREATE_TABLE = /^CREATE TABLE (?:public\.)?"?(\w+)"? \($/
    COLUMN = /^\s+"?(\w+)"? (.+)$/
    FAMILIES = {
      "bigint" => "integer",
      "integer" => "integer",
      "smallint" => "integer",
      "double precision" => "number",
      "numeric" => "number",
      "real" => "number",
      "boolean" => "boolean",
      "character varying" => "string",
      "text" => "string",
      "timestamp without time zone" => "datetime",
      "timestamp with time zone" => "datetime",
      "date" => "date",
    }.freeze
    LONGEST_FIRST = FAMILIES.keys.sort_by { |name| -name.length }.freeze

    def initialize(text)
      @tables = Hash.new { |hash, table| hash[table] = {} }
      table = nil
      text.each_line do |line|
        if (match = CREATE_TABLE.match(line))
          table = match[1]
        elsif line.start_with?(")")
          table = nil
        elsif table && (match = COLUMN.match(line))
          # timestamp(6) without time zone is a timestamp without time zone
          declared = match[2].sub(/\A(\w+)\(\d+\)/, '\1')
          type = LONGEST_FIRST.find { |name| declared.start_with?(name) }
          @tables[table][match[1]] = FAMILIES[type] if type
        end
      end
    end

    def table_column(table, method, name, type)
      case method
      when "references", "belongs_to" then @tables[table]["#{name}_id"] = "integer"
      when "column" then set(table, name, type)
      when "remove" then @tables[table].delete(name)
      when "timestamps"
        @tables[table]["created_at"] = "datetime"
        @tables[table]["updated_at"] = "datetime"
      else set(table, name, method) if MIGRATION_FAMILIES.key?(method)
      end
    end

    def change(method, table, name, type)
      (method == "remove_column") ? @tables[table].delete(name) : set(table, name, type)
    end

    def rename(method, first, second, third)
      case method
      when "drop_table" then @tables.delete(first)
      when "rename_table" then @tables[second] = @tables.delete(first) || {}
      when "rename_column"
        type = @tables[first].delete(second)
        @tables[first][third] = type if type
      end
    end

    # An unknown type, such as jsonb, removes what the column was before
    def set(table, name, type)
      family = MIGRATION_FAMILIES[type]
      family ? @tables[table][name] = family : @tables[table].delete(name)
    end

    # The JSON type a family is returned as
    def self.json_type(family)
      JSON_TYPES.fetch(family, family)
    end

    def type_for(model_name, column)
      table = table_for(model_name)
      table && @tables[table][column]
    end

    # The model's table: its plural, its name as written (rubric_criteria), or
    # the one table ending in it, as namespaced models' tables do
    # (moderated_grading_provisional_grades); nil when none exists
    def table_for(model_name)
      plural = table_name(model_name)
      [plural, underscore(model_name)].find { |name| @tables.key?(name) } ||
        @tables.keys.select { |name| name.end_with?("_#{plural}") }.then { |names| (names.size == 1) ? names.first : nil }
    end

    # { table => family } for every table with a column of that name
    def tables_with(column)
      @tables.filter_map { |table, columns| [table, columns[column]] if columns.key?(column) }.to_h
    end

    def table_name(model_name)
      name = underscore(model_name)
      return name.sub(/ion\z/, "ia") if name.end_with?("criterion")
      return name.sub(/y\z/, "ies") if name.match?(/[^aeiou]y\z/)
      return "#{name}es" if name.match?(/(s|x|ch|sh)\z/)

      "#{name}s"
    end

    def underscore(model_name)
      model_name.split("_").last.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
    end
  end
end
