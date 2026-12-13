# frozen_string_literal: true

#
# Copyright (C) 2025 - present Instructure, Inc.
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

# Canvas → SwaggerYard adapter for SwaggerYard 1.1.1
# - Registers Canvas-style YARD tags (@API, @argument, @returns, @model)
# - Patches SwaggerYard::Operation to handle Canvas tags
#
# This adapter allows SwaggerYard to parse Canvas's existing YARD documentation
# and generate OpenAPI 3.0 specifications from it.
require "ripper"
require "securerandom"

module SwaggerYard
  module CanvasAdapter
    # Storage for examples to be added during OpenAPI post-processing
    @canvas_examples = {}

    # Storage for model schemas collected from @model tags
    @canvas_schemas = {}

    # Storage for tracking which operations return which models
    # Format: { operation_id => { response_status => model_name } }
    @operation_models = {}

    # Storage for tracking unique operation ids
    @operation_ids = []

    # Storage for operations typed from a { "<key>": [<Model>] } example response
    @wrapped_list_operations = []

    # Storage for [operation id, model name] of @returns models that resolve to
    # no collected schema
    @unresolved_returns = []

    # Matches Canvas example responses of the form { "<key>": [<Model>] }
    WRAPPED_LIST_EXAMPLE = /\A\{\s*"?([a-z][a-z0-9_]*)"?\s*:\s*\[\s*([A-Z][A-Za-z0-9_:]*)\s*\]\s*\}\z/

    # One <key>: <value> entry of an inline object @returns; the key may be quoted
    INLINE_OBJECT_ENTRY = /\A(?:"([a-z][a-z0-9_]*)"|([a-z][a-z0-9_]*))\s*:\s*(.+)\z/m

    # A model or primitive type name in an inline object @returns
    INLINE_OBJECT_NAME = /[A-Za-z][A-Za-z0-9_]*(?:::[A-Za-z][A-Za-z0-9_]*)*/

    # object is an untyped mapping, for entries whose keys vary (e.g. audit
    # links and linked)
    INLINE_OBJECT_PRIMITIVES = %w[integer string boolean number object].freeze

    # A model reference in a @returns type: an identifier with optional ::
    # segments. Prose ("the input arguments") and status lines don't match
    RETURNS_MODEL_REFERENCE = /\A[A-Z][A-Za-z0-9_]*(::[A-Z][A-Za-z0-9_]*)*\z/

    # @returns type names that are primitives, not models
    RETURNS_PRIMITIVES = %w[string integer int float number numeric boolean bool array object hash].freeze

    class << self
      attr_accessor :canvas_examples, :canvas_schemas, :operation_models, :wrapped_list_operations, :unresolved_returns

      # Single source of truth for controller patterns to scan
      # Used by both SwaggerYard config and model schema collection
      def controller_patterns(root_path)
        [
          File.join(root_path, "app/controllers/**/*_controller.rb"),
          File.join(root_path, "gems/plugins/*/app/controllers/**/*_controller.rb")
        ]
      end
    end

    TAGS = {
      API: { name: "Canvas API summary", handler: :API },
      argument: { name: "Canvas argument", handler: :argument },
      returns: { name: "Canvas returns", handler: :returns },
      model: { name: "Canvas model", handler: :model },
      example_request: { name: "Example request", handler: :example_request },
      example_response: { name: "Example response", handler: :example_response },
    }.freeze

    # Original list of contexts
    # CONTEXT = %w[courses groups accounts users]

    # While reviewing duplicate operation IDs these additional contexts were in the output
    CONTEXT = %w[courses groups accounts users sections assessment_questions assignments quizzes quiz_statistics group_categories].freeze

    # Not all APIs start with context, update to optionally match below prefix
    #  * /api/v1/
    #  * /api/sis/
    #
    CONTEXT_REGEX =   %r{\A(/api/(v\d|sis))?/(#{Regexp.union(CONTEXT).source})/\{[^\}]+\}/.*}im
    LOOKUP_BY_REGEX = %r{\A(/api/(v\d|sis))?/(#{Regexp.union(CONTEXT).source})/\{[^\}]+\}/.*/\{([^\}]+)\}(/[^/]+){0,2}\z}im
    SPECIAL_PATH_VARIABLES = %w[full_path self latest all_quizzes].freeze

    # Public: call once before building the spec
    PAGINATION_CALL = /Api\.paginate|Api::paginate|Api\.jsonapi_paginate|\.paginate\(/
    API_HELPER_GLOB = "lib/api/v1/**/*.rb"

    # Records each method definition with the lines it spans
    class MethodDefinitionFinder < Ripper::SexpBuilder
      def definitions
        @definitions ||= []
      end

      def on_def(name, params, body)
        definitions << [name[1], name[2][0], lineno]
        super
      end
    end

    # Names of calls with no receiver in a piece of Ruby source. Source that
    # doesn't parse has none.
    def self.receiverless_calls(source)
      calls = []
      walk = lambda do |node|
        next unless node.is_a?(Array)

        calls << node[1][1] if %i[vcall fcall command].include?(node[0]) && node[1].is_a?(Array) && node[1][0] == :@ident
        node.each(&walk)
      end
      walk.call(Ripper.sexp(source))
      calls.uniq
    end

    # Whether a lib/api/v1 helper paginates, by itself or through other helpers.
    # The walk stays in lib/api/v1, so it can't come back through a controller.
    def self.api_helper_paginates?(name, visited = Set.new)
      source = api_helper_sources[name]
      return false unless source && visited.add?("api:#{name}")
      return true if source.match?(PAGINATION_CALL)

      receiverless_calls(source).any? { |call| api_helper_paginates?(call, visited) }
    end

    # Source of the methods in lib/api/v1, by name. A name defined more than once
    # can't be resolved statically, so it's left out.
    def self.api_helper_sources
      @api_helper_sources ||= begin
        found = Hash.new { |hash, name| hash[name] = [] }
        Rails.root.glob(API_HELPER_GLOB).each do |path|
          lines = File.readlines(path)
          finder = MethodDefinitionFinder.new(lines.join)
          finder.parse
          finder.definitions.each { |name, first, last| found[name] << lines[(first - 1)...last].join }
        end
        found.select { |_, sources| sources.one? }.transform_values(&:first)
      end
    end

    def self.install!
      define_canvas_tags
      load_canvas_routes!
      patch_api_group!
      patch_operation!
      patch_extended_attributes!
      collect_model_schemas!
    end

    # A class defined inside another class, such as a controller's error class or
    # Struct constant. Controllers are only ever namespaced by modules, so these are
    # helpers that must not take over the controller's API group.
    def self.nested_class?(yard_object)
      yard_object.type == :class && yard_object.namespace.respond_to?(:type) && yard_object.namespace.type == :class
    end

    # Load Canvas routes to map controller#action to actual route paths
    # Uses TokenScopes.api_routes_for_openapi_docs to extract routes
    def self.load_canvas_routes!
      @canvas_routes = {}
      @canvas_examples = {} # Reset examples storage
      @canvas_schemas = {} # Reset schemas storage
      @operation_models = {} # Reset operation model tracking
      @operation_ids = [] # Reset operation ids tracking
      @wrapped_list_operations = [] # Reset wrapped list operation tracking
      @unresolved_returns = [] # Reset unresolved @returns model tracking
      load_routes_from_api_route_set!
    end

    # Load routes directly from TokenScopes (requires DB)
    def self.load_routes_from_api_route_set!
      # rubocop:disable Rails/Output
      puts "📍 Loading routes from TokenScopes API..."

      # This requires database access
      routes_by_action = TokenScopes.api_routes_for_openapi_docs

      process_routes_by_action(routes_by_action)
      log_routes_summary("TokenScopes")
      # rubocop:enable Rails/Output
    end

    def self.process_routes_by_action(routes_by_action)
      routes_by_action.each do |action_name, routes|
        routes.each do |route|
          process_single_route(action_name, route)
        end
      end
    end

    def self.process_single_route(action_name, route)
      # Convert Rails param syntax (:id) to OpenAPI syntax ({id})
      path = route[:path].gsub(/:(\w+)/, '{\1}')
      methods = extract_http_methods(route[:method])

      methods.each do |method|
        add_route_entry(action_name, path, method)
      end
    end

    def self.extract_http_methods(verb)
      methods = verb.to_s.split("|").map(&:strip).reject(&:empty?)
      methods.empty? ? ["GET"] : methods
    end

    def self.add_route_entry(action_name, path, method)
      @canvas_routes[action_name] ||= []

      context = detect_context_from_path(path)
      lookup_by = detect_lookup_by_from_path(path)

      name = resolve_unique_name(action_name, path, method, context, lookup_by)

      route_entry = {
        method: method.upcase,
        path:,
        context:,
        name:,
      }

      return if route_exists?(@canvas_routes[action_name], path, method)

      @canvas_routes[action_name] << route_entry
    end

    def self.route_exists?(routes, path, method)
      routes.any? { |r| r[:path] == path && r[:method] == method.upcase }
    end

    def self.log_routes_summary(source = "TokenScopes")
      # rubocop:disable Rails/Output
      total_routes = @canvas_routes.values.sum(&:size)
      puts "   Loaded #{total_routes} API routes from #{source} (#{@canvas_routes.size} controller#action pairs)"
      # rubocop:enable Rails/Output
    end

    def self.canvas_routes
      @canvas_routes ||= {}
    end

    # Collect all @model definitions from controller files
    def self.collect_model_schemas!
      # rubocop:disable Rails/Output
      puts "📦 Collecting @model schemas from controllers..."

      # Scan both main controllers and plugin controllers
      root_path = (defined?(Rails) && Rails.respond_to?(:root)) ? Rails.root : Dir.pwd
      controller_files = controller_patterns(root_path).flat_map { |pattern| Dir.glob(pattern) }

      controller_files.each do |file_path|
        # Parse the file with YARD
        YARD::Registry.clear
        YARD.parse(file_path, [], YARD::Logger::ERROR)

        # Look through all documented objects
        # rubocop:disable Rails/FindEach
        YARD::Registry.all.each do |yard_object|
          # Process @model tags
          yard_object.docstring.tags(:model).each do |model_tag|
            extract_and_store_model_schema(model_tag)
          end
        end
        # rubocop:enable Rails/FindEach
      rescue
        # Silently skip files that can't be parsed
        next
      end

      puts "   Collected #{@canvas_schemas.size} model schemas from controllers"

      # Also load schemas from lib/schemas/docs/**/*.rb
      collect_schemas_from_lib(root_path)

      puts "   Total schemas: #{@canvas_schemas.size}"
      # rubocop:enable Rails/Output
    end

    # Load schemas from lib/schemas/docs/**/*.rb
    def self.collect_schemas_from_lib(root_path)
      # rubocop:disable Rails/Output
      puts "📦 Loading schemas from lib/schemas/docs/..."

      # First, ensure base schema is loaded
      base_schema_path = File.join(root_path, "lib/schemas/base.rb")
      require base_schema_path if File.exist?(base_schema_path)

      schema_files = Dir.glob(File.join(root_path, "lib/schemas/docs/**/*.rb"))
      loaded_count = 0

      schema_files.each do |file_path|
        schema_loaded = load_schema_from_file(file_path)
        loaded_count += 1 if schema_loaded
      rescue
        # Skip files that can't be loaded
        # Uncomment for debugging: puts "   Warning: Could not load schema from #{file_path}: #{e.message}"
      end

      puts "   Loaded #{loaded_count} schemas from lib/schemas/docs/"
      # rubocop:enable Rails/Output
    end

    def self.load_schema_from_file(file_path)
      # Infer class name from file path
      # e.g., lib/schemas/docs/user.rb -> User
      relative_path = file_path.split("lib/schemas/docs/").last
      class_name = relative_path.gsub("/", "::").gsub(".rb", "").split("::").map(&:camelize).join("::")

      # Require the file - we're in a rake task context so this is safe
      require file_path

      # Get the full class name with module
      full_class_name = "Schemas::Docs::#{class_name}"
      schema_class = Object.const_get(full_class_name)

      if schema_class.respond_to?(:schema)
        schema = schema_class.schema

        # Convert symbol keys to strings for JSON processing
        schema_hash = deep_stringify_keys(schema)

        # Extract schema name
        schema_name = schema_hash["id"] || class_name

        # Convert to OpenAPI format
        openapi_schema = convert_canvas_schema_to_openapi(schema_hash)

        # Store it
        @canvas_schemas[sanitize_schema_name(schema_name)] = openapi_schema

        return true
      end

      false
    rescue => e
      # Skip files with errors - might be missing dependencies
      # rubocop:disable Rails/Output
      puts "   Warning: Could not load #{file_path}: #{e.class} - #{e.message}"
      # rubocop:enable Rails/Output
      false
    end

    def self.deep_stringify_keys(obj)
      case obj
      when Hash
        obj.each_with_object({}) do |(key, value), result|
          result[key.to_s] = deep_stringify_keys(value)
        end
      when Array
        obj.map { |item| deep_stringify_keys(item) }
      else
        obj
      end
    end

    # Extract schema from @model tag and store it
    def self.extract_and_store_model_schema(model_tag)
      model_name = model_tag.name
      schema_text = model_tag.text.to_s.strip

      return if model_name.blank? || schema_text.blank?

      parse_and_store_schema(model_name, schema_text)
    end

    def self.parse_and_store_schema(model_name, schema_text)
      cleaned_text = clean_schema_text(schema_text)
      schema_json = JSON.parse(cleaned_text)

      openapi_schema = convert_canvas_schema_to_openapi(schema_json)
      sanitized_name = sanitize_schema_name(model_name)

      @canvas_schemas[sanitized_name] = openapi_schema
    rescue JSON::ParserError
      # If parsing fails, skip this model
      # puts "   Warning: Could not parse schema for model #{model_name}: #{e.message}"
    end

    def self.clean_schema_text(schema_text)
      cleaned = schema_text.gsub(/^#\s*/, "")
      cleaned.gsub("::", "_")
    end

    # Sanitize schema names to be OpenAPI compliant
    # Component names can only contain: A-Z a-z 0-9 - . _
    def self.sanitize_schema_name(name)
      # Replace :: with _ (namespace separator)
      name.to_s.gsub("::", "_")
    end

    # Returns the collected schema name for a documented model name (namespaced
    # or not), or nil when no such schema was collected. A lib/schemas/docs
    # class (@returns Schemas::Docs::User) is stored under its own name, as
    # Canvas's doc tooling strips the prefix too.
    def self.resolve_schema_name(name)
      schema_name = sanitize_schema_name(name.to_s.delete_prefix("Schemas::Docs::"))
      schema_name if @canvas_schemas.key?(schema_name)
    end

    # The model names in a @returns type ("Model", "[Model]", "Array<Model>",
    # "A | B") that resolve to no collected schema. Primitives and anything
    # that isn't a model reference are skipped
    def self.unresolved_return_models(type_text)
      inner = type_text.to_s.strip
      inner = $1 if inner =~ /\A\[(.+)\]\z/ || inner =~ /\AArray<(.+)>\z/i
      inner.split("|").map(&:strip).select do |name|
        name.match?(RETURNS_MODEL_REFERENCE) &&
          !RETURNS_PRIMITIVES.include?(name.downcase) &&
          resolve_schema_name(name).nil?
      end
    end

    # Records and prints a warning for each unresolved model in a @returns type
    def self.warn_unresolved_returns(operation_id, type_text)
      unresolved_return_models(type_text).each do |name|
        @unresolved_returns << [operation_id, name]
        # rubocop:disable Rails/Output
        puts "[warn]: unresolved @returns model #{name} for #{operation_id}"
        # rubocop:enable Rails/Output
      end
    end

    # Parses an example response of the form { "<key>": [<Model>] } whose model
    # is a collected schema. Returns [key, schema name] or nil.
    def self.wrapped_list_example(text)
      match = WRAPPED_LIST_EXAMPLE.match(text.to_s.strip)
      return nil unless match

      key, model = match.captures
      schema_name = [model, sanitize_schema_name(model)].find { |name| @canvas_schemas.key?(name) }
      schema_name && [key, schema_name]
    end

    # Parses an inline object @returns, { <key>: <value>, ... } [prose], into wrapper
    # schema properties. Values may be [Model], Model, a primitive type name (quoted
    # or not, any case) or a primitive literal. Returns nil unless every entry is
    # typeable, so a partially understood object stays a plain mapping.
    def self.inline_object_properties(text)
      inner, prose = split_inline_object(text.to_s.strip)
      return nil if inner.nil? || prose.start_with?("|")

      entries = split_top_level(inner)
      return nil if entries.empty?

      entries.each_with_object({}) do |entry, properties|
        match = INLINE_OBJECT_ENTRY.match(entry.strip)
        return nil unless match

        key = match[1] || match[2]
        schema = inline_object_value_schema(match[3].strip)
        return nil if schema.nil? || properties.key?(key)

        properties[key] = schema
      end
    end

    # Splits "{ ... } prose" into the text between the braces and the prose after
    # them, or returns nil when the text is not a single balanced brace literal
    def self.split_inline_object(text)
      return nil unless text.start_with?("{")

      depth = 0
      quoted = false
      text.each_char.with_index do |char, index|
        quoted = !quoted if char == '"'
        next if quoted

        depth += 1 if "{[".include?(char)
        depth -= 1 if "}]".include?(char)
        return [text[1...index], text[(index + 1)..].strip] if depth.zero?
      end
      nil
    end

    # Splits on commas outside quotes, brackets and braces
    def self.split_top_level(text)
      entries = [+""]
      depth = 0
      quoted = false
      text.each_char do |char|
        quoted = !quoted if char == '"'
        unless quoted
          depth += 1 if "{[".include?(char)
          depth -= 1 if "}]".include?(char)
          if char == "," && depth.zero?
            entries << +""
            next
          end
        end
        entries.last << char
      end
      entries.reject { |entry| entry.strip.empty? }
    end

    def self.inline_object_value_schema(value)
      case value
      when /\A\[\s*(#{INLINE_OBJECT_NAME})\s*\]\z/o
        schema_name = resolve_schema_name($1)
        schema_name && { "type" => "array", "items" => { "$ref" => "#/components/schemas/#{schema_name}" } }
      when "true", "false"
        { "type" => "boolean" }
      when /\A\d+\z/
        { "type" => "integer" }
      when /\A"([^"]*)"\z/
        { "type" => INLINE_OBJECT_PRIMITIVES.include?($1.downcase) ? $1.downcase : "string" }
      when /\A#{INLINE_OBJECT_NAME}\z/o
        return { "type" => value.downcase } if INLINE_OBJECT_PRIMITIVES.include?(value.downcase)

        schema_name = resolve_schema_name(value)
        schema_name && { "$ref" => "#/components/schemas/#{schema_name}" }
      end
    end

    # The wrapper schema name for an operation: its controller resource and Rails
    # action, so route aliases share it and other operations never change it
    def self.wrapper_schema_name(resource, action)
      "#{resource}#{action.to_s.camelize}Response"
    end

    # Registers a wrapper schema with the given properties, none of them required.
    # source is :returns (an inline object @returns) or :example_response (a
    # { "<key>": [<Model>] } example). Reuses an identical schema; never overwrites
    # a different one. Returns the wrapper name, or nil when the name is taken.
    def self.register_wrapper_schema(wrapper_name, properties, source)
      description = if source == :example_response
                      "Paginated `#{properties.keys.first}` list response (from the Canvas example response)."
                    else
                      "Object response with #{properties.keys.map { |key| "`#{key}`" }.join(", ")} (from the Canvas `@returns`)."
                    end
      wrapper = { "type" => "object", "description" => description, "properties" => properties }

      existing = @canvas_schemas[wrapper_name]
      return wrapper_name if existing == wrapper

      if existing
        puts "   Warning: #{wrapper_name} already exists and differs; not inferring it" # rubocop:disable Rails/Output
        return nil
      end

      @canvas_schemas[wrapper_name] = wrapper
      wrapper_name
    end

    # Clean up schema type conflicts (e.g., object with items field)
    def self.clean_schema_type_conflicts(schema)
      return unless schema.is_a?(Hash)

      # If this has both type and items, and type is not array, remove items
      if schema["type"] && schema["items"] && schema["type"] != "array"
        schema.delete("items")
      end

      # Recursively clean properties
      schema["properties"]&.each_value do |prop|
        clean_schema_type_conflicts(prop) if prop.is_a?(Hash)
      end

      # Recursively clean items
      if schema["items"]
        clean_schema_type_conflicts(schema["items"]) if schema["items"].is_a?(Hash)
      end

      # Clean allOf, anyOf, oneOf
      %w[allOf anyOf oneOf].each do |key|
        next unless schema[key].is_a?(Array)

        schema[key].each do |sub_schema|
          clean_schema_type_conflicts(sub_schema) if sub_schema.is_a?(Hash)
        end
      end
    end

    # Recursively fix all $ref values in a schema to ensure they have proper JSON pointer format
    def self.fix_refs_recursive(obj)
      case obj
      when Hash
        obj.transform_values do |value|
          # If this is a $ref key, ensure it has the proper prefix
          if obj.key?("$ref") && obj["$ref"].is_a?(String)
            ref_value = obj["$ref"]
            # Only fix if it doesn't already have the prefix
            unless ref_value.start_with?("#/components/schemas/")
              sanitized_name = sanitize_schema_name(ref_value)
              return { "$ref" => "#/components/schemas/#{sanitized_name}" }
            end
          end
          # Recursively process nested structures
          fix_refs_recursive(value)
        end
      when Array
        obj.map { |item| fix_refs_recursive(item) }
      else
        obj
      end
    end

    # Convert Canvas JSON schema format to OpenAPI 3.0 format
    def self.convert_canvas_schema_to_openapi(canvas_schema)
      openapi_schema = {
        "type" => "object"
      }

      # Copy properties
      if canvas_schema["properties"]
        openapi_schema["properties"] = convert_properties(canvas_schema["properties"])
      end

      # Copy required fields - ensure it's an array
      if canvas_schema["required"]
        required = canvas_schema["required"]
        openapi_schema["required"] = required.is_a?(String) ? [required] : required
      end

      # Copy description
      openapi_schema["description"] = canvas_schema["description"] if canvas_schema["description"]

      # Fix type/items conflicts (objects shouldn't have items)
      clean_schema_type_conflicts(openapi_schema)

      # Fix any malformed $ref values recursively
      fix_refs_recursive(openapi_schema)
    end

    # Convert properties from Canvas format to OpenAPI format
    def self.convert_properties(properties)
      properties.transform_values do |prop_def|
        convert_single_property(prop_def)
      end
    end

    def self.convert_single_property(prop_def)
      if prop_def["$ref"]
        ref = { "$ref" => "#/components/schemas/#{sanitize_schema_name(prop_def["$ref"])}" }
        # "string|Model": Canvas sends either the model or a plain string
        return { "oneOf" => [{ "type" => "string" }, ref] } if prop_def["type"].to_s.split("|").map(&:strip).include?("string")

        return ref
      end

      union = union_schema(prop_def)
      if union
        copy_basic_property_fields(union, prop_def)
        return union
      end

      converted_prop = {}
      convert_property_type(converted_prop, prop_def)
      copy_basic_property_fields(converted_prop, prop_def)

      # Handle enums and items carefully for arrays
      if converted_prop["type"] == "array"
        # For arrays, handle items first, then apply enum to items if present
        handle_property_items(converted_prop, prop_def)
        handle_array_enum(converted_prop, prop_def)
      else
        # For non-arrays, apply enum directly
        handle_property_enum(converted_prop, prop_def)
        handle_property_items(converted_prop, prop_def)
      end
      handle_nested_properties(converted_prop, prop_def)

      converted_prop
    end

    # An object property with its own fields keeps them, converted like
    # top-level properties, so clients get a nested model instead of a map
    def self.handle_nested_properties(converted_prop, prop_def)
      return unless prop_def["properties"].is_a?(Hash)

      converted_prop["type"] ||= "object"
      converted_prop["properties"] = convert_properties(prop_def["properties"])
      required = prop_def["required"]
      converted_prop["required"] = required.is_a?(String) ? [required] : required if required
    end

    # A list of several types becomes anyOf, so clients accept each of them.
    # An array branch takes the items and an object branch the properties.
    # Returns nil for a single type, with or without null.
    def self.union_schema(prop_def)
      return unless prop_def["type"].is_a?(Array)

      types = prop_def["type"].map { |type| type.to_s.downcase }
      branches = types.reject { |type| type == "null" }.map { |type| union_branch(type, prop_def) }.uniq
      return if branches.size < 2

      union = { "anyOf" => branches }
      union["nullable"] = true if types.include?("null")
      union
    end

    def self.union_branch(type, prop_def)
      case type
      when "array"
        { "type" => "array", "items" => prop_def["items"] ? convert_array_items(prop_def["items"]) : {} }
      when "object"
        branch = { "type" => "object" }
        branch["properties"] = convert_properties(prop_def["properties"]) if prop_def["properties"].is_a?(Hash)
        branch
      else
        {}.tap { |branch| handle_single_type(branch, type) }
      end
    end

    def self.convert_property_type(converted_prop, prop_def)
      prop_type = prop_def["type"]
      return unless prop_type

      if prop_type.is_a?(Array)
        handle_array_types(converted_prop, prop_type)
      else
        handle_single_type(converted_prop, prop_type)
      end
    end

    def self.handle_array_types(converted_prop, types)
      types = types.map { |t| t.to_s.downcase }

      if types.include?("null")
        handle_nullable_type(converted_prop, types)
      else
        converted_prop["type"] = convert_single_type(types.first)
      end
    end

    def self.handle_nullable_type(converted_prop, types)
      non_null_types = types.reject { |t| t == "null" }
      return unless non_null_types.any?

      first_type = non_null_types.first
      converted_prop["type"] = convert_single_type(first_type)
      converted_prop["nullable"] = true
      add_format_for_special_type(converted_prop, first_type)
    end

    def self.add_format_for_special_type(converted_prop, type)
      case type
      when "datetime", "date-time"
        converted_prop["format"] = "date-time"
      when "date"
        converted_prop["format"] = "date"
      when "uuid"
        converted_prop["format"] = "uuid"
      end
    end

    def self.handle_single_type(converted_prop, type)
      type = type.to_s.downcase
      case type
      when "datetime", "date-time"
        converted_prop["type"] = "string"
        converted_prop["format"] = "date-time"
      when "date"
        converted_prop["type"] = "string"
        converted_prop["format"] = "date"
      when "uuid"
        converted_prop["type"] = "string"
        converted_prop["format"] = "uuid"
      else
        converted_prop["type"] = type
      end
    end

    def self.copy_basic_property_fields(converted_prop, prop_def)
      converted_prop["description"] = prop_def["description"] if prop_def["description"]
      converted_prop["example"] = prop_def["example"] if prop_def["example"]
      converted_prop["format"] = prop_def["format"] if prop_def["format"] && !converted_prop["format"]
    end

    # A property's allowed values, from allowableValues or a plain enum list;
    # both mean the same, and allowableValues wins when both are given
    def self.allowed_values(prop_def)
      values = prop_def.dig("allowableValues", "values") if prop_def["allowableValues"].is_a?(Hash)
      values ||= prop_def["enum"]
      values.is_a?(Array) ? values : nil
    end

    def self.handle_property_enum(converted_prop, prop_def)
      values = allowed_values(prop_def)
      converted_prop["enum"] = values if values
    end

    def self.handle_array_enum(converted_prop, prop_def)
      values = allowed_values(prop_def)
      return unless values

      # For arrays, enum goes on items, not the array itself
      if converted_prop["items"]
        # If items already exist, add enum to them
        if converted_prop["items"].is_a?(Hash)
          converted_prop["items"]["enum"] = values
        end
      else
        # If no items exist yet, create items with enum
        converted_prop["items"] = {
          "type" => "string",
          "enum" => values
        }
      end
    end

    def self.handle_property_items(converted_prop, prop_def)
      if prop_def["items"]
        converted_prop["items"] = convert_array_items(prop_def["items"])
      elsif converted_prop["type"] == "array"
        converted_prop["items"] = { "type" => "object" }
      end
    end

    def self.convert_array_items(items)
      if items["$ref"]
        { "$ref" => "#/components/schemas/#{sanitize_schema_name(items["$ref"])}" }
      elsif items["type"].is_a?(Array)
        # A list of item types converts like a property's
        convert_single_property(items)
      elsif items["properties"].is_a?(Hash)
        items.merge("properties" => items["properties"].transform_values { |field| normalize_type_lists(field) })
      elsif items["type"]
        convert_item_type(items["type"], items)
      else
        items
      end
    end

    # Item fields are kept as written, except that a list of types, which
    # OpenAPI 3.0 doesn't allow, becomes anyOf, or its one type, nullable
    def self.normalize_type_lists(schema)
      return schema unless schema.is_a?(Hash)

      normalized = schema.transform_values { |value| value.is_a?(Hash) ? normalize_type_lists(value) : value }
      normalized["properties"] = schema["properties"].transform_values { |field| normalize_type_lists(field) } if schema["properties"].is_a?(Hash)
      return normalized unless schema["type"].is_a?(Array)

      union = union_schema(schema)
      return normalized.except("type", "items", "properties").merge(union) if union

      converted = {}
      handle_array_types(converted, schema["type"])
      normalized.merge(converted)
    end

    def self.convert_item_type(item_type, items)
      case item_type.to_s.downcase
      when "datetime", "date-time"
        { "type" => "string", "format" => "date-time" }
      when "date"
        { "type" => "string", "format" => "date" }
      when "array"
        # OpenAPI requires items on every array; a nested list of anything
        items.key?("items") ? items : items.merge("items" => {})
      else
        items
      end
    end

    # Helper to convert single type string to OpenAPI type
    def self.convert_single_type(type)
      case type.to_s.downcase
      when "datetime", "date-time", "date", "uuid"
        "string"
      else
        type
      end
    end

    # Detect context (courses, groups, accounts, users) from path
    def self.detect_context_from_path(path)
      # Context that should be different than what REGEX pulls
      # distinguish between user/{user_id} and /user/self/
      if path.include?("/self/")
        return "self"
      end

      # copy what open_api_generator did for assignment groups
      if %r{^(/api/(v\d|sis))?/courses/[^/]+/assignment_groups/}.match?(path)
        return "assignment_groups"
      end

      # handle duplicate audit urls
      if %r{^(/api/(v\d|sis))?/audit/grade_change/}.match?(path)
        return "audit"
      end

      # Context extraction. Do what past switch case did with regex. Simplifies adding additional contexts
      match = path.match(CONTEXT_REGEX)
      match.nil? ? "other" : match[3]
    end

    # Detect lookup by from path after the context's path variable to solve for less duplicate operationIds
    def self.detect_lookup_by_from_path(path)
      # Extract path variables
      #  * /api/v1/courses/{course_id}/files/{file_id}
      #  * /api/v1/section/{section_id}/assignments/{assignment_id}/submissions
      match = path.match(LOOKUP_BY_REGEX)
      return match[4].gsub(/[{}]/, "").gsub(/[^a-zA-Z0-9_-]/, "_") unless match.nil?

      # Extract special variables that showed up in the duplicate operation ids
      matched_word = SPECIAL_PATH_VARIABLES.find { |param| path.end_with?(param) }
      return matched_word unless matched_word.nil?

      # Fallback of last segment in case needed when generating unique names
      match = path.match(%r{/([^/]+)\z})
      match[1]&.gsub(/[{}]/, "")&.gsub(/[^a-zA-Z0-9_-]/, "_")
    end

    # Generate unique operation IDs. Attempt to follow previous pattern to only rename when duplicate found
    def self.resolve_unique_name(action_name, path, method, context, lookup_by)
      method_name = action_name.split("#").last
      class_name = action_name.split("#").first
      if class_name.include?("/")
        class_name = class_name.split("/").last
      end
      full_name = method_name

      # This is current default naming convention (happy path)
      unless @operation_ids.include?("#{class_name}-#{full_name}")
        @operation_ids.push("#{class_name}-#{full_name}")
        return full_name
      end

      method_name_with_context = ""
      method_name_with_lookup = ""
      method_name_with_dynamic_context = ""
      method_name_with_dynamic_lookup = path.scan(/\{([^}]+)\}/).flatten.join("_")

      unless method_name_with_dynamic_lookup == ""
        method_name_with_dynamic_lookup = "#{method_name}_by_#{method_name_with_dynamic_lookup}"
      end

      unless lookup_by.nil?
        full_name += "_by_#{lookup_by}"
        method_name_with_lookup = "#{method_name}_by_#{lookup_by}"
      end

      unless context.nil?
        full_name += "_for_#{context}"
        method_name_with_context = "#{method_name}_for_#{context}"

        unless method_name_with_dynamic_lookup == ""
          method_name_with_dynamic_lookup += "_for_#{context}"
        end
      end

      if (context == "other") && lookup_by.nil?
        match = path.match(%r{^(/api/(v\d|sis))?/([^/]+).*})
        new_context = match[3] || nil
        unless new_context.nil?
          method_name_with_dynamic_context = "#{method_name}_#{new_context}"
        end
      end

      if !@operation_ids.include?("#{class_name}-#{method_name_with_context}") && method_name_with_context.present?
        # Adds context like open_api_generator did
        # Rename to <method>_for_<context>
        full_name = method_name_with_context
      elsif !@operation_ids.include?("#{class_name}-#{full_name}")
        # Breaking change where generators will resolve a different name - but since generators were broken non-issue?
        # Rename to <method>_by_<path_variable>_for_<context>
        full_name
      elsif !@operation_ids.include?("#{class_name}-#{method_name_with_lookup}") && method_name_with_lookup.present?
        # Rename to <method>_by_<path_variable>
        full_name = method_name_with_lookup
      elsif !@operation_ids.include?("#{class_name}-#{method_name_with_dynamic_context}") && method_name_with_dynamic_context.present?
        # Rename to <method>_by_<first_path_segment>
        full_name = method_name_with_dynamic_context
      elsif !@operation_ids.include?("#{class_name}-#{method_name_with_dynamic_lookup}") && method_name_with_dynamic_lookup.present?
        full_name = method_name_with_dynamic_lookup
      else
        # Fall back if in the future new paths result in more duplication
        # Rename to <method>_by_<path_variable>_for_<context>_<random_string>
        puts "[warn]: attaching random string to #{class_name}-#{full_name} for #{method} -> #{path}"
        full_name = "#{full_name}_#{SecureRandom.alphanumeric(3).downcase}"
      end

      # Store and return unique name
      @operation_ids.push("#{class_name}-#{full_name}")
      full_name
    end

    class << self
      private

      def define_canvas_tags
        # Register Canvas tags with YARD
        YARD::Tags::Library.define_tag(TAGS[:API][:name], :API)
        YARD::Tags::Library.define_tag(TAGS[:argument][:name], :argument, :with_types_and_name)
        YARD::Tags::Library.define_tag(TAGS[:returns][:name], :returns, :with_types)
        YARD::Tags::Library.define_tag(TAGS[:model][:name], :model, :with_types_and_name)
        YARD::Tags::Library.define_tag(TAGS[:example_request][:name], :example_request)
        YARD::Tags::Library.define_tag(TAGS[:example_response][:name], :example_response)
      end

      # Patch SwaggerYard::ApiGroup to auto-generate @resource from class name
      def patch_api_group!
        SwaggerYard::ApiGroup.prepend(Module.new do
          # Skip nested classes entirely: when reached from the controller's children they
          # would rename its resource and route lookups, and on their own they stay invalid.
          def add_yard_object(yard_object)
            return self if SwaggerYard::CanvasAdapter.nested_class?(yard_object)

            super
          end

          def add_info(yard_object)
            super

            # Canvas doesn't use @resource tags. Instead, the resource name is defined
            # in @API tags (e.g., "@API Users", "@API Courses"). SwaggerYard needs a
            # @resource for grouping operations, so we generate it from the class name.
            # Note: This typically matches the resource name used in @API tags within
            # the controller (e.g., UsersController uses "@API Users" → both become "Users")
            if yard_object.type == :class
              class_name = yard_object.name.to_s
              # Only remove 'Controller' suffix, keep 'Api' as it's meaningful
              # e.g., AssignmentsApiController → AssignmentsApi
              @resource = class_name.sub(/Controller$/, "")
            end
          end

          def add_path_item(yard_object)
            paths = paths_from_yard_object_canvas(yard_object)
            return if paths.blank?

            # Generate path items for ALL routes (e.g., both courses and groups)
            paths.each do |path_info|
              path = path_info[:path]
              http_method = path_info[:http_method]
              path_info[:context]
              name = path_info[:name]

              path_item = (path_items[path] ||= SwaggerYard::PathItem.new(self))

              cloned_yard_object = yard_object.clone

              # Set unique name so that generated operation id has no conflicts and can be used by tracker
              cloned_yard_object.instance_variable_set(:@name, name.to_sym)

              # Fully detach and clone the underlying docstring since added tags were ignored as duplicate tags
              if yard_object.respond_to?(:docstring) && yard_object.docstring
                # Create a copy of the docstring string object itself
                cloned_docstring = yard_object.docstring.clone

                # Deep copy the internal tag collections within the docstring
                if yard_object.docstring.instance_variable_defined?(:@tags)
                  cloned_tags = yard_object.docstring.instance_variable_get(:@tags).map(&:clone)
                  cloned_docstring.instance_variable_set(:@tags, cloned_tags)
                end

                if yard_object.docstring.instance_variable_defined?(:@ref_tags)
                  cloned_ref_tags = yard_object.docstring.instance_variable_get(:@ref_tags).map(&:clone)
                  cloned_docstring.instance_variable_set(:@ref_tags, cloned_ref_tags)
                end

                # Associate the fully detached docstring with cloned object
                cloned_yard_object.docstring = cloned_docstring
              end

              # Safely append without mutating the original object
              cloned_yard_object.add_tag(YARD::Tags::Tag.new("path", path, [http_method]))
              path_item.add_operation(cloned_yard_object)
            end

            paths.first[:path] # Return first path for compatibility
          end

          private

          def paths_from_yard_object_canvas(yard_object)
            # Canvas methods use @API tags; infer path and method from routes
            api_tag = yard_object.docstring.tags(:API).first
            return nil unless api_tag # Skip methods without @API

            # Get method name and controller
            method_name = yard_object.name.to_s
            class_name_str = @class_name.to_s

            # Convert controller class name to route format
            # e.g., Quizzes::QuizzesApiController -> quizzes/quizzes_api
            controller_name = underscore(class_name_str).sub(/_controller$/, "")

            # Find routes from Canvas routes.rb
            route_key = "#{controller_name}##{method_name}"
            route_infos = SwaggerYard::CanvasAdapter.canvas_routes[route_key]

            return nil unless route_infos.is_a?(Array) && !route_infos.empty?

            # Return ALL routes for this controller#action
            route_infos.map do |route_info|
              {
                path: route_info[:path],
                http_method: route_info[:method],
                context: route_info[:context],
                name: route_info[:name],
              }
            end
          end

          def underscore(str)
            str.gsub("::", "/")
               .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
               .gsub(/([a-z\d])([A-Z])/, '\1_\2')
               .tr("-", "_")
               .downcase
          end
        end)
      end

      # Add OpenAPI Spec vendor extension so that generators can conditionally add Canvas LMS specific features.
      def patch_extended_attributes!
        SwaggerYard::Operation.prepend(Module.new do
          def extended_attributes
            attributes = super

            if http_method.to_s.upcase == "GET"
              existing_params = parameters.map { |p| p.name.to_s }
              has_page = existing_params.include?("page")
              has_per_page = existing_params.include?("per_page")

              # Add OpenAPI Spec vendor extension for pagination so that generators can Link header support
              # Two reasons: SwaggerYard does not allow adding expected response headers and OpenAPI spec
              # does not allow a way to specify how Link header should be parsed.
              if has_page && has_per_page
                attributes["x-paginated"] = true
              end
            end

            attributes
          end
        end)
      end

      # Patch SwaggerYard::Operation.from_yard_object to handle Canvas tags
      def patch_operation!
        SwaggerYard::Operation.singleton_class.prepend(Module.new do
          def from_yard_object(yard_object, path_item)
            # Call original method
            operation = super

            # Process Canvas tags
            process_canvas_tags(yard_object, operation)

            operation
          end

          private

          def process_canvas_tags(yard_object, operation)
            ds = yard_object.docstring
            return unless ds

            process_api_tag(ds, operation)
            process_argument_tags(ds, operation)
            process_returns_tags(ds, operation)
            add_pagination_parameters_if_needed(ds, operation, yard_object)
            process_example_tags(ds, operation)
          end

          def process_api_tag(docstring, operation)
            api_tag = docstring.tags(:API).first
            return unless api_tag

            lines = api_tag.text.to_s.strip.split(/\r?\n/)
            summary = lines.shift&.strip
            desc = lines.join("\n").strip

            operation.summary = summary unless summary.blank?
            unless desc.empty?
              operation.description = [operation.description, desc].reject(&:empty?).join("\n\n")
            end
          end

          def process_argument_tags(docstring, operation)
            body_params = []

            docstring.tags(:argument).each do |tag|
              param_info = extract_param_info_from_tag(tag)
              add_parameter_to_operation(param_info, operation, body_params)
            end

            add_request_body_if_needed(body_params, operation)
          end

          def extract_param_info_from_tag(tag)
            name = tag.name
            types = tag.types&.map(&:to_s)
            desc = tag.text.to_s.strip

            # When YARD encounters @argument param[] [Required, Type], it treats
            # the empty [] as empty type brackets and discards them, leaving
            # types=nil and pushing "[Required, Type]" into the description text.
            # Detect this case and parse types/modifiers from the description.
            if types.nil? && desc =~ /^\[([^\]]+)\](.*)/m
              types = $1.split(",").map(&:strip).reject(&:empty?)
              desc = $2.strip
            end

            types = ["String"] if types.blank?

            name, types = normalize_nested_param_name(name, types, desc)
            is_array = name.end_with?("[]")
            clean_name = is_array ? name.chomp("[]") : name

            {
              name: clean_name,
              original_name: name,
              types:,
              description: desc,
              is_array:
            }
          end

          def normalize_nested_param_name(name, types, desc)
            first_type = types.first
            return [name, types] unless first_type

            # Check if first_type is a primitive type or generic type like Array<Integer>
            # Generic types like Array<Integer>, Hash<String,User> should NOT be treated as nested params
            return [name, types] if first_type.match?(/^(String|Integer|Float|Number|Boolean|Array|Hash|Object|DateTime|Date|Time|Numeric|nil|optional|required)([<>,\s\w]+)?$/i)

            # YARD parser treats brackets as type notation
            # @argument account_notification[subject] → name="account_notification", types=["subject", ...]
            # Reconstruct the full parameter name
            full_name = "#{name}[#{first_type}]"
            remaining_types = types[1..] || []

            # Parse actual types from description text
            if desc =~ /^\[([^\]]+)\]/
              type_str = $1
              remaining_types = type_str.split(",").map(&:strip).reject(&:empty?)
            end

            [full_name, remaining_types]
          end

          def add_parameter_to_operation(param_info, operation, body_params)
            location = infer_param_location(param_info[:name], operation)
            schema = build_param_schema(param_info)
            required = required_param?(param_info[:types])

            case location
            when :path
              add_path_parameter(operation, param_info, schema)
            when :query
              add_query_parameter(operation, param_info, schema, required)
            when :body
              add_body_parameter(body_params, param_info, schema, required)
            end
          end

          def build_param_schema(param_info)
            base_schema = map_types_to_schema(param_info[:types])
            return base_schema unless param_info[:is_array]

            # If base_schema is a Hash (contains enum values), we need to handle it specially
            if base_schema.is_a?(Hash)
              # Return a hash representing an array schema with items that have enum constraints
              {
                "type" => "array",
                "items" => base_schema
              }
            else
              # Simple type, use the string format
              "array<#{base_schema}>"
            end
          end

          def add_path_parameter(operation, param_info, schema)
            param = create_parameter(param_info[:name], "path", schema, param_info[:description], true)
            operation.add_or_update_parameter(param)
          end

          def add_query_parameter(operation, param_info, schema, required)
            name = query_parameter_name(param_info[:name], schema)
            param = create_parameter(name, "query", schema, param_info[:description], required)
            operation.add_or_update_parameter(param)
          end

          # Canvas only reads list query parameters in Rails bracket form
          # (include[]=a&include[]=b), so any array-schema query parameter gets
          # a trailing [] whether it was documented as name[] or name [Array]
          def query_parameter_name(name, schema)
            array = schema.is_a?(Hash) ? schema["type"] == "array" : schema.to_s.start_with?("array")
            array ? "#{name.chomp("[]")}[]" : name
          end

          def add_body_parameter(body_params, param_info, schema, required)
            body_params << {
              name: param_info[:name],
              original_name: param_info[:original_name],
              schema:,
              description: param_info[:description],
              required:
            }
          end

          def add_request_body_if_needed(body_params, operation)
            return if body_params.empty?

            body_schema = build_request_body_schema(body_params)
            body_param = create_body_parameter(body_schema)
            operation.add_or_update_parameter(body_param)
          end

          def process_returns_tags(docstring, operation)
            returns_lines = returns_tag_lines(docstring)

            docstring.tags(:returns).each_with_index do |tag, index|
              # YARD strips both {} and [] from a type list, so an inline object can
              # only be told apart from a list in the raw docstring
              if returns_lines[index]&.start_with?("{")
                process_inline_object_returns(tag, returns_lines[index], docstring, operation)
                next
              end

              if tag.types.nil?
                unless tag.text.nil?
                  types = [tag.text]
                end
              else
                types = [tag.types.to_s.tr('"', "")]
              end
              return unless types

              SwaggerYard::CanvasAdapter.warn_unresolved_returns(operation.operation_id, types.first)

              desc = tag.text.to_s.strip

              # Extract model name from types before building schema
              model_name = extract_model_name_from_types(types)

              response_schema = build_response_schema(types, desc)
              response_type = SwaggerYard::Type.new(response_schema)
              operation.add_response_type(response_type, desc)

              # Track the model usage for this operation if we found one
              if model_name
                track_operation_model(operation.operation_id, model_name, response_schema)
              end
            end
          end

          # The text after each "@returns" in the raw docstring, in tag order
          def returns_tag_lines(docstring)
            docstring.all.to_s.scan(/^@returns\b[ \t]*(.*)$/).map { |(text)| text.strip }
          end

          # An inline object @returns is always an object response: a wrapper schema
          # when every entry is typeable, otherwise a plain mapping
          def process_inline_object_returns(tag, text, docstring, operation)
            operation.add_response_type(SwaggerYard::Type.new("object"), tag.text.to_s.strip)

            properties = SwaggerYard::CanvasAdapter.inline_object_properties(text)
            return unless properties

            wrapper_name = SwaggerYard::CanvasAdapter.register_wrapper_schema(wrapper_schema_name(docstring, operation), properties, :returns)
            track_operation_model(operation.operation_id, wrapper_name, "object") if wrapper_name
          end

          # Operations are cloned per route and renamed, but the docstring still
          # belongs to the documented method, whose name is the Rails action
          def wrapper_schema_name(docstring, operation)
            SwaggerYard::CanvasAdapter.wrapper_schema_name(operation.api_group.resource, docstring.object.name)
          end

          def add_pagination_parameters_if_needed(_docstring, operation, yard_object)
            # Only add pagination to GET requests
            return unless operation.http_method.to_s.upcase == "GET"

            # Check if page/per_page parameters already exist (explicitly documented)
            existing_params = operation.parameters.map { |p| p.name.to_s }
            has_page = existing_params.include?("page")
            has_per_page = existing_params.include?("per_page")

            # If already documented, don't add
            return if has_page && has_per_page

            # Check if the controller method uses Api.paginate() by examining the method source
            should_paginate = method_uses_pagination?(yard_object)

            return unless should_paginate

            # Add page parameter if missing
            unless has_page
              page_param = create_parameter(
                "page",
                "query",
                "integer",
                "The page number to return. Defaults to 1.",
                false
              )
              operation.add_or_update_parameter(page_param)
            end

            # Add per_page parameter if missing
            unless has_per_page
              per_page_param = create_parameter(
                "per_page",
                "query",
                "integer",
                "The number of items to return per page. Defaults to #{Api::PER_PAGE}. Maximum is #{Api::MAX_PER_PAGE}.",
                false
              )
              operation.add_or_update_parameter(per_page_param)
            end
          end

          def method_uses_pagination?(yard_object, visited = Set.new)
            # Check if the method source contains Api.paginate or .paginate( calls
            # This is the definitive way to know if Canvas endpoint is paginated
            return false unless yard_object.respond_to?(:source)

            # Prevent infinite recursion
            return false if visited.include?(yard_object)

            visited.add(yard_object)

            source = yard_object.source.to_s

            # Look for Api.paginate, Api::paginate, Api.jsonapi_paginate, or just .paginate(
            # (some methods use collection.paginate directly from WillPaginate)
            return true if source.match?(SwaggerYard::CanvasAdapter::PAGINATION_CALL)

            controller_class = yard_object.parent
            return false unless controller_class

            # Follow receiverless calls: the controller's own methods first, then
            # lib/api/v1 helpers. A syntax tree keeps out words in strings, local
            # variables and calls on other objects.
            SwaggerYard::CanvasAdapter.receiverless_calls(source).any? do |method_name|
              next false if method_name == yard_object.name.to_s # Skip recursive self-calls

              helper_method = controller_class.children.find { |m| m.name.to_s == method_name }
              if helper_method.respond_to?(:source)
                method_uses_pagination?(helper_method, visited)
              else
                SwaggerYard::CanvasAdapter.api_helper_paginates?(method_name, visited)
              end
            end
          rescue
            # If we can't get the source, fall back to conservative heuristic
            # Original check expected exact match and not ends with _index or _list as comment intended.
            # But, also unique naming breaks this now. Feature parity could be starts with, and assumes rest of name is
            # context or lookup, but won't catch mistakes like GradingStandardsApi context_index_for_accounts.
            # Visual scan shows match on any word in name that is index or list won't catch false positives in current
            # state.
            operation_id = yard_object.name.to_s
            if operation_id.split("_").intersect?(%w[index list])
              return true
            end

            false
          end

          def extract_model_name_from_types(types)
            return nil if types.blank?

            type_str = types.first.to_s.strip

            # Extract model name from [Model], {Model}, Array<Model>, Hash<Model>
            # rubocop:disable Lint/DuplicateBranch
            if type_str =~ /^\[(.+)\]$/
              $1
            elsif type_str =~ /^\{(.+)\}$/
              $1
            elsif type_str =~ /^Array<(.+)>$/i
              $1
            elsif type_str =~ /^Hash<(.+)>$/i
              $1
            elsif !%w[string integer int float number numeric boolean bool array object hash].include?(type_str.downcase)
              # Assume it's a model name if it's not a primitive type
              type_str
            end
            # rubocop:enable Lint/DuplicateBranch
          end

          def track_operation_model(operation_id, model_name, response_schema)
            return unless model_schema_exists?(model_name)

            # Debug: log tracking attempts
            # puts "Tracking: #{operation_id} -> #{model_name} (array: #{response_schema.include?('array')})"

            SwaggerYard::CanvasAdapter.operation_models[operation_id] ||= {}
            SwaggerYard::CanvasAdapter.operation_models[operation_id]["200"] = {
              model: SwaggerYard::CanvasAdapter.resolve_schema_name(model_name),
              is_array: response_schema.include?("array")
            }
          end

          def process_example_tags(docstring, operation)
            process_example_request_tag(docstring, operation)
            process_example_response_tag(docstring, operation)
          end

          def process_example_request_tag(docstring, operation)
            example_req = docstring.tags(:example_request).first
            return unless example_req

            example_text = example_req.text.to_s.strip
            return if example_text.empty?

            op_id = operation.operation_id
            SwaggerYard::CanvasAdapter.canvas_examples[op_id] ||= {}
            SwaggerYard::CanvasAdapter.canvas_examples[op_id][:request] = example_text
          end

          def process_example_response_tag(docstring, operation)
            example_resp = docstring.tags(:example_response).first
            return unless example_resp

            example_text = example_resp.text.to_s.strip
            return if example_text.empty?

            infer_wrapped_list_response(docstring, operation, example_text)

            parsed_example = parse_json_example(example_text)
            op_id = operation.operation_id
            SwaggerYard::CanvasAdapter.canvas_examples[op_id] ||= {}
            SwaggerYard::CanvasAdapter.canvas_examples[op_id][:response] = parsed_example
          end

          # Treats a { "<key>": [<Model>] } example as an implied @returns of a
          # wrapper schema when the operation documents no @returns of its own
          def infer_wrapped_list_response(docstring, operation, example_text)
            return unless docstring.tags(:returns).empty?

            key, schema_name = SwaggerYard::CanvasAdapter.wrapped_list_example(example_text)
            return unless key

            properties = { key => { "type" => "array", "items" => { "$ref" => "#/components/schemas/#{schema_name}" } } }
            wrapper_name = SwaggerYard::CanvasAdapter.register_wrapper_schema(wrapper_schema_name(docstring, operation), properties, :example_response)
            return unless wrapper_name

            operation.add_response_type(SwaggerYard::Type.new("object"), operation.default_response.description)
            track_operation_model(operation.operation_id, wrapper_name, "object")
            SwaggerYard::CanvasAdapter.wrapped_list_operations << operation.operation_id
          end

          def parse_json_example(text)
            JSON.parse(text)
          rescue JSON::ParserError
            text
          end

          def infer_param_location(name, operation)
            path_tmpl = operation.path.to_s
            return :path if path_tmpl.include?("{#{name}}")

            method = operation.http_method.to_s.downcase
            return :query if %w[get delete head].include?(method)

            :body
          end

          def map_types_to_schema(types)
            cleaned_types = sanitize_type_list(types)
            type_str = cleaned_types.first
            enum_values = extract_enum_values(cleaned_types)

            base_type = map_to_openapi_type(type_str)

            build_schema_with_enum(base_type, enum_values)
          end

          def sanitize_type_list(types)
            tlist = types.map { |t| t.to_s.strip }.reject(&:empty?)

            # Remove Canvas modifiers that aren't actual types
            modifiers = ["optional", "required"]
            tlist = tlist.reject { |t| modifiers.include?(t.downcase) }

            # Remove nil types
            non_nil = tlist.reject { |t| t.casecmp("nil").zero? }
            non_nil.empty? ? ["String"] : non_nil
          end

          def extract_enum_values(types)
            # Canvas uses pattern like String, "val1"|"val2"|"val3"
            # Extract quoted strings as enum values
            types[1..]&.map { |t| t.scan(/"([^"]+)"/) }&.flatten&.compact || []
          end

          def map_to_openapi_type(type_str)
            # rubocop:disable Lint/DuplicateBranch
            case type_str.downcase
            when "string"
              "string"
            when "integer", "int"
              "integer"
            when "float", "number", "numeric"
              "number"
            when "boolean", "bool"
              "boolean"
            when /^array/i
              "array"
            else
              # Unknown types default to string for prototype
              "string"
            end
            # rubocop:enable Lint/DuplicateBranch
          end

          def build_schema_with_enum(base_type, enum_values)
            if enum_values.empty?
              base_type
            else
              { "type" => base_type, "enum" => enum_values }
            end
          end

          def create_parameter(name, location, schema, description, required)
            # Create a SwaggerYard::Parameter with correct signature
            # Parameter.new(name, type, description, options={})
            # type must be a SwaggerYard::Type object

            # If schema is a hash (e.g., with enum or array with items), we need to handle it specially
            type_obj = if schema.is_a?(Hash)
                         # Create a Type with the base type, then monkey-patch schema_with to return full schema
                         type = SwaggerYard::Type.new(schema["type"])
                         schema_data = schema
                         type.define_singleton_method(:schema_with) do |**_options|
                           result = { "type" => schema_data["type"] }
                           result["enum"] = schema_data["enum"] if schema_data["enum"]
                           result["items"] = schema_data["items"] if schema_data["items"]
                           result
                         end
                         type
                       else
                         SwaggerYard::Type.new(schema)
                       end

            SwaggerYard::Parameter.new(
              name,
              type_obj,
              description,
              { param_type: location, required: }
            )
          end

          def required_param?(types)
            # Check if parameter is marked as required
            # Canvas uses "Required" in type list (e.g., [Required, String])
            # Do not check description to avoid false positives from
            # conditionally required params (e.g., "Required for 'Page' type")
            types_str = types.join(" ").downcase

            return false if types_str.include?("optional")
            return true if types_str.include?("required")

            false
          end

          def build_request_body_schema(body_params)
            flat_params, nested_params = group_params_by_nesting(body_params)

            properties = {}
            required_fields = []

            process_flat_params(flat_params, properties, required_fields)
            process_nested_params(nested_params, properties, required_fields)

            {
              properties:,
              required: required_fields.uniq
            }
          end

          def group_params_by_nesting(body_params)
            nested_params = {}
            flat_params = []

            body_params.each do |param|
              if nested_param?(param[:name])
                add_to_nested_params(param, nested_params)
              else
                flat_params << param
              end
            end

            [flat_params, nested_params]
          end

          def nested_param?(param_name)
            param_name =~ /^([^\[]+)\[([^\]]+)\]$/
          end

          def add_to_nested_params(param, nested_params)
            param[:name] =~ /^([^\[]+)\[([^\]]+)\]$/
            parent_name = $1
            child_name = $2

            nested_params[parent_name] ||= { properties: {}, required: [] }
            nested_params[parent_name][:properties][child_name] = param
            # Don't add "*" to required list since it's a wildcard
            nested_params[parent_name][:required] << child_name if param[:required] && child_name != "*"
          end

          def process_flat_params(flat_params, properties, required_fields)
            flat_params.each do |param|
              properties[param[:name]] = build_property_schema(param)
              required_fields << param[:name] if param[:required]
            end
          end

          def build_property_schema(param)
            schema_info = param[:schema]

            if schema_info.is_a?(Hash)
              schema_info.merge(description: param[:description])
            elsif schema_info.is_a?(String) && schema_info.start_with?("array<")
              build_array_property_schema(schema_info, param[:description])
            else
              {
                type: schema_info,
                description: param[:description]
              }
            end
          end

          def build_array_property_schema(schema_info, description)
            item_type = schema_info.match(/array<(.+)>/)[1]

            # Convert datetime types to proper OpenAPI format
            items_schema = case item_type.downcase
                           when "datetime", "date-time"
                             { type: "string", format: "date-time" }
                           when "date"
                             { type: "string", format: "date" }
                           else
                             { type: item_type }
                           end

            {
              type: "array",
              items: items_schema,
              description:
            }
          end

          def process_nested_params(nested_params, properties, required_fields)
            nested_params.each do |parent_name, nested_data|
              nested_schema = build_nested_object_schema(nested_data)
              properties[parent_name] = nested_schema

              # If any nested property is required, mark the parent as required
              required_list = nested_data[:required].uniq
              required_fields << parent_name unless required_list.empty?
            end
          end

          def build_nested_object_schema(nested_data)
            nested_properties = {}

            nested_data[:properties].each do |child_name, param|
              nested_properties[child_name] = build_property_schema(param)
            end

            nested_schema = {
              type: "object",
              properties: nested_properties
            }

            # Check for wildcard property "*"
            if nested_properties.key?("*")
              nested_properties.delete("*")
              nested_schema["additionalProperties"] = true
            end

            # Only include required array if there are required properties (OpenAPI spec requires at least 1 item)
            required_list = nested_data[:required].uniq
            required_list.delete("*") # Remove wildcard from required if present
            nested_schema[:required] = required_list unless required_list.empty?

            nested_schema
          end

          def create_body_parameter(body_schema_info)
            type = create_body_type_with_schema(body_schema_info)

            SwaggerYard::Parameter.new(
              "body",
              type,
              "Request body parameters",
              { param_type: "body", required: true }
            )
          end

          def create_body_type_with_schema(body_schema_info)
            type = SwaggerYard::Type.new("object")
            schema_info = body_schema_info

            # Monkey-patch the schema_with method on this specific instance
            # We need to inline the logic here since the singleton method doesn't have access
            # to the instance methods of the module
            type.define_singleton_method(:schema_with) do |**_options|
              schema = { "type" => "object" }

              if schema_info[:properties].present?
                props = {}
                has_wildcard = false
                schema_info[:properties].each do |name, prop_info|
                  if name.to_s == "*"
                    has_wildcard = true
                  else
                    props[name.to_s] = if prop_info.is_a?(Hash)
                                         result = prop_info.transform_keys(&:to_s)
                                         # Recursively transform nested properties if present
                                         if result["properties"].is_a?(Hash)
                                           result["properties"] = result["properties"].transform_keys(&:to_s)
                                         end
                                         # Clean up required array (OpenAPI requires at least 1 item)
                                         if result["required"].is_a?(Array)
                                           unique_required = result["required"].map(&:to_s).uniq
                                           if unique_required.empty?
                                             result.delete("required")
                                           else
                                             result["required"] = unique_required
                                           end
                                         end
                                         result
                                       else
                                         # Simple type string
                                         { "type" => prop_info, "description" => "" }
                                       end
                  end
                end
                schema["properties"] = props unless props.empty?
                schema["additionalProperties"] = true if has_wildcard
              end

              unless schema_info[:required].empty?
                schema["required"] = schema_info[:required].map(&:to_s).uniq
              end

              schema
            end

            type
          end

          def build_response_schema(types, _description)
            tlist = types.map { |t| t.to_s.strip }.reject(&:empty?)
            return "object" if tlist.empty?

            type_str = tlist.first
            handle_response_type(type_str)
          end

          def handle_response_type(type_str)
            return handle_array_response(type_str) if array_type?(type_str)
            return handle_hash_response(type_str) if hash_type?(type_str)

            handle_primitive_or_model_response(type_str)
          end

          def array_type?(type_str)
            type_str =~ /^\[(.+)\]$/ || type_str =~ /^Array<(.+)>$/i
          end

          def hash_type?(type_str)
            type_str =~ /^\{(.+)\}$/ || type_str =~ /^Hash<(.+)>$/i
          end

          def handle_array_response(type_str)
            type_str =~ /^\[(.+)\]$/ || type_str =~ /^Array<(.+)>$/i
            model_name = $1
            # A list of a primitive, such as [String], keeps its item type
            item = handle_primitive_or_model_response(model_name.to_s.strip)
            return "array<#{item}>" if %w[string integer number boolean].include?(item)

            track_model_usage(model_name) if model_schema_exists?(model_name)
            "array<object>"
          end

          def handle_hash_response(type_str)
            type_str =~ /^\{(.+)\}$/ || type_str =~ /^Hash<(.+)>$/i
            model_name = $1
            track_model_usage(model_name) if model_schema_exists?(model_name)
            "object"
          end

          def handle_primitive_or_model_response(type_str)
            case type_str.downcase
            when "string" then "string"
            when "integer", "int" then "integer"
            when "float", "number", "numeric" then "number"
            when "boolean", "bool" then "boolean"
            when "array" then "array<object>"
            when "object", "hash" then "object"
            else
              track_model_usage(type_str) if model_schema_exists?(type_str)
              "object"
            end
          end

          def model_schema_exists?(model_name)
            !SwaggerYard::CanvasAdapter.resolve_schema_name(model_name).nil?
          end

          # rubocop:disable Naming/PredicateMethod
          def track_model_usage(model_name)
            # For now, just verify it exists. The post-processing will use
            # the operation context to determine which responses use which models
            model_schema_exists?(model_name)
          end
          # rubocop:enable Naming/PredicateMethod

          def map_model_to_type(_model_name)
            # Deprecated: use build_response_schema instead
            "object"
          end
        end)
      end
    end
  end
end
