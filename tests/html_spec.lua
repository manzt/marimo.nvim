local t = require("helpers")
local html = require("marimo.lib.html")

return {
  ["rendered markdown has a plain and a markdown form"] = function()
    local raw = '<span class="markdown prose"><h2>Results</h2>'
      .. '<span class="paragraph">A <strong>bold</strong> <a href="https://marimo.io">link</a>.</span>'
      .. "<ul><li>first</li><li>second</li></ul>"
      .. '<div class="language-python codehilite"><pre><code>  <span>x</span> = &quot;```&quot;</code></pre></div></span>'
    local shown = html.project("text/markdown", raw)
    assert(shown.text:find("Results\n\nA bold link.\n\n• first", 1, true), shown.text)
    t.eq('## Results\n\nA **bold** [link](<https://marimo.io>).\n\n- first\n- second\n\n````python\n  x = "```"\n````', shown.markdown)
  end,

  ["a widget is a named slot, not decoded"] = function()
    local raw = '<span class="markdown prose"><span class="paragraph">It <strong>runs\nautomatically</strong> with '
      .. '<marimo-ui-element><marimo-slider data-start="1" data-stop="22"></marimo-slider></marimo-ui-element>.</span></span>'
    local shown = html.project("text/markdown", raw)
    t.eq("It **runs automatically** with `‹Slider›`.", shown.markdown)
    t.eq("It runs automatically with ‹Slider›.", shown.text)
  end,

  ["a table element is a slot outside prose too"] = function()
    t.eq("‹Table›", html.project("text/html", '<marimo-table data-data="[1]"></marimo-table>').text)
  end,

  ["literal markdown passes through"] = function()
    local raw = "    indented code\n\n# Title\n\n`<marimo-slider>`"
    t.eq(raw, html.project("text/markdown", raw).markdown)
  end,

  ["entities, comments and scripts"] = function()
    local shown = html.project("text/html", "<p>a &amp; b &#x1F343; &lt;i&gt;</p><!-- no --><script>x<y</script><pre>1 &lt; 2</pre>")
    t.eq("a & b 🍃 <i>\n\n1 < 2", shown.text)
  end,

  ["unclosed and stray markup does not fail"] = function()
    t.eq("a < b bold", html.project("text/html", "a < b <b>bold").text)
  end,
}
