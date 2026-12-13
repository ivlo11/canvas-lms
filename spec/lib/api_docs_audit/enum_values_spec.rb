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
require "tmpdir"

describe ApiDocsAudit::EnumValues do
  subject(:enum_values) do
    docs = ApiDocsAudit::DocsParser.new(ApiDocsAudit::Source.new(root:)).parse
    described_class.new(docs:, index: ApiDocsAudit::CodeIndex.new(root:))
  end

  let(:root) { Dir.mktmpdir }

  after { FileUtils.remove_entry(root) }

  def write(file, text)
    full = File.join(root, file)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, text)
  end

  def enum(*values)
    %({ "type": "string", "allowableValues": { "values": #{values.to_json} } })
  end

  # A controller documenting models with enum fields, returned by one action
  def document(models)
    definitions = models.map do |name, fields|
      properties = fields.map { |field, values| %("#{field}": #{enum(*values)}) }.join(", ")
      "# @model #{name}\n#   { \"properties\": { #{properties} } }\n"
    end
    write("app/controllers/things_controller.rb", <<~RUBY)
      #{definitions.join("#\n")}
      class ThingsController < ApplicationController
        # @API Show a thing
        # @returns #{models.keys.first}
        def show
          render json: {}
        end
      end
    RUBY
  end

  def values_of(model, field)
    enum_values.values(model)[field]&.then { |found| [found.source, found.values] }
  end

  describe "#model_files" do
    it "matches a documented model to its class and the class's ancestors" do
      document("Assignment" => { "grading_type" => %w[points] })
      write("app/models/assignment.rb", "class Assignment < AbstractAssignment\nend\n")
      write("app/models/abstract_assignment.rb", "class AbstractAssignment < ActiveRecord::Base\n  include Gradeable\nend\n")
      write("app/models/concerns/gradeable.rb", "module Gradeable\nend\n")

      expect(enum_values.model_files("Assignment")).to eq %w[
        app/models/assignment.rb
        app/models/abstract_assignment.rb
        app/models/concerns/gradeable.rb
      ]
    end

    it "matches a namespaced model" do
      document("Lti_ContextControl" => { "workflow_state" => %w[active] })
      write("app/models/lti/context_control.rb", "module Lti\n  class ContextControl < ApplicationRecord\n    include Lti::Scoped\n  end\nend\n")
      write("app/models/lti/scoped.rb", "module Lti::Scoped\nend\n")

      expect(enum_values.model_files("Lti_ContextControl")).to eq %w[app/models/lti/context_control.rb app/models/lti/scoped.rb]
    end

    it "reports a model with no class of the same name as unchecked" do
      document("Module" => { "context_type" => %w[Course] })

      expect(enum_values.model_files("Module")).to be_nil
      expect(enum_values.findings.map { |finding| finding.to_h.slice(:kind, :model, :field) })
        .to eq [{ kind: "unchecked_enum", model: "Module", field: "context_type" }]
    end
  end

  describe "declared values" do
    it "reads an inclusion validator naming a constant" do
      document("Assignment" => { "grading_type" => %w[points pass_fail] })
      write("app/models/assignment.rb", "class Assignment < AbstractAssignment\nend\n")
      write("app/models/abstract_assignment.rb", <<~RUBY)
        class AbstractAssignment < ActiveRecord::Base
          ALLOWED_GRADING_TYPES = %w[points pass_fail not_graded].to_set.freeze
          validates :grading_type, inclusion: { in: ALLOWED_GRADING_TYPES }
          def x; grading_type == "letter_grade"; end
        end
      RUBY

      expect(values_of("Assignment", "grading_type")).to eq ["declared", %w[not_graded pass_fail points]]
    end

    it "reads a workflow's states" do
      document("Submission" => { "workflow_state" => %w[submitted] })
      write("app/models/submission.rb", <<~RUBY)
        class Submission < ActiveRecord::Base
          workflow do
            state :submitted do
              event :grade_it, transitions_to: :graded
            end
            state :graded
            state :deleted
          end
        end
      RUBY

      expect(values_of("Submission", "workflow_state")).to eq ["declared", %w[deleted graded submitted]]
    end

    it "reads a literal inclusion list and an enum's keys" do
      document("Widget" => { "size" => %w[small], "color" => %w[red] })
      write("app/models/widget.rb", <<~RUBY)
        class Widget < ActiveRecord::Base
          validates_inclusion_of :size, in: ["small", "large"]
          enum :color, { red: 0, blue: 1 }
        end
      RUBY

      expect(values_of("Widget", "size")).to eq ["declared", %w[large small]]
      expect(values_of("Widget", "color")).to eq ["declared", %w[blue red]]
      expect(enum_values.findings.map { |finding| finding.to_h.slice(:kind, :evidence, :field, :observed) }).to eq [
        { kind: "undocumented_value", evidence: "declared", field: "size", observed: "large" },
        { kind: "undocumented_value", evidence: "declared", field: "color", observed: "blue" }
      ]
    end
  end

  describe "#unsourced" do
    it "notes documented values no code and no response holds, for fields with a source" do
      document("Widget" => { "size" => %w[small medium large], "shape" => %w[round] })
      write("app/models/widget.rb", "class Widget < ActiveRecord::Base\n  validates_inclusion_of :size, in: %w[small]\nend\n")

      notes = enum_values.unsourced({ %w[Widget size] => Set["large"] })
      expect(notes.map { |finding| finding.to_h.slice(:kind, :apply, :field, :observed) })
        .to eq [{ kind: "unsourced_value", apply: "note", field: "size", observed: "medium" }]
    end
  end

  describe "mined values" do
    it "collects literals assigned to or compared with the field, and constants found across the tree" do
      document("Submission" => { "submission_type" => %w[online_upload] })
      write("app/models/submission.rb", <<~RUBY)
        class Submission < ActiveRecord::Base
          def a; return false if submission_type == "discussion_topic"; end
          def b; self.submission_type ||= "online_upload"; end
          def c; "basic_lti_launch" != submission.submission_type; end
          def d; where(submission_type: nil, title: "Free text"); end
        end
      RUBY
      write("app/models/peer_review_sub_assignment.rb", <<~RUBY)
        class PeerReviewSubAssignment < AbstractAssignment
          PEER_REVIEW_SUBMISSION_TYPE = "peer_review"
          OTHER_SUBMISSION_TYPES = %w[not_this].freeze
        end
      RUBY

      expect(values_of("Submission", "submission_type"))
        .to eq ["mined", %w[basic_lti_launch discussion_topic online_upload peer_review]]
    end

    it "collects string arrays in constants named after the field" do
      document("Assignment" => { "submission_types" => %w[online_quiz] })
      write("app/models/assignment.rb", "class Assignment < ActiveRecord::Base\nend\n")
      write("lib/api/v1/assignment.rb", <<~RUBY)
        module Api::V1::Assignment
          API_ALLOWED_SUBMISSION_TYPES = ["online_quiz", "wiki_page", "ams", ""].freeze
        end
      RUBY

      expect(values_of("Assignment", "submission_types")).to eq ["mined", %w[ams online_quiz wiki_page]]
    end

    it "looks across the tree only when the model's files have nothing" do
      document("Widget" => { "kind" => %w[round] })
      write("app/models/widget.rb", "class Widget < ActiveRecord::Base\n  def a; kind == \"round\"; end\nend\n")
      write("app/models/gadget.rb", "class Gadget < ActiveRecord::Base\n  def a; kind == \"square\"; end\nend\n")

      expect(values_of("Widget", "kind")).to eq ["mined", %w[round]]
    end
  end
end
