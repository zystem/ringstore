## Label selectors (selector.nim): the forms Kubernetes writes, what matches,
## and what is refused. Results: build/t_selector.xml (JUnit).

import std/[streams, unittest]
import ringstore/selector

let junit = newJUnitOutputFormatter(newFileStream("build/t_selector.xml", fmWrite))
addOutputFormatter(junit)

const web = "app=web\ntier=frontend\nversion=v2\n"
const bare = "app=db\n"
const none = ""

proc m(sel, labels: string): bool = parseSelector(sel).matches(labels)

suite "selector":
  test "an empty selector matches everything":
    check m("", web) and m("", none) and m("  ", bare)

  test "equality, with = and ==":
    check m("app=web", web) and m("app==web", web)
    check not m("app=db", web) and not m("app=web", none) and not m("app=web", bare)
    check m("app = web", web)                   # spaces around the operator

  test "inequality is true for a label that is absent":
    check m("app!=db", web) and m("tier!=backend", web)
    check not m("app!=web", web)
    check m("missing!=x", web) and m("app!=x", none)

  test "exists and does not exist":
    check m("app", web) and not m("app", none) and not m("tier", bare)
    check m("!tier", bare) and not m("!app", bare) and m("!anything", none)

  test "in and notin, with and without a space before the parenthesis":
    check m("app in (web,db)", web) and m("app in (web, db)", web) and m("app in(web,db)", web)
    check not m("app in (x,y)", web) and not m("app in (web)", none)
    check m("app notin (x,y)", web) and m("app notin(x,y)", web) and not m("app notin (web,db)", web)
    check m("absent notin (x)", web)

  test "requirements are joined by commas; the commas inside parentheses do not split":
    check m("app=web,tier=frontend", web)
    check not m("app=web,tier=backend", web)
    check m("app in (web,db),version=v2,!debug", web)
    check m("app=web, tier in (frontend,backend)", web)

  test "a key is matched whole, not as a prefix or a suffix":
    check not m("pp=web", web) and not m("app=we", web)
    check not m("tie", "tier=x\n") and m("tier", "tier=x\n")
    check m("a=1", "ab=2\na=1\n") and not m("b=1", "ab=1\n")

  test "an empty value":
    check m("flag=", "flag=\n") and not m("flag=", "flag=x\n")

  test "what is not a selector is an error, with a message":
    for bad in ["app in (web", "app in web", "=web", "app=web,,tier=x", "a b", "replicas>3", "replicas<3", "!"]:
      expect ValueError:
        discard parseSelector(bad)

junit.close()
quit(if programResult == 0: 0 else: 1)
