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

describe ApiDocsAudit::NumberTypes do
  subject(:number_types) do
    docs = ApiDocsAudit::DocsParser.new(ApiDocsAudit::Source.new(root:)).parse
    values = ApiDocsAudit::EnumValues.new(docs:, index: ApiDocsAudit::CodeIndex.new(root:))
    described_class.new(docs:, values:, columns: ApiDocsAudit::ColumnTypes.new(structure))
  end

  let(:root) { Dir.mktmpdir }
  let(:structure) do
    <<~SQL # rubocop:disable Rails/SquishedSQLHeredocs
      CREATE TABLE public.rubric_assessments (
          id bigint NOT NULL,
          score double precision,
          assessment_type character varying(255)
      );

      CREATE TABLE public.assignments (
          id bigint NOT NULL,
          points_possible double precision,
          position integer
      );

      CREATE TABLE public.quizzes (
          id bigint NOT NULL,
          points_possible double precision,
          position integer
      );
    SQL
  end

  after { FileUtils.remove_entry(root) }

  def write(file, text)
    full = File.join(root, file)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, text)
  end

  # A controller documenting { model => { field => type } }
  def document(models = {}, file: "app/controllers/things_controller.rb", **more)
    definitions = models.merge(more.transform_keys(&:to_s)).map do |name, fields|
      properties = fields.map { |field, type| %("#{field}": { "type": "#{type}" }) }.join(", ")
      "# @model #{name}\n#   { \"properties\": { #{properties} } }\n"
    end
    write(file, "#{definitions.join("#\n")}class ThingsController < ApplicationController\nend\n")
  end

  def found
    number_types.findings.map { |finding| finding.to_h.slice(:model, :field, :apply, :evidence, :source) }
  end

  describe "#findings" do
    it "reports an integer field whose column is double precision" do
      document("RubricAssessment" => { "id" => "integer", "score" => "integer", "assessment_type" => "string" })

      expect(found).to eql([{ model: "RubricAssessment", field: "score", apply: "auto", evidence: "column", source: "rubric_assessments.score" }])
    end

    it "doesn't report an integer column, or a field already documented as a number" do
      document("Assignment" => { "position" => "integer", "points_possible" => "number" })

      expect(found).to be_empty
    end

    it "reports a serialized field the model sets with to_f" do
      document("Rubric" => { "points" => "integer", "id" => "integer" })
      write("app/models/rubric.rb", <<~RUBY)
        class Rubric < ActiveRecord::Base
          def update_criteria(data)
            data.each do |criterion_data|
              criterion = {}
              criterion[:points] = criterion_data[:points].to_f
              criterion[:id] = criterion_data[:id]
            end
          end
        end
      RUBY

      expect(found).to eql([{ model: "Rubric", field: "points", apply: "auto", evidence: "code", source: "app/models/rubric.rb:5" }])
    end

    it "reports a field of a model without a class, for review, from every table's column or any model file" do
      document("ContentDetails" => { "points_possible" => "integer", "position" => "integer" },
               "CompletionRequirement" => { "min_score" => "integer" })
      write("app/models/context_module.rb", <<~RUBY)
        class ContextModule < ActiveRecord::Base
          def requirement(req)
            { min_score: req[:min_score].to_f }
          end
        end
      RUBY

      expect(found).to eql([
                             { model: "CompletionRequirement", field: "min_score", apply: "review", evidence: "code", source: "app/models/context_module.rb:3" },
                             { model: "ContentDetails", field: "points_possible", apply: "review", evidence: "column", source: "assignments.points_possible, quizzes.points_possible" }
                           ])
    end
  end

  describe "#duplicates" do
    it "reports a model name defined in two files with different properties" do
      document({ "ModuleItem" => { "id" => "integer", "completion_requirement" => "object" } }, file: "app/controllers/course_paces_controller.rb")
      document({ "ModuleItem" => { "id" => "integer", "title" => "string" } }, file: "app/controllers/context_module_items_api_controller.rb")

      expect(number_types.duplicates.map(&:to_h)).to eql([{
                                                           kind: "duplicate_model",
                                                           apply: "review",
                                                           evidence: "static",
                                                           model: "ModuleItem",
                                                           source: "app/controllers/context_module_items_api_controller.rb:1, app/controllers/course_paces_controller.rb:1"
                                                         }])
    end

    it "doesn't report definitions whose properties match" do
      document({ "Progress" => { "id" => "integer" } }, file: "app/controllers/progress_controller.rb")
      document({ "Progress" => { "id" => "integer" } }, file: "app/controllers/course_paces_controller.rb")

      expect(number_types.duplicates).to be_empty
    end
  end
end
