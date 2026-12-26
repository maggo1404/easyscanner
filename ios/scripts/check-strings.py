#!/usr/bin/env python3
"""Checks ios/EasyScanner/Resources/Localizable.xcstrings against the Swift sources.

Fails on keys the code uses and the catalog lacks, keys the catalog has and the
code does not, missing German and placeholders that differ from the key's.

    python3 ios/scripts/check-strings.py [--list]

The keys are read from the source text, not by the compiler. The type behind an
interpolation is therefore taken from the expression (`specifier` below); one
it cannot tell is an error, to be added to TYPES.
"""

import json
import pathlib
import re
import sys

IOS = pathlib.Path(__file__).resolve().parent.parent
SOURCES = IOS / "EasyScanner"
CATALOG = SOURCES / "Resources" / "Localizable.xcstrings"

# calls whose first unlabelled argument is a LocalizedStringKey (or Resource)
SWIFTUI = {
    "Text", "Button", "Label", "Section", "Toggle", "Picker", "LabeledContent", "NavigationLink", "Menu",
    "Link", "DisclosureGroup", "ProgressView", "Slider", "Stepper", "TextField", "SecureField", "DatePicker",
    "ContentUnavailableView", "ControlGroup", "GroupBox", "ShareLink", "navigationTitle", "navigationSubtitle",
    "alert", "confirmationDialog", "accessibilityLabel", "accessibilityHint", "accessibilityValue", "help",
    "LocalizedStringResource", "LocalizedStringKey",
}
# and those with such an argument under a label
LABELLED = {
    "String": {"localized"}, "AttributedString": {"localized"}, "searchable": {"prompt"},
    "TextField": {"prompt"}, "accessibilityAction": {"named"},
}
LOCALIZED_TYPES = ("LocalizedStringResource", "LocalizedStringKey")

# interpolated expressions whose text does not show their type
TYPES = {
    "why": "%@", "latest": "%@", "name": "%@", "list": "%@", "capture": "%@", "state": "%@", "spread": "%@",
    "rate": "%@", "width": "%@", "height": "%@", "number": "%@", "total": "%@", "size": "%@", "what": "%@",
    "photos": "%lld", "count": "%lld", "item.name": "%@", "AppFiles.version": "%@", "time": "%@", "focus": "%@", "torch": "%@", "move": "%@", "turn": "%@",
    "interval": "%@", "version": "%@", "build": "%@", "answer": "%@", "name + focal": "%@",
    "goodRun": "%lld", "recoverFrames": "%lld", "cloud.total": "%lld", "p.iso": "%lld",
    "items.count": "%lld", "i + 1": "%lld", "index + 1": "%lld", "items[i].title": "%@",
    "d.map { focusText($0) } ?? \"?\"": "%@", "DeviceName.current": "%@",
    "rest": "%@", "shownWhy": "%@", "value": "%@", "saved": "%lld", "tried": "%lld", "points": "%lld", "s.files": "%lld",
    "n": "%lld", "i": "%lld", "h.vertices": "%lld", "received": "%lld", "done": "%lld",
    's.string("capture_id")': "%@", 'format ?? String(localized: "unnamed")': "%@",
}
# the same name with another type in one particular literal
OVERRIDES = {
    r"\(photos)": {"photos": "%@"},
    r"the whole session folder (\(photos))": {"photos": "%@"},
    r"on · \(triggerLabel(st))": {},
}
TEXT_CALLS = ("String(", "fmt(", "shown(", "AppSettings.shownNumber(", "DisplayText.", "Hud.", "AppSettings.plain(", "triggerLabel(", "dictName(")
TEXT_MEMBERS = (".formatted()", ".description", ".localizedDescription", ".lastPathComponent", ".relativeDir")

SPEC = re.compile(r"%(?:(\d+)\$)?([-+0 #]*\d*(?:\.\d+)?(?:lld|llu|ld|lf|d|u|f|@|s))|%%")


class Literal:
    """A string literal: `parts` holds text (str) and interpolations (Interp)."""

    def __init__(self, parts, line, raw):
        self.parts, self.line, self.raw = parts, line, raw


class Interp:
    def __init__(self, source, line):
        self.source, self.line = source, line


class Token:
    def __init__(self, kind, value, line):
        self.kind, self.value, self.line = kind, value, line


# MARK: Reading Swift


def read_escape(s, i):
    """The character for the escape whose letter is at s[i], and the index after it."""
    c = s[i]
    if c == "u":
        end = s.index("}", i)
        return chr(int(s[i + 2:end], 16)), end + 1
    return {"n": "\n", "t": "\t", "r": "\r", "0": "\0"}.get(c, c), i + 1


def interpolation_end(s, i):
    """The index of the `)` closing the interpolation whose `(` is just before i."""
    depth = 1
    while i < len(s):
        if s[i] == '"':
            _, i = read_string(s, i, 0)
            continue
        depth += {"(": 1, ")": -1}.get(s[i], 0)
        if depth == 0:
            return i
        i += 1
    raise ValueError("unterminated interpolation")


def read_string(s, i, line):
    """The literal starting at s[i] (a quote or a `#`), and the index after it."""
    hashes = 0
    while s[i] == "#":
        hashes, i = hashes + 1, i + 1
    multi = s.startswith('"""', i)
    quote = ('"""' if multi else '"') + "#" * hashes
    escape = "\\" + "#" * hashes
    i += 3 if multi else 1
    start = i
    indent = ""
    if multi:
        # the closing delimiter's indentation is stripped from every line
        close = s.index(quote, i)
        indent = s[s.rfind("\n", 0, close) + 1:close]
        i = s.index("\n", i) + 1
        if s.startswith(indent, i):
            i += len(indent)
    parts, text = [], []
    while not s.startswith(quote, i):
        if i >= len(s):
            raise ValueError("unterminated string")
        if multi and s[i] == "\n":
            rest = i + 1 + len(indent)
            if s.startswith(quote, i + 1 + len(indent)):
                i = rest
                break
            text.append("\n")
            i = rest if s.startswith(indent, i + 1) else i + 1
        elif s.startswith(escape, i):
            j = i + len(escape)
            if s[j] == "(":
                end = interpolation_end(s, j + 1)
                parts += ["".join(text), Interp(s[j + 1:end].strip(), line)]
                text, i = [], end + 1
            elif multi and s[j:s.index("\n", j)].strip() == "":
                i = s.index("\n", j) + 1
                if s.startswith(indent, i):
                    i += len(indent)
            else:
                c, i = read_escape(s, j)
                text.append(c)
        else:
            text.append(s[i])
            i += 1
    parts.append("".join(text))
    raw = s[start:i]
    return Literal([p for p in parts if p != ""], line, raw), i + len(quote)


def tokenize(s):
    tokens, i, line = [], 0, 1
    while i < len(s):
        c = s[i]
        if c == "\n":
            line, i = line + 1, i + 1
        elif c.isspace():
            i += 1
        elif s.startswith("//", i):
            i = s.find("\n", i)
            i = len(s) if i < 0 else i
        elif s.startswith("/*", i):
            depth, j = 1, i + 2
            while depth:
                if s.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif s.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            line, i = line + s.count("\n", i, j), j
        elif c == '"' or re.compile(r'#+"').match(s, i):
            literal, j = read_string(s, i, line)
            tokens.append(Token("str", literal, line))
            line, i = line + s.count("\n", i, j), j
        elif c.isalnum() or c in "_$":
            m = re.compile(r"[\w$]+").match(s, i)
            tokens.append(Token("id", m.group(), line))
            i = m.end()
        else:
            m = re.compile(r"->|\?\?|.").match(s, i)
            tokens.append(Token("punct", m.group(), line))
            i = m.end()
    return tokens


def is_punct(token, chars):
    return token.kind == "punct" and token.value in chars


def closing(tokens, i):
    """The index of the bracket that closes tokens[i]."""
    depth = 0
    for j in range(i, len(tokens)):
        if is_punct(tokens[j], ("(", "[", "{")):
            depth += 1
        elif is_punct(tokens[j], (")", "]", "}")):
            depth -= 1
            if depth == 0:
                return j
    return len(tokens) - 1


def split_args(tokens):
    """(label or None, tokens) for every argument between a call's parentheses."""
    groups, group, depth = [], [], 0
    for t in tokens:
        if is_punct(t, ("(", "[", "{")):
            depth += 1
        elif is_punct(t, (")", "]", "}")):
            depth -= 1
        if depth == 0 and is_punct(t, (",",)):
            groups.append(group)
            group = []
        else:
            group.append(t)
    groups.append(group)
    out = []
    for g in groups:
        if len(g) > 1 and g[0].kind == "id" and is_punct(g[1], (":",)):
            out.append((g[0].value, g[2:]))
        else:
            out.append((None, g))
    return out


# MARK: Which arguments are localized


def declarations(files):
    """name -> {label or position} of the parameters typed as localized, from
    funcs, inits and memberwise inits of the app's own code."""
    found = {}
    for tokens in files.values():
        types = []  # (name, end) of the enclosing structs
        for i, t in enumerate(tokens):
            types = [x for x in types if x[1] > i]
            if t.kind != "id":
                continue
            if t.value == "struct" and i + 1 < len(tokens):
                brace = next(j for j in range(i, len(tokens)) if is_punct(tokens[j], "{"))
                types.append((tokens[i + 1].value, closing(tokens, brace), brace))
            elif t.value in ("func", "init"):
                name_at = i + 1 if t.value == "func" else i
                if t.value == "init" and (not types or not is_punct(tokens[i + 1], "(")):
                    continue
                name = tokens[name_at].value if t.value == "func" else types[-1][0]
                paren = next((j for j in range(name_at, len(tokens)) if is_punct(tokens[j], "(")), None)
                if paren is None:
                    continue
                params = split_args(tokens[paren + 1:closing(tokens, paren)])
                for position, (label, rest) in enumerate(params):
                    group = tokens[paren + 1:closing(tokens, paren)]
                    words = param_words(group, position)
                    if not any(w in LOCALIZED_TYPES for w in words):
                        continue
                    external = words[0]
                    found.setdefault(name, set()).add(position if external == "_" else external)
            elif t.value in ("var", "let") and types:
                name, _, brace = types[-1]
                if (depth_between(tokens, brace, i) == 1 and i + 3 < len(tokens) and is_punct(tokens[i + 2], ":")
                        and tokens[i + 3].value in LOCALIZED_TYPES):
                    after = tokens[i + 4:i + 6]
                    if not (after and is_punct(after[-1 if after[0].value == "?" else 0], "{")):
                        found.setdefault(name, set()).add(tokens[i + 1].value)
    return found


def param_words(group, position):
    """The words of the parameter at `position` of a parameter list."""
    depth, at, words = 0, 0, []
    for t in group:
        if is_punct(t, ("(", "[", "{")):
            depth += 1
        elif is_punct(t, (")", "]", "}")):
            depth -= 1
        if depth == 0 and is_punct(t, (",",)):
            at += 1
        elif at == position and t.kind == "id":
            words.append(t.value)
    return words


def depth_between(tokens, start, end):
    depth = 0
    for t in tokens[start:end]:
        if is_punct(t, ("{", "(", "[")):
            depth += 1
        elif is_punct(t, ("}", ")", "]")):
            depth -= 1
    return depth


def direct_literals(tokens, errors, where):
    """The literals that are the argument itself (also through `?:` and `??`)."""
    out, depth, joined = [], 0, False
    for i, t in enumerate(tokens):
        if is_punct(t, ("(", "[", "{")):
            depth += 1
        elif is_punct(t, (")", "]", "}")):
            depth -= 1
        elif depth == 0 and t.kind == "str":
            before = i > 0 and is_punct(tokens[i - 1], "+")
            after = i + 1 < len(tokens) and is_punct(tokens[i + 1], "+")
            if before or after:
                joined = True
            out.append(t.value)
    if joined:
        errors.append(f"{where}:{out[0].line}: concatenated literal is not localized")
        return []
    return out


def localized_literals(tokens, declared, errors, where):
    out = []
    for i, t in enumerate(tokens):
        if t.kind == "str":
            for part in t.value.parts:
                if isinstance(part, Interp):
                    out += localized_literals(tokenize(part.source), declared, errors, where)
        # `x: LocalizedStringResource = "…"` and computed properties or funcs of that type
        if t.kind == "id" and t.value in LOCALIZED_TYPES and i > 0 and is_punct(tokens[i - 1], (":", "->")):
            j = i + 1
            if j < len(tokens) and is_punct(tokens[j], "?"):
                j += 1
            if j + 1 < len(tokens) and is_punct(tokens[j], "=") and tokens[j + 1].kind == "str":
                out.append(tokens[j + 1].value)
            elif j < len(tokens) and is_punct(tokens[j], "{"):
                out += [x.value for x in tokens[j:closing(tokens, j)] if x.kind == "str"]
        if t.kind != "id" or i + 1 >= len(tokens) or not is_punct(tokens[i + 1], "("):
            continue
        if i > 0 and tokens[i - 1].value in ("func", "case"):
            continue
        name = t.value
        wanted = set(LABELLED.get(name, ())) | declared.get(name, set())
        if name in SWIFTUI:
            wanted.add(0)
        if not wanted:
            continue
        for position, (label, arg) in enumerate(split_args(tokens[i + 2:closing(tokens, i + 1)])):
            if (label in wanted) or (label is None and position in wanted):
                out += direct_literals(arg, errors, where)
    return out


# MARK: Keys


def specifier(expression, raw):
    """The format specifier Swift puts into the key for an interpolation, or None."""
    m = re.search(r',\s*specifier:\s*"([^"]+)"\s*$', expression)
    if m:
        return m.group(1)
    if re.search(r",\s*format:", expression):
        return "%@"
    if expression in OVERRIDES.get(raw, {}):
        return OVERRIDES[raw][expression]
    if expression.startswith(TEXT_CALLS) or expression.endswith(TEXT_MEMBERS):
        return "%@"
    if expression.startswith("Int(") or expression.endswith(".count"):
        return "%lld"
    return TYPES.get(expression)


def key_of(literal, errors, where):
    """The catalog key of a literal; None when a type is unknown."""
    interpolated = any(isinstance(p, Interp) for p in literal.parts)
    key = []
    for part in literal.parts:
        if isinstance(part, Interp):
            spec = specifier(part.source, literal.raw)
            if spec is None:
                errors.append(f"{where}:{literal.line}: unknown type of \\({part.source}): add it to TYPES")
                return None
            key.append(spec)
        else:
            key.append(part.replace("%", "%%") if interpolated else part)
    return "".join(key)


def extract(sources):
    """sources: {path: Swift text}. Returns ({key: ["path:line"]}, errors)."""
    files = {path: tokenize(text) for path, text in sources.items()}
    declared = declarations(files)
    keys, errors = {}, []
    for path, tokens in files.items():
        for literal in localized_literals(tokens, declared, errors, path):
            if not literal.parts:
                continue
            key = key_of(literal, errors, path)
            if key is not None:
                keys.setdefault(key, []).append(f"{path}:{literal.line}")
    return keys, errors


# MARK: The catalog


def placeholders(text, interpolated=True):
    """Sorted (argument number, specifier) of a format string."""
    if not interpolated:
        return []
    out, following = [], 1
    for m in SPEC.finditer(text):
        if m.group(2) is None:
            continue
        if m.group(1):
            number = int(m.group(1))
        else:
            number, following = following, following + 1
        out.append((number, m.group(2)))
    return sorted(out)


def variants(localization):
    """(name, format string) for every string a localization can produce, the
    substitutions written out as positional specifiers; and their variants."""
    substitutions = localization.get("substitutions", {})

    def expand(value):
        def put(m):
            sub = substitutions.get(m.group(1))
            return f"%{sub['argNum']}${sub['formatSpecifier']}" if sub else m.group(0)
        return re.sub(r"%#@(\w+)@", put, value)

    out = []
    if "stringUnit" in localization:
        out.append(("value", expand(localization["stringUnit"].get("value", ""))))
    for form, unit in localization.get("variations", {}).get("plural", {}).items():
        out.append((form, unit["stringUnit"].get("value", "")))
    return out


def units(node):
    if isinstance(node, dict):
        for name, child in node.items():
            if name == "stringUnit":
                yield child
            else:
                yield from units(child)


def check(keys, catalog):
    errors = []
    strings = catalog.get("strings", {})
    for key in sorted(set(keys) - set(strings)):
        errors.append(f"missing key {key!r} ({keys[key][0]})")
    for key in sorted(set(strings) - set(keys)):
        errors.append(f"unused key {key!r}")
    for key in sorted(set(keys) & set(strings)):
        localizations = strings[key].get("localizations", {})
        if "de" not in localizations:
            errors.append(f"no German for {key!r}")
        # a `%` in a key without interpolations is only a percent sign
        wanted = placeholders(key, interpolated=any(m.group(2) for m in SPEC.finditer(key)))
        for language, localization in localizations.items():
            where = f"{language} of {key!r}"
            if any(u.get("state") != "translated" or not u.get("value") for u in units(localization)):
                errors.append(f"untranslated or empty unit in {where}")
            plural = localization.get("variations", {}).get("plural")
            nested = [s["variations"]["plural"] for s in localization.get("substitutions", {}).values()]
            if any(not {"one", "other"} <= set(forms) for forms in nested + ([plural] if plural is not None else [])):
                errors.append(f"plural without one and other in {where}")
            for name, value in variants(localization):
                if placeholders(value, interpolated=bool(wanted)) != wanted:
                    errors.append(f"placeholders differ in {where} ({name}): {value!r}")
            for name, sub in localization.get("substitutions", {}).items():
                if (sub["argNum"], sub["formatSpecifier"]) not in wanted:
                    errors.append(f"substitution {name!r} matches no argument in {where}")
                for form, unit in sub["variations"]["plural"].items():
                    if "%arg" not in unit["stringUnit"].get("value", ""):
                        errors.append(f"substitution {name!r} ({form}) has no %arg in {where}")
    return errors


def sources_in(root):
    return {str(p.relative_to(root)): p.read_text(encoding="utf-8") for p in sorted(root.rglob("*.swift"))}


def main(argv):
    keys, errors = extract(sources_in(SOURCES))
    if "--list" in argv:
        for key in sorted(keys):
            print(json.dumps(key, ensure_ascii=False), keys[key][0])
    try:
        errors += check(keys, json.loads(CATALOG.read_text(encoding="utf-8")))
    except (OSError, ValueError) as error:
        errors.append(f"cannot read {CATALOG}: {error}")
    for error in errors:
        print(error, file=sys.stderr)
    print(f"{len(keys)} keys, {len(errors)} errors")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
