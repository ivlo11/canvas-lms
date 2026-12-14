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

require "yaml"

module ApiDocsAudit
  # The findings that stay as they are (design D6). An entry matches a finding
  # when every key it gives, other than its reason, equals the finding's value.
  # needs_description entries list fields still without a description; they
  # never match a finding. An undocumented_value entry names the value it
  # lists, so it can't mute other values of the field.
  class Exceptions
    PATH = File.expand_path("exceptions.yml", __dir__)
    # not_returned: a value the code holds that the API filters out or renames
    REASONS = %w[internal unverifiable notation not_returned needs_description].freeze
    TODO_REASONS = %w[needs_description].freeze
    # The keys a response finding and a not_returned entry share
    VALUE_KEYS = %w[model field observed].freeze

    class Error < StandardError; end

    attr_reader :entries

    def self.load(path = PATH)
      new(YAML.safe_load_file(path) || [], path)
    end

    def initialize(entries, path = nil)
      @entries = entries
      name = path || "exceptions"
      invalid = entries.reject { |entry| entry.is_a?(Hash) && REASONS.include?(entry["reason"]) }
      raise Error, "#{name}: entries need a reason (#{REASONS.join(", ")}): #{invalid.map(&:to_json).join(", ")}" unless invalid.empty?

      unvalued = entries.select { |entry| entry["kind"] == "undocumented_value" && entry["observed"].to_s.empty? }
      raise Error, "#{name}: undocumented_value entries need an observed value: #{unvalued.map(&:to_json).join(", ")}" unless unvalued.empty?
    end

    # A recorded response holding a value overrules a not_returned entry for
    # it, so such a finding is never listed (tighten-enum-value-exceptions D4)
    def listed?(finding)
      finding = stringify(finding)
      return false if contradicting_entry(finding)

      finding_entries.any? { |entry| matches?(entry, finding) }
    end

    # One contradicted_exception finding per contradicted entry
    def self.contradiction_findings(pairs)
      pairs.uniq(&:first).map do |entry, finding|
        Comparison::Finding.new(
          kind: "contradicted_exception",
          apply: "review",
          evidence: "response",
          model: entry["model"],
          field: entry["field"],
          observed: entry["observed"],
          roles: finding.to_h[:roles]
        )
      end
    end

    def unlisted(findings)
      findings.reject { |finding| listed?(finding) }
    end

    # [entry, finding] for each not_returned entry a recorded response holds
    def contradicted(findings)
      findings.filter_map do |finding|
        entry = contradicting_entry(stringify(finding))
        entry && [entry, finding]
      end
    end

    # Entries that no longer match any finding, so the file can shrink
    def stale(findings)
      findings = findings.map { |finding| stringify(finding) }
      finding_entries.reject { |entry| findings.any? { |finding| matches?(entry, finding) } }
    end

    private

    def finding_entries
      @finding_entries ||= entries.reject { |entry| TODO_REASONS.include?(entry["reason"]) }
    end

    def contradicting_entry(finding)
      return nil unless finding["kind"] == "undocumented_value" && finding["evidence"] == "response"

      finding_entries.find do |entry|
        entry["reason"] == "not_returned" && entry["kind"] == "undocumented_value" &&
          VALUE_KEYS.all? { |key| entry[key] == finding[key] }
      end
    end

    def matches?(entry, finding)
      entry.all? { |key, value| key == "reason" || finding[key] == value }
    end

    def stringify(finding)
      finding.to_h.transform_keys(&:to_s)
    end
  end
end
