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

require "open3"
require "tmpdir"

module ApiDocsAudit
  # Checks documentation against traced code for the actions a change can
  # affect, without a database or recorded responses (design D7). An action is
  # affected when its controller changed, or its trace reaches a changed helper
  # or serializer. Only findings the change introduces count, compared with the
  # same trace at the base ref, and the exceptions file still applies. Enum
  # values the code gives a documented field, number types and timestamp
  # columns are checked the same way.
  class Lint
    # Files a response shape can come from, and that the base checkout needs
    TRACED_PATHS = %w[lib app/controllers app/models/concerns app/serializers].freeze
    # Finding kinds a trace can show without a recorded response
    TRACE_KINDS = %w[container_conflict missing_returns_no_model new_field].freeze
    IDENTITY = %i[kind action model field observed].freeze
    # Files a declared or mined enum value can come from
    VALUE_PATHS = %w[app lib].freeze
    VALUE_TREE = %w[:(glob)app/**/*.rb :(glob)lib/**/*.rb].freeze
    VALUE_KINDS = %w[undocumented_value].freeze
    # Files a number type or a model definition can come from
    NUMBER_PATHS = %w[app lib db/migrate].freeze

    attr_reader :root, :base, :checked, :value_models

    # columns: ColumnTypes from a schema dump, for both refs; nil reads each
    # ref's db/migrate instead
    def initialize(root:, base: "HEAD", exceptions: Exceptions.load, columns: nil)
      @root = root
      @base = base
      @exceptions = exceptions
      @columns = columns
      @checked = []
      @value_models = []
    end

    def changed_files
      @changed_files ||= (git("diff", "--name-only", base, "--") + git("ls-files", "--others", "--exclude-standard")).uniq.sort
    end

    def run
      trace_findings + value_findings + number_findings + timestamp_findings
    end

    private

    def trace_findings
      relevant = changed_files.select { |path| TRACED_PATHS.any? { |prefix| path.start_with?("#{prefix}/") } || path.start_with?("lib/schemas/docs/") }
      return [] if relevant.empty?

      head_traces = traces(head_docs, Tracer.new(head_index))
      @head_traces = head_traces
      @checked = affected(head_docs, head_traces, relevant)
      return [] if @checked.empty?

      with_base_tree(TRACED_PATHS) do |base_root|
        base_tracer = Tracer.new(CodeIndex.new(root: base_root))
        base_findings = findings(base_docs, traces(base_docs, base_tracer, @checked))
        introduced = findings(head_docs, head_traces.slice(*@checked)).reject do |finding|
          base_findings.any? { |old| identity(old) == identity(finding) || renamed?(old, finding) }
        end
        @exceptions.unlisted(introduced)
      end
    end

    # Enum values the code gives a documented field that its allowableValues
    # leave out (design D3, D4). Any Ruby change under app or lib can hold one,
    # so the base ref is read only when the head has unlisted findings.
    def value_findings
      return [] unless changed_files.any? { |path| path.end_with?(".rb") && VALUE_PATHS.any? { |prefix| path.start_with?("#{prefix}/") } }

      head = head_values
      found = @exceptions.unlisted(head.findings.select { |finding| VALUE_KINDS.include?(finding.kind) })
      @value_models = head.documented.keys.select { |model| head.model_files(model) }
      return [] if found.empty?

      models = found.map(&:model).uniq
      reached = models.to_h { |model| [model, head.reached_files(model)] } # rubocop:disable Rails/IndexWith -- runs without Rails
      with_base_tree(VALUE_TREE) do |base_root|
        base = EnumValues.new(docs: base_docs, index: CodeIndex.new(root: base_root), reached:)
        old = base.findings(models)
        found.reject { |finding| old.any? { |item| identity(item) == identity(finding) } }
      end
    end

    # Integer fields whose column or code makes them floats, and model names
    # defined twice (design D8, D9), that the change introduces
    def number_findings
      return [] unless changed_files.any? { |path| path.end_with?(".rb") && NUMBER_PATHS.any? { |prefix| path.start_with?("#{prefix}/") } }

      head = NumberTypes.new(docs: head_docs, values: head_values, columns: @columns || head_columns)
      found = @exceptions.unlisted(head.findings + head.duplicates)
      return [] if found.empty?

      with_base_tree(VALUE_TREE) do |base_root|
        values = EnumValues.new(docs: base_docs, index: CodeIndex.new(root: base_root))
        columns = @columns || ColumnTypes.from_migrations(Source.new(root:, ref: base))
        base = NumberTypes.new(docs: base_docs, values:, columns:)
        old = base.findings(found.map(&:model).uniq) + base.duplicates
        found.reject { |finding| old.any? { |item| identity(item) == identity(finding) } }
      end
    end

    # Timestamp columns documented as plain strings that the change introduces
    # (design D6 of type-timestamps-and-nested-objects)
    def timestamp_findings
      return [] unless changed_files.any? { |path| path.end_with?(".rb") && NUMBER_PATHS.any? { |prefix| path.start_with?("#{prefix}/") } }

      found = @exceptions.unlisted(TimestampTypes.new(docs: head_docs, columns: @columns || head_columns).findings)
      return [] if found.empty?

      columns = @columns || ColumnTypes.from_migrations(Source.new(root:, ref: base))
      old = TimestampTypes.new(docs: base_docs, columns:).findings(found.map(&:model).uniq)
      found.reject { |finding| old.any? { |item| identity(item) == identity(finding) } }
    end

    def head_columns
      @head_columns ||= ColumnTypes.from_migrations(Source.new(root:))
    end

    def head_values
      @head_values ||= EnumValues.new(docs: head_docs, index: head_index, traces: @head_traces || {})
    end

    def head_docs
      @head_docs ||= DocsParser.new(Source.new(root:)).parse
    end

    def base_docs
      @base_docs ||= DocsParser.new(Source.new(root:, ref: base)).parse
    end

    def head_index
      @head_index ||= CodeIndex.new(root:)
    end

    def traces(docs, tracer, only = nil)
      docs.actions.each_with_object({}) do |action, found|
        next if only && !only.include?(action.key)

        found[action.key] = tracer.trace_action(action.file, action.name)
      end
    end

    def affected(docs, traces, relevant)
      docs.actions.filter_map do |action|
        reached = traces[action.key][:reached].map { |entry| entry.split("#").first }
        action.key if relevant.include?(action.file) || reached.intersect?(relevant) || docs_changed?(action, docs, relevant)
      end
    end

    # A change to a model's definition affects the actions returning it
    def docs_changed?(action, docs, relevant)
      action.response.models.any? do |model|
        docs.definitions.fetch(model, []).any? { |definition| relevant.include?(definition.file) }
      end
    end

    def findings(docs, traces)
      Comparison.new(docs:, evidence: Evidence.new([]), traces:).run.findings.select do |finding|
        TRACE_KINDS.include?(finding.kind) && traces.key?(finding.action)
      end
    end

    # The same finding under a model name the base doesn't define, as after a
    # duplicate model is renamed (design D9)
    def renamed?(old, finding)
      return false if finding.model.nil? || base_docs.model?(finding.model)

      old.to_h.except(:model).slice(*IDENTITY) == finding.to_h.except(:model).slice(*IDENTITY)
    end

    def identity(finding)
      finding.to_h.values_at(*IDENTITY)
    end

    def with_base_tree(paths)
      Dir.mktmpdir("api_docs_lint") do |directory|
        paths = paths.select { |path| path.start_with?(":(") || system("git", "-C", root, "cat-file", "-e", "#{base}:#{path}", err: File::NULL) }
        archive, status = Open3.capture2("git", "-C", root, "archive", base, "--", *paths, binmode: true)
        raise "git archive #{base} failed" unless status.success?

        _, status = Open3.capture2("tar", "-x", "-C", directory, stdin_data: archive, binmode: true)
        raise "tar failed" unless status.success?

        yield directory
      end
    end

    def git(*args)
      output, status = Open3.capture2("git", "-C", root, *args)
      raise "git #{args.first} failed" unless status.success?

      output.split("\n")
    end
  end
end
