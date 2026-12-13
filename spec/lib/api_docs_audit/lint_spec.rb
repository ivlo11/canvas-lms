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

describe ApiDocsAudit::Lint do
  subject(:lint) { described_class.new(root:, exceptions: ApiDocsAudit::Exceptions.new(entries)) }

  let(:root) { Dir.mktmpdir }
  let(:entries) { [] }
  let(:controller) { "app/controllers/widgets_controller.rb" }

  before do
    write("lib/api/v1/widget.rb", widget_helper("id: widget.id"))
    write(controller, widgets_controller("widgets.map { |widget| widget_json(widget) }"))
    git("init", "-q")
    commit("base")
  end

  after { FileUtils.remove_entry(root) }

  def write(file, text)
    full = File.join(root, file)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, text)
  end

  def git(*args)
    _, status = Open3.capture2e("git", "-C", root, *args)
    raise "git #{args.first} failed" unless status.success?
  end

  def commit(message)
    git("add", ".")
    git("-c", "user.name=spec", "-c", "user.email=spec@example.com", "commit", "-q", "-m", message)
  end

  def widget_helper(fields)
    <<~RUBY
      module Api::V1::Widget
        def widget_json(widget)
          { #{fields} }
        end
      end
    RUBY
  end

  def widgets_controller(rendered)
    <<~RUBY
      # @model Widget
      #   { "properties": { "id": { "type": "integer" } } }
      class WidgetsController < ApplicationController
        include Api::V1::Widget

        # @API List widgets
        # @returns [Widget]
        def index
          render json: #{rendered}
        end
      end
    RUBY
  end

  def reported
    lint.run.map { |finding| [finding.action, finding.kind, finding.field] }
  end

  describe "#run" do
    it "reports nothing when nothing changed" do
      expect(reported).to be_empty
    end

    it "reports a wrapper added around a documented list" do
      write(controller, widgets_controller("{ widgets: widgets.map { |widget| widget_json(widget) } }"))
      expect(reported).to eql([["widgets#index", "container_conflict", nil]])
    end

    it "checks the actions reaching a changed helper, and reports a key their model lacks" do
      write("lib/api/v1/widget.rb", widget_helper("id: widget.id, color: widget.color"))
      expect(reported).to eql([["widgets#index", "new_field", "color"]])
      expect(lint.checked).to eql(["widgets#index"])
    end

    it "doesn't report what the base already had" do
      write("lib/api/v1/widget.rb", widget_helper("id: widget.id, color: widget.color"))
      commit("color")
      write(controller, widgets_controller("widgets.map { |widget| widget_json(widget) }.compact"))
      expect(reported).to be_empty
    end

    it "doesn't report a finding the base had under a model name the change renames" do
      write(controller, widgets_controller("widgets.map { |widget| { id: widget.id, extra: 1 } }"))
      commit("extra key")
      write(controller, widgets_controller("widgets.map { |widget| { id: widget.id, extra: 1 } }").gsub("Widget\n", "Gadget\n").gsub("[Widget]", "[Gadget]"))

      expect(reported).to be_empty
    end

    context "when the exceptions file lists the finding" do
      let(:entries) { [{ "kind" => "new_field", "model" => "Widget", "field" => "color", "reason" => "internal" }] }

      it "doesn't report it" do
        write("lib/api/v1/widget.rb", widget_helper("id: widget.id, color: widget.color"))
        expect(reported).to be_empty
      end
    end
  end

  describe "enum values" do
    let(:assignments_controller) do
      <<~RUBY
        # @model Assignment
        #   { "properties": { "grading_type": { "type": "string", "allowableValues": { "values": ["points", "pass_fail"] } } } }
        class AssignmentsController < ApplicationController
          # @API Show an assignment
          # @returns Assignment
          def show
            render json: {}
          end
        end
      RUBY
    end

    def grading_types(*values)
      <<~RUBY
        class AbstractAssignment < ActiveRecord::Base
          ALLOWED_GRADING_TYPES = %w[#{values.join(" ")}].to_set.freeze
          validates :grading_type, inclusion: { in: ALLOWED_GRADING_TYPES }
        end
      RUBY
    end

    before do
      write("app/controllers/assignments_controller.rb", assignments_controller)
      write("app/models/assignment.rb", "class Assignment < AbstractAssignment\nend\n")
      write("app/models/abstract_assignment.rb", grading_types("points", "pass_fail", "letter_grade"))
      commit("assignments")
    end

    it "reports a value the change adds to a declaration" do
      write("app/models/abstract_assignment.rb", grading_types("points", "pass_fail", "letter_grade", "not_graded"))

      expect(lint.run.map(&:to_h)).to eql([{
                                            kind: "undocumented_value",
                                            apply: "review",
                                            evidence: "declared",
                                            model: "Assignment",
                                            field: "grading_type",
                                            documented: "points|pass_fail",
                                            observed: "not_graded"
                                          }])
      expect(lint.value_models).to eql(["Assignment"])
    end

    it "doesn't report a value the base already had, or anything for a change touching no enum" do
      write("app/models/gadget.rb", "class Gadget < ActiveRecord::Base\nend\n")
      expect(reported).to be_empty
    end

    context "when the exceptions file lists the value" do
      let(:entries) { [{ "model" => "Assignment", "field" => "grading_type", "observed" => "not_graded", "reason" => "not_returned" }] }

      it "doesn't report it" do
        write("app/models/abstract_assignment.rb", grading_types("points", "pass_fail", "letter_grade", "not_graded"))
        expect(reported).to be_empty
      end
    end
  end

  describe "number types and model names" do
    subject(:lint) { described_class.new(root:, exceptions: ApiDocsAudit::Exceptions.new(entries), columns:) }

    let(:columns) do
      ApiDocsAudit::ColumnTypes.new(<<~SQL) # rubocop:disable Rails/SquishedSQLHeredocs
        CREATE TABLE public.widgets (
            id bigint NOT NULL,
            weight double precision
        );
      SQL
    end

    def weighted_controller(type)
      <<~RUBY
        # @model Widget
        #   { "properties": { "id": { "type": "integer" }, "weight": { "type": "#{type}" } } }
        class WidgetsController < ApplicationController
          # @API Show a widget
          # @returns Widget
          def show
            render json: {}
          end
        end
      RUBY
    end

    it "reports a float column the change documents as integer" do
      write(controller, weighted_controller("integer"))

      expect(lint.run.map { |finding| finding.to_h.slice(:kind, :model, :field, :evidence, :source) }).to eql(
        [{ kind: "integer_should_be_number", model: "Widget", field: "weight", evidence: "column", source: "widgets.weight" }]
      )
    end

    context "without a schema dump" do
      let(:columns) { nil }

      it "reads column types from each ref's migrations" do
        write(controller, weighted_controller("integer"))
        commit("weight documented")
        write("db/migrate/20260101000000_add_weight_to_widgets.rb", <<~RUBY)
          class AddWeightToWidgets < ActiveRecord::Migration[7.0]
            def change
              add_column :widgets, :weight, :float
            end
          end
        RUBY

        expect(lint.run.map { |finding| finding.to_h.slice(:kind, :field, :source) }).to eql(
          [{ kind: "integer_should_be_number", field: "weight", source: "widgets.weight" }]
        )
      end
    end

    it "doesn't report a float column documented as a number" do
      write(controller, weighted_controller("number"))
      expect(lint.run.map(&:kind)).not_to include("integer_should_be_number")
    end

    it "reports a model name the change defines again with other properties, but not one the base had" do
      write("app/controllers/gadgets_controller.rb", <<~RUBY)
        # @model Widget
        #   { "properties": { "name": { "type": "string" } } }
        class GadgetsController < ApplicationController
        end
      RUBY

      expect(lint.run.map { |finding| [finding.kind, finding.model] }).to include(["duplicate_model", "Widget"])
      commit("gadgets")
      write("app/controllers/gadgets_controller.rb", "# changed\n#{File.read(File.join(root, "app/controllers/gadgets_controller.rb"))}")
      later = described_class.new(root:, exceptions: ApiDocsAudit::Exceptions.new(entries), columns:)
      expect(later.run.map(&:kind)).not_to include("duplicate_model")
    end
  end

  describe "timestamps" do
    def due_controller(type)
      <<~RUBY
        # @model Submission
        #   { "properties": { "id": { "type": "integer" }, "cached_due_date": { "type": "#{type}" } } }
        class SubmissionsController < ApplicationController
          # @API Show a submission
          # @returns Submission
          def show
            render json: {}
          end
        end
      RUBY
    end

    before do
      write("db/migrate/20260101000000_create_submissions.rb", <<~RUBY)
        class CreateSubmissions < ActiveRecord::Migration[7.0]
          def change
            create_table :submissions do |t|
              t.datetime :cached_due_date
            end
          end
        end
      RUBY
      write("app/controllers/submissions_controller.rb", due_controller("datetime"))
      commit("submissions")
    end

    it "reports a timestamp column the change documents as a string" do
      write("app/controllers/submissions_controller.rb", due_controller("string"))

      expect(lint.run.map { |finding| finding.to_h.slice(:kind, :model, :field, :evidence, :source) }).to eql(
        [{ kind: "string_should_be_datetime", model: "Submission", field: "cached_due_date", evidence: "column", source: "submissions.cached_due_date" }]
      )
    end

    it "doesn't report a field the base already documented as a string" do
      write("app/controllers/submissions_controller.rb", due_controller("string"))
      commit("documented as a string")
      write("app/controllers/submissions_controller.rb", "# changed\n#{due_controller("string")}")

      expect(lint.run.map(&:kind)).not_to include("string_should_be_datetime")
    end
  end
end
