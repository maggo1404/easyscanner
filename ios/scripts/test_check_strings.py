"""Tests of check-strings.py: python3 -m unittest discover -s ios/scripts"""

import contextlib
import importlib.util
import io
import json
import pathlib
import unittest

HERE = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("check_strings", HERE / "check-strings.py")
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)


def keys(swift):
    found, errors = c.extract({"A.swift": swift})
    assert not errors, errors
    return set(found)


def unit(value, state="translated"):
    return {"stringUnit": {"state": state, "value": value}}


def catalog(**entries):
    return {"strings": {k: {"localizations": {"de": v}} for k, v in entries.items()}}


class Extraction(unittest.TestCase):
    def test_swiftui_calls_and_modifiers(self):
        swift = '''
        Button("Save", action: save); Section("Head") { Toggle("On", isOn: $on) }
        Text("Title").accessibilityHint(Text("Hint")); v.navigationTitle("Bar")
        content.searchable(text: $text, prompt: "Find")
        Button(flag ? "Yes" : "No") {}
        '''
        self.assertEqual(keys(swift), {"Save", "Head", "On", "Title", "Hint", "Bar", "Find", "Yes", "No"})

    def test_what_is_not_localized(self):
        swift = '''
        // Text("comment")
        /* Text("block /* nested */ comment") */
        Text(verbatim: "raw"); Image(systemName: "lock"); Text(warning ?? "")
        x.accessibilityLabel(name.map { "\\($0): more" } ?? name)
        let s = "plain"
        '''
        self.assertEqual(keys(swift), set())

    def test_interpolations(self):
        swift = '''
        String(localized: "Gyro \\(String(percent))%")
        String(localized: "\\(cloud.total) points")
        Text("Up to \\(Int(h.rounded())) mm, \\(value, specifier: "%.1f") D")
        String(localized: "\\(d.map { focusText($0) } ?? "?")")
        '''
        self.assertEqual(keys(swift), {"Gyro %@%%", "%lld points", "Up to %lld mm, %.1f D", "%@"})

    def test_percent_without_interpolation_stays(self):
        self.assertEqual(keys('Text("Print at 100 %")'), {"Print at 100 %"})

    def test_escapes_and_multiline(self):
        swift = 'Text("a \\"b\\" \\u{201C}c\\u{201D}\\nd")\nText("""\n    one \\\n    two\n    three\n    """)'
        self.assertEqual(keys(swift), {'a "b" “c”\nd', "one two\nthree"})

    def test_typed_parameters_of_the_apps_own_declarations(self):
        swift = '''
        struct Item { let key: String; let title: LocalizedStringResource; var note: LocalizedStringResource? = nil }
        enum Catalog {
            static func toggle(_ key: String, _ title: LocalizedStringResource) -> Item { Item(key: key, title: title) }
            static func field(_ title: LocalizedStringKey, size: Int) {}
            static let all = [toggle("k1", "Toggle me"), Item(key: "k2", title: "Member", note: "Noted")]
            static func f() { field("Field", size: 1); let m: LocalizedStringResource = "Typed" }
        }
        '''
        self.assertEqual(keys(swift), {"Toggle me", "Member", "Noted", "Field", "Typed"})

    def test_unknown_type_is_an_error(self):
        _, errors = c.extract({"A.swift": 'Text("x \\(mystery)")'})
        self.assertIn("unknown type", errors[0])

    def test_concatenation_is_an_error(self):
        _, errors = c.extract({"A.swift": 'Text("one " + "two")'})
        self.assertIn("concatenated", errors[0])


class Catalog(unittest.TestCase):
    used = {"%@ of %lld": ["A.swift:1"]}

    def errors(self, german):
        return c.check(self.used, catalog(**{"%@ of %lld": german}))

    def test_complete(self):
        self.assertEqual(self.errors(unit("%@ von %lld")), [])
        self.assertEqual(self.errors(unit("%2$lld: %1$@")), [])

    def test_missing_and_unused(self):
        errors = c.check({"a": ["A.swift:1"]}, catalog(b=unit("B")))
        self.assertTrue(errors[0].startswith("missing key 'a'"))
        self.assertEqual(errors[1], "unused key 'b'")

    def test_missing_german(self):
        errors = c.check({"a": ["A.swift:1"]}, {"strings": {"a": {}}})
        self.assertEqual(errors, ["no German for 'a'"])
        self.assertTrue(c.check({"a": ["x"]}, catalog(a=unit("A", "new"))))
        self.assertTrue(c.check({"a": ["x"]}, catalog(a=unit(""))))

    def test_placeholders(self):
        for wrong in ("%@ von %@", "%@ von", "%lld von %@", "%@ von %lld %lld"):
            self.assertTrue(self.errors(unit(wrong)), wrong)

    def test_plural_variations(self):
        def plural(one, other):
            return {"variations": {"plural": {"one": unit(one), "other": unit(other)}}}

        used = {"%lld points": ["A.swift:1"]}
        self.assertEqual(c.check(used, catalog(**{"%lld points": plural("%lld Punkt", "%lld Punkte")})), [])
        self.assertTrue(c.check(used, catalog(**{"%lld points": plural("ein Punkt", "%lld Punkte")})))
        lone = {"variations": {"plural": {"other": unit("%lld Punkte")}}}
        self.assertTrue(c.check(used, catalog(**{"%lld points": lone})))

    def test_substitutions(self):
        def sub(number, value):
            forms = {"one": unit(value), "other": unit(value)}
            return {"argNum": number, "formatSpecifier": "lld", "variations": {"plural": forms}}

        used = {"%lld scans, %lld photos": ["A.swift:1"]}
        good = dict(unit("%#@a@, %#@b@"), substitutions={"a": sub(1, "%arg Scans"), "b": sub(2, "%arg Fotos")})
        self.assertEqual(c.check(used, catalog(**{"%lld scans, %lld photos": good})), [])
        bad = dict(unit("%#@a@, %#@b@"), substitutions={"a": sub(1, "Scans"), "b": sub(1, "%arg Fotos")})
        self.assertEqual(len(c.check(used, catalog(**{"%lld scans, %lld photos": bad}))), 3)


class TheApp(unittest.TestCase):
    def test_the_catalog_matches_the_sources(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = c.main([])
        self.assertEqual(status, 0, err.getvalue())

    def test_read_out_labels_fit_their_column(self):
        # ScanModel.kv pads to eleven characters and ControlColumn splits there
        strings = json.loads(c.CATALOG.read_text(encoding="utf-8"))["strings"]
        for key in ("Board", "Seen", "Focus", "Calibrated", "Views", "Last fit", "Lines", "Held", "Object", "Cloud", "Photos"):
            german = strings[key]["localizations"]["de"]["stringUnit"]["value"]
            self.assertLessEqual(len(german), 10, key)


if __name__ == "__main__":
    unittest.main()
