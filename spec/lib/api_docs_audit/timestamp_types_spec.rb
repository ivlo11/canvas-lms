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

describe ApiDocsAudit::TimestampTypes do
  subject(:timestamp_types) do
    docs = ApiDocsAudit::DocsParser.new(ApiDocsAudit::Source.new(root:)).parse
    described_class.new(docs:, columns: ApiDocsAudit::ColumnTypes.new(structure))
  end

  let(:root) { Dir.mktmpdir }
  let(:structure) do
    <<~SQL # rubocop:disable Rails/SquishedSQLHeredocs
      CREATE TABLE public.submissions (
          id bigint NOT NULL,
          cached_due_date timestamp(6) without time zone,
          grade character varying(255)
      );

      CREATE TABLE public.assignments (
          id bigint NOT NULL,
          due_at timestamp without time zone,
          due_on date
      );

      CREATE TABLE public.quizzes (
          id bigint NOT NULL,
          due_at timestamp without time zone,
          due_on character varying(255)
      );
    SQL
  end

  after { FileUtils.remove_entry(root) }

  def document(models)
    definitions = models.map do |name, fields|
      properties = fields.map { |field, schema| %("#{field}": #{schema.to_json}) }.join(", ")
      "# @model #{name}\n#   { \"properties\": { #{properties} } }\n"
    end
    full = File.join(root, "app/controllers/things_controller.rb")
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, "#{definitions.join("#\n")}class ThingsController < ApplicationController\nend\n")
  end

  def found
    timestamp_types.findings.map { |finding| finding.to_h.slice(:kind, :model, :field, :observed, :apply, :evidence, :source) }
  end

  it "reports a string field whose column is a timestamp" do
    document("Submission" => { "cached_due_date" => { "type" => %w[string null] }, "grade" => { "type" => "string" } })

    expect(found).to eql([{ kind: "string_should_be_datetime", model: "Submission", field: "cached_due_date", observed: "datetime", apply: "auto", evidence: "column", source: "submissions.cached_due_date" }])
  end

  it "reports a date column as a date" do
    document("Assignment" => { "due_on" => { "type" => "string" } })

    expect(found.pluck(:observed)).to eql(["date"])
  end

  it "doesn't report a field already documented as a datetime or with a format" do
    document("Submission" => { "cached_due_date" => { "type" => "datetime" } },
             "Assignment" => { "due_at" => { "type" => "string", "format" => "date-time" } })

    expect(found).to be_empty
  end

  it "uses every table with the column, for review, when the model has no table" do
    document("Planner" => { "due_at" => { "type" => "string" }, "due_on" => { "type" => "string" } })

    expect(found).to eql([{ kind: "string_should_be_datetime", model: "Planner", field: "due_at", observed: "datetime", apply: "review", evidence: "column", source: "assignments.due_at, quizzes.due_at" }])
  end
end
