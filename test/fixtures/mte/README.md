# mutation-testing-elements report schema (test fixture)

`schema.json` is a copy of
`packages/report-schema/src/mutation-testing-report-schema.json` from
<https://github.com/stryker-mutator/mutation-testing-elements>, read on 2026-11-23 (it
matches npm `mutation-testing-report-schema` 3.9.0). It is used only by the tests of
`Juggernaut.View.MTE` (through `Juggernaut.SchemaCheck`) and is not shipped in the
package. mutation-testing-elements is licensed under the Apache License 2.0. Update the
copy when the schema changes, so the update shows as a diff.

`notbot-mutare.json` is notbot's `cover/mutation.json` as Mutare 0.5.1 wrote it on
2026-11-23 (205 mutants over 9 files; schemaVersion `"1.0"`), with each file's `source`
emptied so notbot's code is not copied here. It feeds the `compare --mutare` tests.
