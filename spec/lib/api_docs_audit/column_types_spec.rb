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

describe ApiDocsAudit::ColumnTypes do
  let(:columns) do
    described_class.new(<<~SQL) # rubocop:disable Rails/SquishedSQLHeredocs
      CREATE TABLE public.assignment_groups (
          id bigint NOT NULL,
          name character varying(255),
          group_weight double precision,
          deleted boolean DEFAULT false,
          created_at timestamp without time zone NOT NULL,
          updated_at timestamp(6) with time zone NOT NULL,
          due_on date,
          data jsonb
      );
      CREATE TABLE public.categories (
          id bigint NOT NULL
      );
    SQL
  end

  describe "#type_for" do
    it "gives the JSON type of a column from the model's table" do
      expect(columns.type_for("AssignmentGroup", "group_weight")).to eql("number")
      expect(columns.type_for("AssignmentGroup", "id")).to eql("integer")
      expect(columns.type_for("AssignmentGroup", "name")).to eql("string")
      expect(columns.type_for("AssignmentGroup", "deleted")).to eql("boolean")
    end

    it "gives timestamp and date columns their own types, which are strings in JSON" do
      expect(columns.type_for("AssignmentGroup", "created_at")).to eql("datetime")
      expect(columns.type_for("AssignmentGroup", "updated_at")).to eql("datetime")
      expect(columns.type_for("AssignmentGroup", "due_on")).to eql("date")
      expect(described_class.json_type("datetime")).to eql("string")
      expect(described_class.json_type("number")).to eql("number")
    end

    it "pluralizes y" do
      expect(columns.type_for("Category", "id")).to eql("integer")
    end

    it "has nothing for an unknown table, column or column type" do
      expect(columns.type_for("Gadget", "id")).to be_nil
      expect(columns.type_for("AssignmentGroup", "missing")).to be_nil
      expect(columns.type_for("AssignmentGroup", "data")).to be_nil
    end
  end

  describe "#table_for" do
    let(:columns) do
      described_class.new(<<~SQL) # rubocop:disable Rails/SquishedSQLHeredocs
        CREATE TABLE public.rubric_criteria (
            points numeric
        );
        CREATE TABLE public.moderated_grading_provisional_grades (
            score double precision
        );
      SQL
    end

    it "finds a table named as written, irregular plurals, and a namespaced model's table" do
      expect(columns.type_for("RubricCriteria", "points")).to eql("number")
      expect(columns.type_for("RubricCriterion", "points")).to eql("number")
      expect(columns.table_for("ProvisionalGrade")).to eql("moderated_grading_provisional_grades")
    end

    it "lists every table with a column of a name" do
      expect(columns.tables_with("score")).to eql("moderated_grading_provisional_grades" => "number")
    end
  end

  describe ".from_migrations" do
    let(:root) { Dir.mktmpdir }
    let(:columns) { described_class.from_migrations(ApiDocsAudit::Source.new(root:)) }

    after { FileUtils.remove_entry(root) }

    def migrate(name, text)
      FileUtils.mkdir_p(File.join(root, "db/migrate"))
      File.write(File.join(root, "db/migrate/#{name}.rb"), text)
    end

    before do
      migrate("20101210192618_init_canvas_db", <<~RUBY)
        class InitCanvasDb < ActiveRecord::Migration[7.0]
          def up
            create_table :rubric_assessments do |t|
              t.float :score
              t.string :assessment_type, limit: 255
              t.references :user
              t.timestamps null: false
            end
            create_table "submissions" do |t|
              t.datetime :cached_due_date
              t.date :due_on
              t.integer :points_deducted
              t.integer :extra
            end
            change_column :rubric_assessments, :assessment_type, :text
          end
        end
      RUBY
      migrate("20260128083741_increase_points_deducted_precision", <<~RUBY)
        class IncreasePointsDeductedPrecision < ActiveRecord::Migration[7.0]
          def up
            change_column :submissions, :points_deducted, :decimal, precision: 12, scale: 2
            add_column :submissions, :late_score, :float
            remove_column :submissions, :extra
          end

          def down
            change_column :submissions, :points_deducted, :integer
          end
        end
      RUBY
    end

    it "reads create_table, add_column and change_column, oldest first, skipping down" do
      expect(columns.type_for("RubricAssessment", "score")).to eql("number")
      expect(columns.type_for("RubricAssessment", "assessment_type")).to eql("string")
      expect(columns.type_for("RubricAssessment", "user_id")).to eql("integer")
      expect(columns.type_for("RubricAssessment", "created_at")).to eql("datetime")
      expect(columns.type_for("Submission", "cached_due_date")).to eql("datetime")
      expect(columns.type_for("Submission", "due_on")).to eql("date")
      expect(columns.type_for("Submission", "points_deducted")).to eql("number")
      expect(columns.type_for("Submission", "late_score")).to eql("number")
      expect(columns.type_for("Submission", "extra")).to be_nil
    end
  end
end
