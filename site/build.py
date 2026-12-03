import pathlib, sys
here = pathlib.Path(__file__).parent
t = (here / "template.html").read_text()

# fieldsets become labelled groups (a flex fieldset lays its legend out unreliably)
groups = [("The market", "g-market"), ("The rules", "g-rules"), ("Your curator's charter", "g-you")]
for name, gid in groups:
    old = "<fieldset>\n              <legend>%s</legend>" % name
    new = '<div class="group" role="group" aria-labelledby="%s">\n              <span class="legend" id="%s">%s</span>' % (gid, gid, name)
    if old in t:
        t = t.replace(old, new)
t = t.replace("</fieldset>", "</div>")
t = t.replace(".sim-controls fieldset:first-child", ".sim-controls .group:first-child")
t = t.replace(".sim-controls fieldset", ".sim-controls .group")
t = t.replace(".sim-controls legend { float: left; width: 100%; padding: 0; margin-bottom: 2px;", ".sim-controls .legend {")
t = t.replace(" clear: both; }", " }")
assert "fieldset" not in t and "<legend" not in t

sim = (here / "sim.js").read_text()
sim = sim.replace('if (typeof module !== "undefined") module.exports = SIM;\n', "")
assert t.count("/*__SIM__*/") == 1
page = t.replace("/*__SIM__*/", sim)
(here / "charter-finance.html").write_text(page)

# the script alone, for a syntax check
start = page.index("<script>") + len("<script>")
(here / "page-script.js").write_text(page[start:page.rindex("</script>")])

# a wrapped copy for one local look: the skeleton the publisher adds
head = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"><style>:root{color-scheme:light}body{margin:0;font:14px system-ui}img{max-width:100%}[hidden]{display:none!important}</style></head><body>'
(here / "preview" ).mkdir(exist_ok=True)
(here / "preview" / "index.html").write_text(head + page + "</body></html>")
print(len(page), "bytes")
