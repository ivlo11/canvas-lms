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
  # The response fields an action documents with allowed values, keyed by the
  # recorder's key paths ("[].grading_type"). Only these fields may have their
  # values recorded, and only values that look like an enum value (design D1).
  class EnumFields
    # A short lowercase word: a value from the code, never user data or a token
    VALUE = /\A[a-z][a-z0-9_]{0,63}\z/
    MAX_DEPTH = 8

    # A schema's allowed values, from "allowableValues": { "values": [...] } or
    # "enum": [...], or nil when it lists none
    def self.allowed_values(schema)
      return nil unless schema.is_a?(Hash)

      values = schema.dig("allowableValues", "values") if schema["allowableValues"].is_a?(Hash)
      values ||= schema["enum"]
      values.is_a?(Array) ? values.map(&:to_s) : nil
    end

    def self.value?(value)
      value.is_a?(String) && VALUE.match?(value)
    end

    def initialize(docs)
      @docs = docs
      @actions = docs.actions.to_h { |action| [action.key, action] } # rubocop:disable Rails/IndexBy -- runs without Rails
      @paths = {}
    end

    # { key path => allowed values } for one action, empty when it has none
    def for_action(key)
      @paths.fetch(key) do
        action = @actions[key]
        schema = action&.response&.schema
        @paths[key] = schema ? collect(schema, "", {}, Set.new, 0) : {}
      end
    end

    private

    def collect(schema, path, found, models, depth)
      return found if depth > MAX_DEPTH || !schema.is_a?(Hash)

      if (ref = schema["$ref"])
        name = @docs.canonical(ref)
        return found if models.include?(name)

        properties = @docs.model_properties(ref)
        return found unless properties

        return collect({ "type" => "object", "properties" => properties }, path, found, models + [name], depth)
      end

      values = self.class.allowed_values(schema)
      found[path] = values if values && !path.empty?

      collect(schema["items"], "#{path}[]", found, models, depth + 1) if schema["items"]
      if schema["properties"].is_a?(Hash)
        schema["properties"].each do |name, child|
          collect(child, path.empty? ? name : "#{path}.#{name}", found, models, depth + 1)
        end
      end
      found
    end
  end
end
