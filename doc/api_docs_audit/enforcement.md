# API docs checks

The `@API`, `@returns` and `@model` comments in controllers generate the OpenAPI
spec and the clients built from it. These checks keep those comments in line with
what the API returns. Each one fails only on findings that
`lib/api_docs_audit/exceptions.yml` doesn't list.

| Check | Runs | Needs a database | Catches |
|---|---|---|---|
| `Lint/ApiDocs` cop | `script/rlint` and the pre-commit hook, on changed controllers; CI on every controller | No | An `@API` action with no `@returns` or with the same `@returns` twice, and `@model` JSON that doesn't parse |
| `script/api_docs_lint` | CI, and the pre-commit hook when enabled | No | Docs that a change makes disagree with the traced code, enum values the code gives a field that its `allowableValues` leave out, integer fields that hold floats, timestamp columns documented as plain strings, and model names defined twice |
| Response check | API specs, when `API_DOCS_CHECK` is set | Yes | Fields, types, nulls and enum values a spec response has but the docs don't, and required fields it leaves out |
| `script/api_docs_audit` | Manually | Recorded responses | All of the above, across every action, plus timestamps seen only in responses and untyped objects that match a model |

## The cop

`Lint/ApiDocs` lives in `gems/rubocop-canvas`. It reads comments the way the
generator does, so an action documented only by an example response of the form
`{ "widgets": [Widget] }` counts as documented.

```sh
bin/rubocop --only Lint/ApiDocs app/controllers/widgets_controller.rb
```

## The lint

`script/api_docs_lint` traces the code of every action a change can affect: actions
in changed controllers, and actions whose responses come from a changed helper in
`lib/api/v1`, a serializer or a model definition. It compares those traces with the
docs, and with the same traces at the base ref, so it reports only what the change
introduces.

```sh
script/api_docs_lint                      # uncommitted changes, against HEAD
script/api_docs_lint --base origin/master # a branch, against where it's going
```

### Enum values

The lint also checks the `allowableValues` of documented response fields. It
needs no mapping file: each documented enum finds its values by itself.

1. The documented model is matched by name to a Canvas model class, including its
   ancestors, so `Assignment` also reads `AbstractAssignment`. A documented model
   with no class is counted as unchecked and doesn't fail.
2. Values the model declares are used when there are any: the states in its
   `workflow` block for `workflow_state`, the list or constant in an `inclusion:`
   validator, and `enum` keys.
3. Otherwise the lint collects the string literals the code assigns to the field or
   compares with it, and string arrays in constants whose name contains the field
   name, such as `API_ALLOWED_SUBMISSION_TYPES`. A constant counts for the
   strings it holds, including through other constants:
   `VALID_STATES = [STATE_ON, STATE_HIDDEN]` gives `on` and `hidden`. When the
   code compares or assigns the field with another class's constant, such as
   `state == Feature::STATE_ON`, that class's constants named after the field,
   singular or plural, count too. The lint looks in the model's files and in the
   helpers, serializers and controllers behind actions that return the model.
4. When those files hold no literals, or no field-named constants, the lint
   searches all of `app` and `lib`. Values only that search finds are often
   another model's, so they are noted as `unscoped_value` and never fail.

A value the code has and the docs lack is an `undocumented_value` finding. A
documented value no code or response holds is noted as `unsourced_value` and
never fails. When you run a sweep, read the `unscoped_value` notes: one may be a
real value the model's own files set through code the lint doesn't follow. As for other findings, the lint reports only what the change
introduces, so a value added upstream names every documented enum it leaves out
of date.

The generated client rejects a value missing from `allowableValues`, so a gap
here breaks every client reading that response.

### Number types and model names

The client also rejects `3.0` in a field documented as `integer`, and spec
fixtures often hold whole numbers, so the lint reports `integer_should_be_number`
from the schema and the code instead of from responses:

- **Column:** the model's table has a float or decimal column of that name. Column
  types come from `db/migrate`, read at the head and at the base ref, or from a
  schema dump given with `--structure`.
- **Code:** the model's files assign the field a value converted with `to_f`, as
  `rubric.rb` does for criterion points.

A documented model with no table or class of its name is checked against every
table with a column of that name, all of which must hold floats, and against
`to_f` assignments anywhere under `app/models`. Those findings are for review,
since the name may belong to something else.

The docs keep one definition per `@model` name, so a second definition replaces
the first wherever it's referenced. The lint reports `duplicate_model` for a name
defined in two files with different properties. Rename one, with a prefix naming
its controller's resource, such as `CoursePaceModuleItem`.

### Timestamps

The client parses a field documented as `datetime` or `date` into a datetime or
a date, and leaves a plain `string` as text. The lint reports
`string_should_be_datetime` for a field documented as a plain `string`, with no
`format`, when the documented model's column of that name is a timestamp or a
date. Column types come from `db/migrate` or `--structure`, as for number types.
A column on the model's own table is an automatic fix. A documented model with no
table of its name is checked against every table with a column of that name,
which must all be the same kind; those findings are for review. Document the
field as `datetime`, or `date` for a date column, keeping `null` if it has it.

The pre-commit hook runs it when `CANVAS_API_DOCS_LINT=1` is set and a staged file
is under `app/controllers`, `app/models`, `app/serializers`, `db/migrate`,
`lib/api`, `lib/api_docs_audit` or `lib/schemas/docs`. It takes 20 to 50
seconds, so it's off by default. Install the hook with `script/install_hooks`.

The `API Docs` GitHub Actions workflow runs the lint and the cop on pull requests
that touch those paths.

## The response check

With `API_DOCS_CHECK` set, every successful response an API spec gets through
`raw_api_call` is compared with the action's documentation. An undocumented field,
a wrong type, an undocumented null, a wrong container, a value missing from a
field's `allowableValues`, or a missing field that the model's `required` list
names fails the example, naming the action and the field, and for a value, the
value.

```sh
API_DOCS_CHECK=1 bin/rspec spec/apis/v1/conversations_api_spec.rb
```

### Required fields

`missing_required` means a successful response held an object of a documented
model without a field in that model's `required` list. One response is enough to
report it. Leaving out an optional field says nothing, but `required` is a promise
about every response, and the generated client rejects the first one that breaks
it. Remove the field from `required`, or correct its name if Canvas returns the
same data under another one. Nothing suggests adding a field to `required`: one
seen in every recorded response still isn't proven to be always there.

An object with no recorded keys, such as the items of an empty list, isn't checked.
The keys of a list's items are recorded together, so a field that only some items
leave out isn't seen. Give such items their own example.

A single response can't show that an optional field is never returned, so that's
left to the full audit, as are timestamps seen only in responses and untyped
objects. The response check skips responses requested with string ids. The audit
reads them for `missing_required`, since string ids change types and not keys.

## The full audit

The full audit needs responses recorded from the whole spec suite, about 3.2 hours
on one process, so it runs manually.

1. Record spec responses. Records hold key names and type names only, except for
   fields documented with `allowableValues`: for those, a value that is a short
   lowercase word of letters, digits and underscores is kept, so the audit can
   compare values. Anything else in such a field is recorded as its type. A
   string that is an ISO 8601 date and time with a zone is recorded as
   `string:timestamp`, and a date alone as `string:date`, without its value.
   Keys inside objects and lists are recorded as paths, such as
   `[].teachers[].display_name`.

   ```sh
   API_RESPONSE_RECORD=1 bin/rspec spec/apis spec/controllers
   ```

2. Optionally, add GET probes from a seeded instance. The python client's contract
   test writes `probes-<role>.jsonl` files; copy them to
   `tmp/api_docs_audit/evidence/probes/`, and dump the route map they need:

   ```sh
   bin/rails runner 'ApiDocsAudit::Routes.dump("tmp/api_docs_audit/routes.json")'
   ```

3. Run the audit:

   ```sh
   script/api_docs_audit --structure tmp/api_docs_audit/structure.sql
   ```

Besides the checks above, the audit reports two findings that need responses:

- `string_should_be_datetime` from responses: a field documented as a plain
  `string`, with no column, that every response, at least two, showed with the
  same timestamp or date shape. Probes don't mark timestamps, so only recorded
  spec responses count.
- `untyped_object`: a field documented as `object`, or a list of `object`, with
  no properties, whose recorded keys, at least three, are all properties of a
  documented model. When several models hold them, the finding lists every
  candidate.

`--structure` takes a schema-only dump, such as
`pg_dump --schema-only --no-owner canvas_development`, for column types. Without
it, and with `db/structure.sql` empty, column types come from `db/migrate`. The audit
writes `tmp/api_docs_audit/findings.json` and exits non-zero when a finding isn't
in the exceptions file. It also lists entries that no longer match any finding, so
the file can shrink. A recorded response overrules a `not_returned` entry: when a
response holds the value an entry says the API never sends, the audit reports
`contradicted_exception` for the entry, doesn't let it list the response's
finding, and exits non-zero. A run on current evidence ends with nothing
unlisted, so any finding it reports is new.

4. Apply the fixes. `script/api_docs_sweep` prints what it would change and writes
   only with `--apply`. It edits only the value it changes, so layout and
   descriptions stay, and it skips findings listed in the exceptions file.

   ```sh
   script/api_docs_sweep --apply                       # automatic fixes
   script/api_docs_sweep --review --only undocumented_value,integer_should_be_number --apply
   script/api_docs_sweep --renames tmp/api_docs_audit/renames.yml --apply
   script/api_docs_sweep --review --only string_should_be_datetime,untyped_object \
     --choices tmp/api_docs_audit/choices.yml --apply
   ```

   `--review` applies decided review findings: an enum value is added to
   `allowableValues` and to the list in the field's description, and an integer
   is widened to `number`. `--only` limits it to some kinds. `--renames` takes a
   YAML list of `{ file, from, to }` and renames a duplicate model's `@model`, its
   `"id"`, and the `$ref`s, `@returns` and `[Name]` lists in that file.
   Rename duplicates first and audit again: a duplicate hides the other
   definition's fields from every check.

   A timestamp becomes `datetime` or `date`. An untyped object becomes a `$ref`
   to its model, or a list's items do, keeping its description. Review each
   `untyped_object` before applying it. For one listing several candidates, name
   the model in a choices file, a YAML list of `{ model, field, to }`; the sweep
   skips it otherwise. List a rejected finding in the exceptions file.

## The exceptions file

Every entry needs a reason:

- `internal`: the field or response is internal and stays undocumented.
- `unverifiable`: no response shows it, only the code or the docs.
- `notation`: the doc notation can't express it, such as a nullable model reference
  or a response with no body.
- `not_returned`: a value the code holds that the API never sends, because the
  response renames it (a course's `created` and `claimed` states, returned as
  `unpublished`, or a content migration's `exporting`, returned as `running`) or
  filters it out. An `undocumented_value` entry names the value as `observed`, so
  it never mutes other values of the field. A response that shows the value
  overrules the entry (see the full audit).
- `needs_description`: a field added from responses that still needs a description.
  These entries are a to-do list and never cover a finding.

An entry matches a finding when every key it gives, other than `reason`, equals the
finding's value:

```yaml
- kind: new_field
  model: Widget
  field: secret
  reason: internal
```

Any check that loads a file with an entry missing a valid reason, or an
`undocumented_value` entry without `observed`, fails and names that entry.
