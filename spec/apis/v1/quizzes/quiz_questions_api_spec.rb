# frozen_string_literal: true

# Copyright (C) 2013 Instructure, Inc.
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

require_relative "../../api_spec_helper"
require_relative "../../../file_upload_helper"

describe Quizzes::QuizQuestionsController, type: :request do
  include FileUploadHelper

  context "as a teacher" do
    before :once do
      @course = course_factory
      teacher_in_course active_all: true
      @quiz = @course.quizzes.create!(title: "A Sample Quiz")
    end

    describe "GET /courses/:course_id/quizzes/:quiz_id/questions (index)" do
      it "returns a list of questions" do
        questions = (1..10).map do |n|
          @quiz.quiz_questions.create!(question_data: { question_name: "Question #{n}" })
        end

        json = api_call(:get,
                        "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions",
                        controller: "quizzes/quiz_questions",
                        action: "index",
                        format: "json",
                        course_id: @course.id.to_s,
                        quiz_id: @quiz.id.to_s)

        question_ids = json.pluck("id")
        expect(question_ids).to eq questions.map(&:id)
      end

      it "calls api_user_content for each question and answer text" do
        (1..3).map do |n|
          @quiz.quiz_questions.create!(question_data: {
                                         :question_name => "Question #{n}",
                                         "answers" => [{ "id" => 1, "html" => "foo foo" }, { "id" => 2 }]
                                       })
        end

        expect_any_instance_of(Quizzes::QuizQuestionsController)
          .to receive(:api_user_content)
          .exactly(6).times

        api_call(:get,
                 "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions",
                 controller: "quizzes/quiz_questions",
                 action: "index",
                 format: "json",
                 course_id: @course.id.to_s,
                 quiz_id: @quiz.id.to_s)
      end

      it "returns a list of questions which do not include previously deleted questions" do
        question1 = @quiz.quiz_questions.create!(question_data: { question_name: "Question 1" })
        question2 = @quiz.quiz_questions.create!(question_data: { question_name: "Question 2" })
        question1.destroy
        json = api_call(:get,
                        "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions",
                        controller: "quizzes/quiz_questions",
                        action: "index",
                        format: "json",
                        course_id: @course.id.to_s,
                        quiz_id: @quiz.id.to_s)
        question_ids = json.pluck("id")
        expect(question_ids).to eq [question2.id]
      end

      context "given a submission id and attempt" do
        it "returns the list of questions that were used for the submission" do
          question1 = @quiz.quiz_questions.create!(question_data: { question_name: "Question 1" })
          question2 = @quiz.quiz_questions.create!(question_data: { question_name: "Question 2" })

          @quiz.generate_quiz_data
          @quiz.save

          qs = @quiz.generate_submission(@teacher)

          question1.destroy

          json = api_call(
            :get,
            "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions",
            {
              controller: "quizzes/quiz_questions",
              action: "index",
              format: "json",
              course_id: @course.id.to_s,
              quiz_id: @quiz.id.to_s
            },
            {
              quiz_submission_id: qs.id,
              quiz_submission_attempt: qs.attempt
            }
          )

          question_ids = json.pluck("id").sort
          expect(question_ids).to eq [question1.id, question2.id]
        end
      end
    end

    describe "POST /courses/course_id/quizzes/:quiz_id/questions" do
      it "removes the hostname from URLs" do
        file = create_fixture_attachment(@course, "test_image.jpg")
        file_link = get_file_link(file)

        request_data = {
          question: {
            question_text: file_link,
          }
        }
        json = api_call(
          :post,
          "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions",
          {
            controller: "quizzes/quiz_questions",
            action: "create",
            format: "json",
            course_id: @course.id,
            quiz_id: @quiz.id,
          },
          request_data
        )
        link_without_domain = "<a href=\"/courses/#{@course.id}/files/#{file.id}/download\">Link</a>"
        expect(json["question_text"]).to eq(link_without_domain)
      end
    end

    describe "PUT /courses/:course_id/quizzes/:quiz_id/questions/:id" do
      it "removes the hostname from URLs" do
        file = create_fixture_attachment(@course, "test_image.jpg")
        file_link = get_file_link(file)

        question = Quizzes::QuizQuestion.create!(
          quiz: @quiz,
          question_data: {
            question_text: "some text",
          }
        )

        request_data = { question: { question_text: file_link } }
        json = api_call(
          :put,
          "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions/#{question.id}",
          {
            controller: "quizzes/quiz_questions",
            action: "update",
            format: "json",
            course_id: @course.id,
            quiz_id: @quiz.id,
            id: question.id,
          },
          request_data
        )
        link_without_domain = "<a href=\"/courses/#{@course.id}/files/#{file.id}/download\">Link</a>"
        expect(json["question_text"]).to eq(link_without_domain)
      end
    end

    describe "GET /courses/:course_id/quizzes/:quiz_id/questions/:id (show)" do
      context "existing question" do
        before do
          @question = @quiz.quiz_questions.create!(question_data: {
                                                     "question_name" => "Example Question",
                                                     "assessment_question_id" => "",
                                                     "question_type" => "multiple_choice_question",
                                                     "points_possible" => "1",
                                                     "correct_comments" => "",
                                                     "incorrect_comments" => "",
                                                     "neutral_comments" => "",
                                                     "question_text" => "<p>What's your favorite color?</p>",
                                                     "position" => "0",
                                                     "text_after_answers" => "",
                                                     "matching_answer_incorrect_matches" => "",
                                                     "answers" => []
                                                   })

          @json = api_call(:get,
                           "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions/#{@question.id}",
                           controller: "quizzes/quiz_questions",
                           action: "show",
                           format: "json",
                           course_id: @course.id.to_s,
                           quiz_id: @quiz.id.to_s,
                           id: @question.id.to_s)

          @json.symbolize_keys!
        end

        it "has only the allowed question output fields" do
          question_fields = Api::V1::QuizQuestion::API_ALLOWED_QUESTION_OUTPUT_FIELDS[:only].map(&:to_sym) + Api::V1::QuizQuestion::API_ALLOWED_QUESTION_DATA_OUTPUT_FIELDS.map(&:to_sym)
          expect(question_fields).to include(:correct_comments_html)
          @json.each_key { |key| expect(question_fields.to_s).to include(key.to_s) }
        end

        it "has the question data fields" do
          Api::V1::QuizQuestion::API_ALLOWED_QUESTION_DATA_OUTPUT_FIELDS.map(&:to_sym).each do |field|
            expect(@json).to have_key(field)

            # ugh... due to wonkiness in Question#question_data's treatment of keys,
            # and the fact that symbolize_keys doesn't recurse, we resort to this.
            if @json[field].is_a?(Array) && @question.question_data[field].is_a?(Array)
              expect(@json[field].map(&:symbolize_keys)).to eq @question.question_data[field].map(&:symbolize_keys)
            else
              expect(@json[field]).to eq @question.question_data.symbolize_keys[field]
            end
          end
        end
      end

      context "api content translation" do
        it "translates question text" do
          should_translate_user_content(@course) do |content|
            @question = @quiz.quiz_questions.create!(question_data: {
                                                       "question_name" => "Example Question",
                                                       "question_type" => "multiple_choice_question",
                                                       "points_possible" => "1",
                                                       "question_text" => content,
                                                       "answers" => []
                                                     },
                                                     saving_user: @user)

            json = api_call(:get,
                            "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions/#{@question.id}",
                            controller: "quizzes/quiz_questions",
                            action: "show",
                            format: "json",
                            course_id: @course.id.to_s,
                            quiz_id: @quiz.id.to_s,
                            id: @question.id.to_s)

            json["question_text"]
          end
        end

        it "translates question text without verifiers" do
          should_translate_user_content(@course, include_verifiers: false) do |content|
            @question = @quiz.quiz_questions.create!(question_data: {
                                                       "question_name" => "Example Question",
                                                       "question_type" => "multiple_choice_question",
                                                       "points_possible" => "1",
                                                       "question_text" => content,
                                                       "answers" => []
                                                     },
                                                     saving_user: @user)
            json = api_call(:get,
                            "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions/#{@question.id}",
                            controller: "quizzes/quiz_questions",
                            action: "show",
                            format: "json",
                            course_id: @course.id.to_s,
                            quiz_id: @quiz.id.to_s,
                            id: @question.id.to_s,
                            no_verifiers: true)

            json["question_text"]
          end
        end

        it "translates answer html" do
          should_translate_user_content(@course) do |content|
            plain_answer_txt = "plz don't & escape me"
            @question = @quiz.quiz_questions.create!(question_data: {
                                                       "question_name" => "Example Question",
                                                       "question_type" => "multiple_choice_question",
                                                       "points_possible" => "1",
                                                       "question_text" => "stuff",
                                                       "answers" => [{ "text" => plain_answer_txt }, { "html" => content }]
                                                     },
                                                     saving_user: @user)

            json = api_call(:get,
                            "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions/#{@question.id}",
                            controller: "quizzes/quiz_questions",
                            action: "show",
                            format: "json",
                            course_id: @course.id.to_s,
                            quiz_id: @quiz.id.to_s,
                            id: @question.id.to_s)

            expect(json["answers"][0]["text"]).to eq plain_answer_txt
            json["answers"][1]["html"]
          end
        end

        it "translates answer html without verifiers" do
          should_translate_user_content(@course, include_verifiers: false) do |content|
            plain_answer_txt = "plz don't & escape me"
            @question = @quiz.quiz_questions.create!(question_data: {
                                                       "question_name" => "Example Question",
                                                       "question_type" => "multiple_choice_question",
                                                       "points_possible" => "1",
                                                       "question_text" => "stuff",
                                                       "answers" => [{ "text" => plain_answer_txt }, { "html" => content }]
                                                     },
                                                     saving_user: @user)

            json = api_call(:get,
                            "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions/#{@question.id}",
                            controller: "quizzes/quiz_questions",
                            action: "show",
                            format: "json",
                            course_id: @course.id.to_s,
                            quiz_id: @quiz.id.to_s,
                            id: @question.id.to_s,
                            no_verifiers: true)

            expect(json["answers"][0]["text"]).to eq plain_answer_txt
            json["answers"][1]["html"]
          end
        end
      end

      # Each question is stored by the parser for its type, which names the
      # answers' keys. With API_DOCS_CHECK set, these also compare the Answer docs.
      context "answers of each question type" do
        def answers_of(question_type, answers, **data)
          question = @quiz.quiz_questions.create!(question_data: { question_type:, question_name: "Question", answers:, **data })
          read_answers(question)
        end

        def read_answers(question)
          raw_api_call(:get,
                       "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions/#{question.id}",
                       controller: "quizzes/quiz_questions",
                       action: "show",
                       format: "json",
                       course_id: @course.id.to_s,
                       quiz_id: @quiz.id.to_s,
                       id: question.id.to_s)
          assert_status(200)
          response.parsed_body["answers"]
        end

        let(:common_keys) { %w[id text comments comments_html weight] }

        it "returns html for a multiple choice question" do
          answer = answers_of("multiple_choice_question", [{ answer_text: "a", answer_html: "<b>a</b>", answer_weight: 100 }, { answer_text: "b", answer_weight: 0 }]).first
          expect(answer.keys).to match_array(common_keys + ["html"])
          expect(answer).to include("text" => "a", "html" => "<b>a</b>", "weight" => 100.0)
        end

        it "returns html for a multiple answers question" do
          answer = answers_of("multiple_answers_question", [{ answer_text: "a", answer_html: "<b>a</b>", answer_weight: 100 }]).first
          expect(answer.keys).to match_array(common_keys + ["html"])
        end

        it "returns the common keys for a true/false question" do
          answer = answers_of("true_false_question", [{ answer_text: "True", answer_weight: 100 }, { answer_text: "False", answer_weight: 0 }]).first
          expect(answer.keys).to match_array(common_keys)
        end

        it "returns the common keys for a short answer question" do
          answer = answers_of("short_answer_question", [{ answer_text: "a" }]).first
          expect(answer.keys).to match_array(common_keys)
        end

        it "returns the common keys for a missing word question" do
          answer = answers_of("missing_word_question", [{ answer_text: "a", answer_weight: 100 }], text_after_answers: "after").first
          expect(answer.keys).to match_array(common_keys)
        end

        it "returns the blank's name for a fill in multiple blanks question" do
          answer = answers_of("fill_in_multiple_blanks_question", [{ answer_text: "red", answer_weight: 100, blank_id: "color" }], question_text: "Roses are [color]").first
          expect(answer.keys).to match_array(common_keys + ["blank_id"])
          expect(answer["blank_id"]).to eql("color")
        end

        it "returns the blank's name for a multiple dropdowns question" do
          answer = answers_of("multiple_dropdowns_question", [{ answer_text: "red", answer_weight: 100, blank_id: "color" }], question_text: "Roses are [color]").first
          expect(answer.keys).to match_array(common_keys + ["blank_id"])
          expect(answer["blank_id"]).to eql("color")
        end

        it "returns both sides, and no weight, for a matching question" do
          answer = answers_of("matching_question",
                              [{ answer_match_left: "Utah", answer_match_left_html: "<b>Utah</b>", answer_match_right: "Salt Lake City" }],
                              matching_answer_incorrect_matches: "Reno").first
          expect(answer.keys).to match_array(common_keys - ["weight"] + %w[left right left_html html match_id])
          expect(answer).to include("left" => "Utah", "right" => "Salt Lake City", "match_id" => an_instance_of(Integer))
        end

        it "returns the values of each kind of numerical answer" do
          exact, precision, range = answers_of("numerical_question",
                                               [{ numerical_answer_type: "exact_answer", answer_exact: 4, answer_error_margin: 0.5 },
                                                { numerical_answer_type: "precision_answer", answer_approximate: 1.25, answer_precision: 3 },
                                                { numerical_answer_type: "range_answer", answer_range_start: 1, answer_range_end: 10.5 }])
          expect(exact).to include("exact" => 4.0, "margin" => 0.5)
          expect(precision).to include("approximate" => 1.25, "precision" => 3)
          expect(range).to include("start" => 1.0, "end" => 10.5)
          expect(range.keys).to match_array(common_keys + %w[numerical_answer_type start end])
        end

        it "returns the answer and its variables, and no text, for a formula question" do
          answer = answers_of("calculated_question",
                              [{ answer_text: 7.5, variables: [{ name: "x", value: 2.5 }, { name: "y", value: 5 }] }],
                              formulas: ["x + y"],
                              variables: [{ name: "x", min: 1, max: 5, scale: 1 }]).first
          expect(answer.keys).to match_array(%w[id weight variables answer])
          # y has no declared scale, so its value isn't formatted
          expect(answer).to include("answer" => 7.5, "variables" => [{ "name" => "x", "value" => "2.5" }, { "name" => "y", "value" => 5.0 }])
        end

        it "returns the answers of an essay question as they were sent" do
          answer = answers_of("essay_question", [{ answer_text: "a", answer_comments: "b", answer_weight: 100 }]).first
          expect(answer).to eql("answer_text" => "a", "answer_comments" => "b", "answer_weight" => 100)
        end

        it "returns the answers of a file upload question as they were sent" do
          answer = answers_of("file_upload_question", [{ answer_text: "a", answer_weight: 100 }]).first
          expect(answer).to eql("answer_text" => "a", "answer_weight" => 100)
        end

        # Canvas's own quiz editor sends form-encoded bodies, whose values are all
        # strings, and some parsers store them as sent
        context "updated with a form-encoded body" do
          def update_answer(question_type, answer)
            question = @quiz.quiz_questions.create!(question_data: { question_type:, question_name: "Question", answers: [{ answer_text: "a", answer_weight: 100 }] })
            raw_api_call(:put,
                         "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions/#{question.id}",
                         { controller: "quizzes/quiz_questions", action: "update", format: "json", course_id: @course.id, quiz_id: @quiz.id, id: question.id },
                         { question: { question_type:, question_text: "Question", answers: { "0" => answer } } })
            assert_status(200)
            read_answers(question).first
          end

          it "returns a string id for a multiple answers question" do
            answer = update_answer("multiple_answers_question", { id: "1234", answer_text: "a", answer_weight: "100" })
            expect(answer).to include("id" => "1234", "weight" => 100.0)
          end

          it "returns a string answer_weight for an essay question" do
            answer = update_answer("essay_question", { id: "1234", answer_text: "a", answer_weight: "100" })
            expect(answer).to include("id" => "1234", "answer_weight" => "100")
          end
        end
      end

      context "non-existent question" do
        it "returns a not found error message" do
          json = api_call(:get,
                          "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions/9034831",
                          { controller: "quizzes/quiz_questions", action: "show", format: "json", course_id: @course.id.to_s, quiz_id: @quiz.id.to_s, id: "9034831" },
                          {},
                          {},
                          { expected_status: 404 })
          expect(json.inspect).to include "does not exist"
        end
      end
    end
  end

  context "as a student" do
    before :once do
      course_with_student active_all: true

      @quiz = @course.quizzes.create!(title: "quiz")
      @quiz.published_at = Time.zone.now
      @quiz.workflow_state = "available"
      @quiz.save!
    end

    context "whom has not started the quiz" do
      describe "GET /courses/:course_id/quizzes/:quiz_id/questions (index)" do
        it "is forbidden" do
          raw_api_call(:get,
                       "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions",
                       controller: "quizzes/quiz_questions",
                       action: "index",
                       format: "json",
                       course_id: @course.id.to_s,
                       quiz_id: @quiz.id.to_s)
          assert_forbidden
        end
      end

      describe "GET /courses/:course_id/quizzes/:quiz_id/questions/:id (show)" do
        it "is forbidden" do
          @question = @quiz.quiz_questions.create!(question_data: multiple_choice_question_data)

          raw_api_call(:get,
                       "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions/#{@question.id}",
                       controller: "quizzes/quiz_questions",
                       action: "show",
                       format: "json",
                       course_id: @course.id.to_s,
                       quiz_id: @quiz.id.to_s,
                       id: @question.id)
          assert_forbidden
        end
      end
    end

    context "whom has started a quiz" do
      before :once do
        @submission = @quiz.generate_submission(@student)
      end

      describe "GET /courses/:course_id/quizzes/:quiz_id/questions (index)" do
        it "is forbidden" do
          raw_api_call(:get,
                       "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions",
                       controller: "quizzes/quiz_questions",
                       action: "index",
                       format: "json",
                       course_id: @course.id.to_s,
                       quiz_id: @quiz.id.to_s)
          assert_forbidden
        end

        it "is authorized with quiz_submission_id & attempt" do
          url = "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions?quiz_submission_id=#{@submission.id}&quiz_submission_attempt=1"
          raw_api_call(:get,
                       url,
                       controller: "quizzes/quiz_questions",
                       action: "index",
                       format: "json",
                       course_id: @course.id.to_s,
                       quiz_id: @quiz.id.to_s,
                       quiz_submission_id: @submission.id,
                       quiz_submission_attempt: 1)
          assert_status(200)
        end

        it "returns only what a student needs to see the choices of a submission's questions" do
          [
            { question_type: "multiple_choice_question", answers: [{ answer_text: "a", answer_weight: 100 }] },
            { question_type: "multiple_dropdowns_question", question_text: "[color]", answers: [{ answer_text: "red", answer_weight: 100, blank_id: "color" }] },
            { question_type: "matching_question", matching_answer_incorrect_matches: "", answers: [{ answer_match_left: "Utah", answer_match_right: "Salt Lake City" }] },
            { question_type: "calculated_question", formulas: ["x"], variables: [{ name: "x", min: 1, max: 5, scale: 1 }], answers: [{ answer_text: 2, variables: [{ name: "x", value: 2 }] }] },
            { question_type: "short_answer_question", answers: [{ answer_text: "a" }] }
          ].each { |question_data| @quiz.quiz_questions.create!(question_data: { question_name: "Question", **question_data }) }
          @quiz.generate_quiz_data
          @quiz.save!
          submission = @quiz.generate_submission(@student)

          raw_api_call(:get,
                       "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions?quiz_submission_id=#{submission.id}&quiz_submission_attempt=#{submission.attempt}",
                       controller: "quizzes/quiz_questions",
                       action: "index",
                       format: "json",
                       course_id: @course.id.to_s,
                       quiz_id: @quiz.id.to_s,
                       quiz_submission_id: submission.id,
                       quiz_submission_attempt: submission.attempt)
          assert_status(200)
          keys = response.parsed_body.to_h { |question| [question["question_type"], question["answers"]&.first&.keys] }
          expect(keys).to match(
            "multiple_choice_question" => match_array(%w[id text html]),
            "multiple_dropdowns_question" => match_array(%w[id text blank_id]),
            "matching_question" => match_array(%w[id text]),
            "calculated_question" => match_array(%w[id variables]),
            "short_answer_question" => nil
          )
        end
      end

      describe "GET /courses/:course_id/quizzes/:quiz_id/questions/:id (show)" do
        it "is forbidden" do
          @question = @quiz.quiz_questions.create!(question_data: multiple_choice_question_data)

          raw_api_call(:get,
                       "/api/v1/courses/#{@course.id}/quizzes/#{@quiz.id}/questions/#{@question.id}",
                       controller: "quizzes/quiz_questions",
                       action: "show",
                       format: "json",
                       course_id: @course.id.to_s,
                       quiz_id: @quiz.id.to_s,
                       id: @question.id)
          assert_forbidden
        end
      end
    end
  end
end
