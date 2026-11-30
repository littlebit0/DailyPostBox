import assert from "node:assert/strict";
import test from "node:test";
import { isTrackingPixel, maxElements, sanitizeHtml } from "../src/mail/safeHtml.js";

const clean = (html: string, allow = false) =>
  sanitizeHtml(html, { allowRemoteImages: allow });

test("keeps formatting and tables", () => {
  const { html } = clean(
    '<table width="100%"><tr><td colspan="2" style="color:#333;font-weight:bold">Hi <b>there</b></td></tr></table><p>a &amp; b</p>'
  );
  assert.equal(
    html,
    '<table width="100%"><tr><td colspan="2" style="color:#333;font-weight:bold">Hi <b>there</b></td></tr></table><p>a &amp; b</p>'
  );
});

test("removes script, style, iframe, forms, inputs and handlers", () => {
  const { html } = clean(
    '<script>alert(1)</script><style>@import url(http://x/a.css)</style><link rel="stylesheet" href="http://x/a.css">' +
      '<iframe src="http://x"></iframe><object data="x"></object><embed src="x"><svg onload="alert(1)"><script>1</script></svg>' +
      '<form action="http://evil"><input name="p"><button>Go</button></form>' +
      '<p onclick="alert(1)" onmouseover="x()" class="c" id="i">ok</p><b onerror=alert(1)>b</b>'
  );
  assert.equal(html, 'Go<p>ok</p><b>b</b>');
  assert.doesNotMatch(html, /script|iframe|onclick|onerror|form|input|stylesheet|@import/i);
});

test("blocks javascript:, data: and obfuscated hrefs", () => {
  const cases = [
    "javascript:alert(1)",
    " JaVaScRiPt:alert(1)",
    "java\tscript:alert(1)",
    "java&#x09;script:alert(1)",
    "&#106;avascript:alert(1)",
    "data:text/html,<script>alert(1)</script>",
    "vbscript:x",
    "file:///etc/passwd"
  ];
  for (const href of cases) {
    const { html } = clean(`<a href="${href}">x</a>`);
    assert.equal(html, "<a>x</a>", href);
  }
  assert.equal(
    clean('<a href="https://example.com/a?b=1&c=2">x</a><a href="mailto:a@b.co">m</a>').html,
    '<a href="https://example.com/a?b=1&amp;c=2">x</a><a href="mailto:a@b.co">m</a>'
  );
});

test("strips dangerous css", () => {
  const { html } = clean(
    '<div style="background:url(http://x/t.png);color:red;position:fixed;width:expression(alert(1));background-color:red;font-family:\\75rl(x)">x</div>'
  );
  assert.equal(html, '<div style="color:red;background-color:red">x</div>');
});

test("remote images are stripped and counted by default", () => {
  const { html, remoteImageCount } = clean(
    '<img src="https://t.example/p.gif" width="1" height="1" alt="px">' +
      '<img src="http://t.example/a.png"><img src="//t.example/b.png" srcset="http://t.example/c.png 2x">' +
      '<div style="background-image:url(https://t.example/bg.png)" background="https://t.example/bg2.png">x</div>' +
      '<img src="cid:logo" alt="Logo">'
  );
  // The 1x1 image is a tracking pixel: removed without its alt, counted apart.
  assert.equal(remoteImageCount, 2);
  assert.doesNotMatch(html, /t\.example|<img|srcset|background=/);
  assert.equal(html, '<div>x</div>Logo');
});

test("tracking pixels stay removed even when remote images are allowed", () => {
  const result = clean(
    '<img src="https://news.example/logo.png" width="120" height="40">' +
      '<img src="https://t.example/o.gif" width="1" height="1">' +
      '<img src="https://t.example/x.png" style="width:1px;height:1px">' +
      '<img src="https://t.example/y.png" style="display:none">' +
      '<img src="https://us1.list-manage.com/track/open.php?u=1">' +
      '<img src="https://u1.ct.sendgrid.net/wf/open?upn=abc">' +
      '<img src="https://line.example/rule.png" width="600" height="1">',
    true
  );
  assert.equal(result.trackerCount, 5);
  assert.equal(result.remoteImageCount, 2);
  assert.match(result.html, /logo\.png/);
  assert.match(result.html, /rule\.png/);
  assert.doesNotMatch(result.html, /o\.gif|x\.png|y\.png|list-manage|sendgrid/);
});

test("isTrackingPixel leaves ordinary images alone", () => {
  assert.equal(isTrackingPixel("https://cdn.example/photo.jpg", {}), false);
  assert.equal(isTrackingPixel("https://cdn.example/photo.jpg", { width: "2", height: "2" }), true);
  assert.equal(isTrackingPixel("https://cdn.example/photo.jpg", { width: "1" }), false);
});

test("remote http(s) images survive only when explicitly allowed", () => {
  const { html, remoteImageCount } = clean(
    '<img src="https://t.example/p.png" onerror="x()"><img src="//t.example/b.png"><img src="javascript:alert(1)">',
    true
  );
  assert.equal(remoteImageCount, 2);
  assert.equal(html, '<img src="https://t.example/p.png"><img src="https://t.example/b.png">');
});

test("protocol-relative images are normalized to https once allowed", () => {
  const html = '<img src="//cdn.example/n.png">';
  assert.equal(clean(html).html, "");
  assert.equal(clean(html).remoteImageCount, 1);
  assert.equal(clean(html, true).html, '<img src="https://cdn.example/n.png">');
});

test("strips data images to alt text and does not count them as remote", () => {
  const png = "data:image/png;base64,iVBORw0KGgo=";
  const r = clean(`<img src="${png}" alt="x"><img src="data:image/svg+xml;base64,PHN2Zz4=">`);
  assert.equal(r.html, "x");
  assert.equal(r.remoteImageCount, 0);
});

test("escapes entities so decoded markup cannot reappear", () => {
  const { html } = clean("<p>&lt;script&gt;alert(1)&lt;/script&gt;</p><a title='\"><script>' href=\"https://a.co\">x</a>");
  assert.doesNotMatch(html, /<script/);
  assert.match(html, /&lt;script&gt;/);
});

test("handles broken and deeply nested input", () => {
  assert.doesNotMatch(clean("<p><b>unclosed <script>alert(1)").html, /script|alert/);
  const deep = "<div>".repeat(5000) + "x";
  assert.doesNotThrow(() => clean(deep));
});

test("keeps spaces in href path and query by encoding them, still blocks scheme obfuscation", () => {
  assert.equal(
    clean('<a href=" https://example.com/order details?id=hello world ">x</a>').html,
    '<a href="https://example.com/order%20details?id=hello%20world">x</a>'
  );
  assert.equal(
    clean('<a href="mailto:a@b.co?subject=hi there&amp;body=a b">m</a>').html,
    '<a href="mailto:a@b.co?subject=hi%20there&amp;body=a%20b">m</a>'
  );
  for (const href of ["java script:alert(1)", "javascript :alert(1)", " java\tscript:alert(1)", "java&#10;script:alert(1)", "\u0001javascript:alert(1)", "jav&#x09;ascript:alert(1)"]) {
    assert.equal(clean(`<a href="${href}">x</a>`).html, "<a>x</a>", href);
  }
});

test("returns empty html when the element budget is exceeded", () => {
  const ok = "<div>x</div>".repeat(maxElements);
  assert.match(clean(ok).html, /^<div>x<\/div>/);
  assert.equal(clean(ok + "<div>y</div>").html, "");
  assert.equal(clean("<span>a</span>".repeat(maxElements + 1)).html, "");
});

test("clamps colspan and rowspan", () => {
  assert.equal(clean('<table><tr><td colspan="99999" rowspan="0">x</td><td colspan="3">y</td></tr></table>').html,
    '<table><tr><td colspan="50" rowspan="1">x</td><td colspan="3">y</td></tr></table>');
});

test("keeps body background on a wrapper div", () => {
  assert.equal(clean('<body bgcolor="#000000"><p>x</p></body>').html,
    '<div style="background-color:#000000"><p>x</p></div>');
  assert.equal(clean('<body style="background-color:#111;color:red;background:url(x)"><p>x</p></body>').html,
    '<div style="background-color:#111;color:red"><p>x</p></div>');
  assert.equal(clean('<body bgcolor="#000" text="#fff"><p>x</p></body>').html,
    '<div style="background-color:#000;color:#fff"><p>x</p></div>');
  assert.equal(clean('<body style="color:#fff"><p>x</p></body>').html,
    '<div style="color:#fff"><p>x</p></div>');
  assert.equal(clean("<body><p>x</p></body>").html, "<p>x</p>");
});

test("returns empty html when nesting depth is exceeded", () => {
  assert.equal(clean("<div>".repeat(101) + "x" + "</div>".repeat(101)).html, "");
  assert.match(clean("<div>".repeat(50) + "x" + "</div>".repeat(50)).html, /x/);
});

test("drops non-numeric or absurd width/height", () => {
  const r = sanitizeHtml(
    '<table width="100%"><tr><td width="Infinity" height="99999999">x</td></tr></table><img src="https://e.com/a.png" width="120" height="NaN">',
    { allowRemoteImages: true }
  );
  assert.match(r.html, /<table width="100%">/);
  assert.doesNotMatch(r.html, /Infinity|99999999|NaN/);
  assert.match(r.html, /width="120"/);
});

test("style attributes are capped in length and declaration count", () => {
  const { html } = clean(`<div style="${"color:red;".repeat(180000)}"><i>x</i></div>`);
  const style = /style="([^"]*)"/.exec(html)?.[1] ?? "";
  assert.ok(style.length <= 1024);
  assert.ok(style.split(";").length <= 32);
});

test("isTrackingPixel treats unitless 0 size in style as a pixel", () => {
  assert.equal(isTrackingPixel("https://cdn.example/a.gif", { style: "width:0;height:0" }), true);
  assert.equal(isTrackingPixel("https://cdn.example/a.gif", { style: "width: 0 ; height: 1px !important" }), true);
  assert.equal(isTrackingPixel("https://cdn.example/a.gif", { style: "width:1;height:1" }), false);
});

test("isTrackingPixel treats opacity:0 !important as hidden", () => {
  assert.equal(isTrackingPixel("https://cdn.example/a.gif", { style: "opacity:0!important" }), true);
  assert.equal(isTrackingPixel("https://cdn.example/a.gif", { style: "opacity: 0 !important;" }), true);
});

test("isTrackingPixel uses inline CSS size before the HTML attributes", () => {
  assert.equal(isTrackingPixel("https://cdn.example/a.gif",
    { width: "600", height: "400", style: "width:1px;height:1px" }), true);
  assert.equal(isTrackingPixel("https://cdn.example/a.gif",
    { width: "1", height: "1", style: "width:600px;height:400px" }), false);
});
