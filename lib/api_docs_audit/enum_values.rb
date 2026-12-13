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
require "ripper"

module ApiDocsAudit
  # The values the code gives each documented enum field, read without Rails
  # (design D2, D3). A documented model is matched to the Canvas model class of
  # the same name and its ancestors. A field's values are declared when the
  # model declares them (a workflow, an inclusion validator, an enum), and mined
  # otherwise: string literals assigned to or compared with the field, and
  # constants named after it.
  class EnumValues
    Values = Struct.new(:values, :source) # rubocop:disable Lint/StructNewOverride
    # Finding kinds that are counted, and never fail a check (design D4)
    NOTE_KINDS = %w[unchecked_enum unsourced_value].freeze

    MODEL_ROOTS = %w[app/models app/models/concerns].freeze
    # Where a constant named after a field is looked for when the scoped files
    # have none
    TREE = %w[app lib].freeze
    TREE_SKIP = %r{\A(app/views|app/coffeescripts|app/stylesheets|lib/api_docs_audit)/}
    SKIP_ANCESTORS = %w[ApplicationRecord ActiveRecord::Base].freeze
    VALUE_CALLS = %w[freeze to_set dup].freeze
    HASHES = %i[hash bare_assoc_hash].freeze
    NON_LITERAL = %i[var_ref vcall call fcall const_path_ref string_embexpr method_add_arg].freeze

    attr_reader :root

    # traces: { action key => trace } already made, so they aren't repeated
    # reached: { model => files } from another instance, so a base checkout
    # reads the same scoped files without tracing again
    def initialize(docs:, index:, traces: {}, reached: {})
      @docs = docs
      @reached = reached.dup
      @index = index
      @root = index.root
      @traces = traces
      @tracer = nil
      @sexps = {}
      @model_files = {}
      @values = {}
      @literals = {}
      @tree_index = nil
    end

    # The documented models with allowed values: { model => { field => values } }
    def documented
      @documented ||= @docs.definitions.keys.sort.each_with_object({}) do |model, found|
        fields = (@docs.model_properties(model) || {}).filter_map do |field, schema|
          values = EnumFields.allowed_values(schema)
          [field, values] if values
        end
        found[model] = fields.to_h unless fields.empty?
      end
    end

    # The model's class file, then its ancestors' and included concerns'; nil
    # when no class has the documented name
    def model_files(model)
      return @model_files[model] if @model_files.key?(model)

      path = class_path(model)
      @model_files[model] = path && ancestry(path, [])
    end

    # { field => Values } for the model's documented enum fields that have any
    def values(model)
      @values[model] ||= begin
        files = model_files(model)
        files ? read_values(model, files) : {}
      end
    end

    def findings(models = documented.keys)
      documented.slice(*models).flat_map do |model, fields|
        next fields.keys.map { |field| finding("unchecked_enum", "note", nil, model, field) } unless model_files(model)

        values(model).flat_map do |field, found|
          (found.values - fields[field]).map do |value|
            finding("undocumented_value", "review", found.source, model, field, documented: fields[field].join("|"), observed: value)
          end
        end
      end
    end

    # Documented values no code and no recorded response holds, for fields
    # that have a source at all. seen: { [model, field] => recorded values }
    def unsourced(seen = {})
      documented.flat_map do |model, fields|
        next [] unless model_files(model)

        fields.flat_map do |field, allowed|
          sourced = (values(model)[field]&.values || []) + seen.fetch([model, field], []).to_a
          next [] if sourced.empty?

          (allowed - sourced).map { |value| finding("unsourced_value", "note", "static", model, field, documented: allowed.join("|"), observed: value) }
        end
      end
    end

    # lib/api/v1 helpers and serializers the actions returning the model reach,
    # and those actions' controllers
    def reached_files(model)
      @reached[model] ||= @docs.actions.flat_map do |action|
        next [] unless action.response&.models&.include?(model)

        reached = trace(action)[:reached].map { |entry| entry.split("#").first }
        [action.file] + reached.select { |path| path.start_with?("lib/api/v1/", "app/serializers/") }
      end.uniq
    end

    # { field => line } for each name the file assigns a value converted with
    # to_f: x.field = y.to_f, x[:field] = y.to_f, field: y.to_f (design D8)
    def float_fields(path)
      found = {}
      CodeIndex.walk(sexp(path)) do |node|
        field, value = float_use(node)
        found[field] ||= line_of(node) if field && to_f?(value)
      end
      found
    end

    # Each line under app and lib naming one of the strings: yields path, line
    def tree_lines(strings, &)
      grep(strings, &)
    end

    private

    def float_use(node)
      case node[0]
      when :assign, :opassign
        target = node[1]
        field = (target.is_a?(Array) && target[0] == :aref_field) ? key_of(target[2]) : field_name(target)
        [field, node.last]
      when :assoc_new then [label(node[1]), node[2]]
      end
    end

    # The literal key of x[:key] or x["key"]
    def key_of(args)
      args = args[1] if args.is_a?(Array) && args[0] == :args_add_block
      first = Array(args).first
      (first.is_a?(Array) && %i[symbol_literal string_literal].include?(first[0])) ? CodeIndex.strings(first).first : nil
    end

    def to_f?(node)
      found = false
      CodeIndex.walk(node) { |item| found ||= item[0] == :call && CodeIndex.name_of(item[3]) == "to_f" }
      found
    end

    def line_of(node)
      CodeIndex.walk(node) { |item| return item[2][0] if item[0].to_s.start_with?("@") && item[2].is_a?(Array) }
      nil
    end

    def finding(kind, apply, evidence, model, field, documented: nil, observed: nil)
      Comparison::Finding.new(nil, kind, apply, evidence, model, field, documented, observed)
    end

    def read_values(model, files)
      declared = declared_values(files)
      documented[model].keys.each_with_object({}) do |field, found|
        if declared[field]&.any?
          found[field] = Values.new(declared[field].uniq.sort, "declared")
        else
          mined = mined_values(model, field, files)
          found[field] = Values.new(mined, "mined") if mined.any?
        end
      end
    end

    # Model resolution (D2)

    def class_path(model)
      names = model.split(/_(?=[A-Z])/)
      path = "app/models/#{underscore(names.join("::"))}.rb"
      exists?(path) ? path : nil
    end

    def ancestry(path, visited)
      return [] if visited.include?(path)

      visited << path
      unit = @index.unit(path)
      parents = unit.includes.filter_map { |name| resolve(name, unit) }
      parents << resolve(unit.superclass, unit) unless SKIP_ANCESTORS.include?(unit.superclass)
      [path] + parents.compact.flat_map { |parent| ancestry(parent, visited) }
    end

    def resolve(name, unit)
      return nil unless name

      spaces = unit.namespaces.flat_map { |space| space.split("::") }
      candidates = spaces.size.downto(0).map { |size| underscore((spaces.first(size) + [name]).join("::")) }
      candidates.uniq.each do |candidate|
        MODEL_ROOTS.each do |search_root|
          path = "#{search_root}/#{candidate}.rb"
          return path if exists?(path)
        end
      end
      nil
    end

    # Declared values (D3 step 1)

    def declared_values(files)
      found = Hash.new { |hash, field| hash[field] = [] }
      files.each do |path|
        CodeIndex.walk(sexp(path)) do |node|
          if node[0] == :method_add_block && call_name(node[1]) == "workflow"
            found["workflow_state"].concat(workflow_states(node[2]))
          elsif node[0] == :command
            case CodeIndex.name_of(node[1])
            when "validates", "validates_inclusion_of" then inclusion(node, files, found)
            when "enum" then enum(node, found)
            end
          end
        end
      end
      found.transform_values { |values| values.select { |value| EnumFields.value?(value) } }
    end

    def workflow_states(block)
      states = []
      CodeIndex.walk(block) do |node|
        next unless node[0] == :command && CodeIndex.name_of(node[1]) == "state"

        first = arguments(node).first
        states.concat(CodeIndex.strings(first)) if first && first[0] == :symbol_literal
      end
      states
    end

    def inclusion(node, files, found)
      args = arguments(node)
      fields = args.select { |arg| arg[0] == :symbol_literal }.flat_map { |arg| CodeIndex.strings(arg) }
      options = options_of(args)
      list = (CodeIndex.name_of(node[1]) == "validates") ? options["inclusion"] : options["in"]
      list = options_of([list])["in"] || list if list && list[0] == :hash
      values = list && values_of(list, files)
      fields.each { |field| found[field].concat(values) } if values
    end

    def enum(node, found)
      args = arguments(node)
      if args.first && args.first[0] == :symbol_literal
        found[CodeIndex.strings(args.first).first].concat(enum_keys(args[1]))
      else
        options_of(args).each { |field, list| found[field].concat(enum_keys(list)) }
      end
    end

    def enum_keys(node)
      return [] unless node

      node = unwrap(node)
      if HASHES.include?(node[0])
        assocs(node).filter_map { |assoc| label(assoc[1]) }
      else
        literal_values(node) || []
      end
    end

    # Mined values (D3 step 2)

    def mined_values(model, field, files)
      scoped = (files + reached_files(model)).uniq
      literals = scoped.flat_map { |path| literals_in(path)[field] || [] }
      literals = tree_index(:literals).fetch(field, []).flat_map { |path| literals_in(path)[field] || [] } if literals.empty?
      constants = scoped.flat_map { |path| field_constants(path, field) }
      constants = tree_constants(field) if constants.empty?
      (literals + constants).select { |value| EnumFields.value?(value) }.uniq.sort
    end

    def trace(action)
      @traces[action.key] ||= (@tracer ||= Tracer.new(@index)).trace_action(action.file, action.name)
    end

    # { field => literal values } assigned to or compared with each name
    def literals_in(path)
      @literals[path] ||= begin
        found = Hash.new { |hash, field| hash[field] = [] }
        CodeIndex.walk(sexp(path)) do |node|
          field, value = literal_use(node)
          found[field].concat(literal_values(value) || []) if field
        end
        found
      end
    end

    def literal_use(node)
      case node[0]
      when :assign, :opassign then [field_name(node[1]), node.last]
      when :assoc_new then [label(node[1]), node[2]]
      when :binary
        return nil unless %i[== !=].include?(node[2])

        literal_values(node[3]) ? [field_name(node[1]), node[3]] : [field_name(node[3]), node[1]]
      end
    end

    def field_constants(path, field)
      @index.unit(path).constants.flat_map do |name, value|
        constant_for?(name, field) ? (literal_values(unwrap(value)) || []) : []
      end
    end

    # A constant whose name ends with the field's words, as whole words:
    # API_ALLOWED_SUBMISSION_TYPES for submission_types, not for submission_type
    def constant_for?(name, field)
      wanted = field.upcase
      name == wanted || name.end_with?("_#{wanted}")
    end

    def tree_constants(field)
      tree_index(:constants).fetch(field, []).flat_map { |path| field_constants(path, field) }
    end

    # { field => files } where the field is given a literal (:literals) or a
    # constant is named after it (:constants). One fixed-string git grep finds
    # the lines naming any field, and only the files they're in are parsed.
    def tree_index(kind)
      @tree_index ||= begin
        fields = documented.values.flat_map(&:keys).uniq.grep(/\A[a-z_][a-z0-9_]*\z/)
        names = fields.map { |field| Regexp.escape(field) }.join("|")
        literal = /\b(#{names})\b\s*(?:[!=]=|\|\|=|=[^=~]|:\s)|[!=]=\s*[a-z_.]*\b(#{names})\b/
        constant = /^\s*([A-Z][A-Z0-9_]*)\s*=[^=~]/
        index = { literals: Hash.new { |hash, key| hash[key] = Set.new }, constants: Hash.new { |hash, key| hash[key] = Set.new } }
        grep(fields + fields.map(&:upcase)) do |path, line|
          line.scan(literal) { |match| index[:literals][match.compact.first] << path }
          name = line[constant, 1]
          fields.each { |field| index[:constants][field] << path if constant_for?(name, field) } if name
        end
        index.transform_values { |found| found.transform_values { |paths| paths.to_a.sort } }
      end
      @tree_index[kind]
    end

    def grep(strings)
      patterns = strings.flat_map { |string| ["-e", string] }
      output, = Open3.capture2("git", "-C", root, "grep", "--no-index", "--exclude-standard", "--threads=8", "-I", "-F", *patterns, "--", *TREE.map { |dir| "#{dir}/*.rb" })
      output.each_line do |line|
        path, text = line.chomp.split(":", 2)
        yield path, text if text && !path.match?(TREE_SKIP)
      end
    end

    # Syntax helpers

    def sexp(path)
      @sexps[path] ||= Ripper.sexp(File.read(File.join(root, path))) || []
    end

    def exists?(path)
      File.file?(File.join(root, path))
    end

    def call_name(node)
      return nil unless node.is_a?(Array)

      (node[0] == :method_add_arg) ? CodeIndex.name_of(node[1]) : CodeIndex.name_of(node)
    end

    # The name a value is read from or written to: field, self.field, x.field
    def field_name(node)
      return nil unless node.is_a?(Array)

      case node[0]
      when :call, :field then node[3].is_a?(Array) ? CodeIndex.name_of(node[3]) : nil
      when :var_field then CodeIndex.name_of(node[1])
      else CodeIndex.name_of(node)
      end
    end

    def arguments(node)
      args = node[2]
      args = args[1] if args.is_a?(Array) && args[0] == :arg_paren
      (args.is_a?(Array) && args[0] == :args_add_block) ? args[1] : []
    end

    def options_of(args)
      args.each_with_object({}) do |arg, found|
        next unless arg.is_a?(Array) && HASHES.include?(arg[0])

        assocs(arg).each do |assoc|
          key = label(assoc[1])
          found[key] = assoc[2] if key
        end
      end
    end

    def assocs(node)
      list = (node[0] == :hash) ? node[1]&.dig(1) : node[1]
      Array(list).select { |item| item.is_a?(Array) && item[0] == :assoc_new }
    end

    def label(node)
      return nil unless node.is_a?(Array)

      case node[0]
      when :@label then node[1].delete_suffix(":")
      when :symbol_literal then CodeIndex.strings(node).first
      end
    end

    def unwrap(node)
      node = node[1] while node.is_a?(Array) && node[0] == :call && VALUE_CALLS.include?(CodeIndex.name_of(node[3]))
      node
    end

    # Strings in a literal string, symbol or array of them; nil otherwise
    def literal_values(node)
      return nil unless node.is_a?(Array) && %i[string_literal symbol_literal array].include?(node[0])

      literal = true
      CodeIndex.walk(node) { |item| literal = false if NON_LITERAL.include?(item[0]) }
      literal ? CodeIndex.strings(node) : nil
    end

    # A literal, or the constant it names: in the model's files, then lib/api/v1
    def values_of(node, files)
      node = unwrap(node)
      literal = literal_values(node)
      return literal if literal

      name = CodeIndex.const_name(node)&.split("::")&.last
      return nil unless name

      value = files.lazy.filter_map { |path| @index.unit(path).constants[name] }.first || @index.constant(name)
      value && literal_values(unwrap(value))
    end

    def underscore(name)
      name.gsub("::", "/").gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
    end
  end
end
