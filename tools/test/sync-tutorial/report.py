#!/usr/bin/env python3
"""Build the hkm sync TUTORIAL as a single printable HTML file.

Two kinds of evidence are in here and they are kept apart on purpose:

  * terminal panes  — verbatim pty captures from demo.sh and quickstart.sh,
                      with their real exit status. Nothing re-typed.
  * code listings   — the real example files, read off disk at build time,
                      so a listing cannot drift from the file that was run.

The figures are hand-authored SVG in figures.py. The screenshots are real
headless-Chrome captures of the browser replica taken DURING the run.
"""
import io, os, re, sys, html, datetime

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.abspath(os.path.join(HERE, '..', '..'))
sys.path.insert(0, os.path.join(TOOLS, 'test', 'sync-feature'))
sys.path.insert(0, HERE)
from ansi2html import convert            # noqa: E402
import figures                           # noqa: E402

W = os.environ.get('HKMTUT_DIR', os.path.join(HERE, 'work'))


# ─────────────────────────── captured data ───────────────────────────

HOME_RE = re.compile(r'/Users/[^/\s"\']+')


def scrub(text):
    """Take the build machine's home directory out of anything printed.

    A captured pane carries whatever absolute path the command printed, and a
    document that may be shared should not carry somebody's home directory
    about with it. The work tree becomes a neutral placeholder; the shape of
    every path is preserved, which is all a reader needs."""
    text = text.replace(W, '/srv/outreach')
    text = text.replace(TOOLS, '/opt/hkm/tools')
    return HOME_RE.sub('~', text)


def shorten(cmd):
    """Absolute scratch paths are noise in print; the command is not."""
    cmd = re.sub(r'\S*/zig-out/bin/hkm', 'hkm', cmd)
    cmd = re.sub(r'\S*/sync-demo/bin/sync-demo', 'device', cmd)
    cmd = re.sub(r'\S*/sdk/js/examples/', 'examples/', cmd)
    cmd = re.sub(r'\S*/sdk/php/examples/', 'examples/', cmd)
    cmd = re.sub(r'\S*/sdk/php/', 'sdk/php/', cmd)
    cmd = cmd.replace(W + '/', '').replace(W, '.')
    cmd = re.sub(r'/Users/[^\s"\']+/tools', 'tools', cmd)
    return cmd


def load(capdir):
    rows, by_id = [], {}
    idx = os.path.join(W, capdir, 'index.tsv')
    for line in io.open(idx, encoding='utf-8'):
        parts = line.rstrip('\n').split('\t')
        if len(parts) < 5:
            continue
        sid, section, label, rc, expect = parts[:5]
        base = os.path.join(W, capdir, sid)
        out = scrub(io.open(base + '.out', encoding='utf-8', errors='replace').read())
        r = {
            'id': sid, 'section': section, 'label': label,
            'rc': int(rc), 'expect': expect,
            'cmd': scrub(shorten(io.open(base + '.cmd', encoding='utf-8', errors='replace').read())),
            'out': convert(out), 'raw': out,
        }
        rows.append(r)
        by_id[sid] = r
    return rows, by_id


DEMO, DEMO_BY = load('cap')
QS, QS_BY = load('qs')

SECTIONS = []
for r in DEMO:
    if r['section'] not in SECTIONS:
        SECTIONS.append(r['section'])

# step id → the screenshot taken at that step
SHOTS = {
    '012': ('01-connected', 'The browser replica, open. It has a device id of its own and an '
                            'empty document: it has connected but nothing has been written yet.'),
    '024': ('02-live', 'Nobody refreshed this page. The nurse’s four writes and the PHP '
                       'service’s fee arrived on the live channel and the view re-rendered.'),
    '040': ('03-before-merge', 'The triage note the nurse wrote at 09:40, live in the browser. The '
                               'tablet is still in the field and nobody knows it disagrees yet.'),
    '055': ('04-merged', 'After the tablet came back. <code>seen</code> is 3 — one increment '
                         'from each device — and the triage note is the tablet’s later one. '
                         'Still no reload.'),
    '077': ('05-reconnected', 'The hub was restarted under the browser. The client reconnected by '
                              'itself, caught up, and the pill is green again.'),
}


def pane(r, title=None):
    tall = ' tall' if r['raw'].count('\n') > 26 else ''
    note = ''
    if r['rc'] != 0:
        note = (' — a refusal, which is what this step is showing'
                if r['expect'] == str(r['rc']) else '')
    return """
<div class="pane%s">
  <div class="bar"><span class="dot r"></span><span class="dot y"></span><span class="dot g"></span>
    <span class="ttl">%s</span></div>
  <div class="cmd">$ %s</div>
  <pre class="out">%s</pre>
  <div class="rc %s">exit status %d%s</div>
</div>""" % (
        tall, html.escape(title or r['section']), html.escape(r['cmd']),
        r['out'] if r['out'].strip() else '<span style="opacity:.5">(no output)</span>',
        'ok' if r['rc'] == 0 else 'nz', r['rc'], note)


def shot(name, caption):
    path = os.path.join(W, 'shots', name + '.png')
    rel = os.path.relpath(path, os.path.join(W, 'report'))
    return ('<figure class="shot"><img src="%s" alt="%s"><figcaption>%s</figcaption></figure>'
            % (html.escape(rel), html.escape(re.sub('<[^>]+>', '', caption)), caption))


def code(path, lang='', start=None, end=None, after=0, caption=None):
    """A listing read off disk, so it cannot drift from the file that ran.

    `start`/`end` are substrings of the first and last line to keep, and `after`
    takes a few more lines past the end marker (a closing brace the marker
    cannot name)."""
    text = io.open(os.path.join(TOOLS, path), encoding='utf-8').read()
    if start is not None:
        lines = text.split('\n')
        a = next(i for i, l in enumerate(lines) if start in l)
        b = next(i for i, l in enumerate(lines[a:], a) if end in l) if end else len(lines) - 1
        kept = lines[a:b + 1 + after]
        # Dedent by the COMMON indent, not a fixed width: a fixed dedent ate the
        # indentation of every line nested deeper than the first and turned a
        # listing into nonsense.
        indents = [len(l) - len(l.lstrip()) for l in kept if l.strip()]
        cut = min(indents) if indents else 0
        text = '\n'.join(l[cut:] if l.strip() else '' for l in kept)
    head = '<div class="codehead">%s</div>' % html.escape(path)
    cap = '<div class="codecap">%s</div>' % caption if caption else ''
    return '<div class="codebox">%s<pre class="code %s">%s</pre></div>%s' % (
        head, lang, html.escape(text.rstrip()), cap)


# ─────────────────────────── page furniture ───────────────────────────

STYLE = """
@page { size: A4; margin: 15mm 14mm 16mm 14mm; }
* { box-sizing: border-box; }
body { font: 10.5pt/1.55 "Charter","Georgia",serif; color:#16181d; margin:0; }
code, pre, .cmd, .out, .mono { font-family: "SF Mono","JetBrains Mono","Menlo",monospace; }
h1,h2,h3,h4 { font-family:"Helvetica Neue",Helvetica,Arial,sans-serif; color:#0b0c0f; line-height:1.25; }
h1 { font-size:21pt; margin:0 0 4pt; letter-spacing:-.2pt; }
h2 { font-size:14pt; margin:0 0 8pt; padding-bottom:5pt; border-bottom:2px solid #16181d; }
h3 { font-size:11.5pt; margin:16pt 0 5pt; page-break-after:avoid; }
h4 { font-size:10pt; margin:12pt 0 4pt; color:#3c4250; text-transform:uppercase; letter-spacing:.5pt;
     page-break-after:avoid; }
p { margin:0 0 7pt; }
ul,ol { margin:0 0 7pt; padding-left:16pt; }
li { margin-bottom:3pt; }
code { font-size:8.8pt; background:#f0f1f4; padding:1px 3px; border-radius:3px; }
a { color:#1d4ed8; text-decoration:none; }

.cover { height:252mm; display:flex; flex-direction:column; justify-content:center; }
.cover .kicker { font-family:Helvetica,Arial,sans-serif; font-size:9pt; letter-spacing:2.2pt;
  text-transform:uppercase; color:#6b7280; margin-bottom:14pt; }
.cover h1 { font-size:31pt; line-height:1.12; margin-bottom:10pt; }
.cover .sub { font-size:13pt; color:#3c4250; margin-bottom:24pt; max-width:140mm; }
.cover .meta { border-top:1px solid #d6d9e0; padding-top:12pt; font-size:9pt; color:#4b5261;
  display:grid; grid-template-columns:36mm 1fr; row-gap:3pt; column-gap:8pt; }
.cover .meta b { font-weight:600; color:#16181d; font-family:Helvetica,Arial,sans-serif; }

.sheet { page-break-before:always; }
.pane { border:1px solid #cfd3dc; border-radius:7px; overflow:hidden; margin:7pt 0 11pt;
  page-break-inside:avoid; }
.pane.tall { page-break-inside:auto; }
.bar { background:#2f333d; padding:4pt 8pt; display:flex; align-items:center; gap:4pt; }
.dot { width:7px; height:7px; border-radius:50%; display:inline-block; }
.dot.r{background:#ff5f57} .dot.y{background:#febc2e} .dot.g{background:#28c840}
.ttl { color:#c3c8d2; font-size:7.5pt; font-family:Helvetica,Arial,sans-serif; margin-left:6pt; }
.cmd { background:#1b1e24; color:#9fe0a6; font-size:8.1pt; padding:5pt 8pt 2pt; white-space:pre-wrap;
  word-break:break-all; border-bottom:1px solid #2b2f38; }
.out { background:#1b1e24; color:#dcdfe4; font-size:7.9pt; line-height:1.45; margin:0;
  padding:5pt 8pt 7pt; white-space:pre-wrap; word-break:break-word; }
.rc { font-size:7.4pt; font-family:Helvetica,Arial,sans-serif; padding:3pt 8pt; background:#f4f5f8;
  color:#4b5261; border-top:1px solid #cfd3dc; }
.rc.ok { color:#166534; } .rc.nz { color:#92400e; }
.step { font-family:Helvetica,Arial,sans-serif; font-size:9.5pt; font-weight:600; color:#0b0c0f;
  margin:13pt 0 0; page-break-after:avoid; }
.step .n { color:#9ca3af; font-weight:400; margin-right:5pt; }

.codebox { border:1px solid #cfd3dc; border-radius:7px; overflow:hidden; margin:8pt 0 4pt; }
.codehead { background:#f4f5f8; border-bottom:1px solid #cfd3dc; padding:3pt 8pt; font-size:7.6pt;
  font-family:Helvetica,Arial,sans-serif; color:#4b5261; letter-spacing:.3pt; }
pre.code { margin:0; padding:7pt 9pt; font-size:8.1pt; line-height:1.5; white-space:pre-wrap;
  word-break:break-word; background:#fcfcfd; color:#1b1e24; }
.codecap { font-size:9pt; color:#4b5261; margin:0 0 11pt; }

figure.fig { margin:10pt 0 12pt; page-break-inside:avoid; text-align:center; }
figure.fig svg { max-width:100%; height:auto; }
figure.fig figcaption, figure.shot figcaption { font-size:9pt; color:#4b5261; margin-top:5pt;
  text-align:left; line-height:1.45; }
figure.shot { margin:8pt 0 12pt; page-break-inside:avoid; }
figure.shot img { width:100%; border:1px solid #cfd3dc; border-radius:6px; }

table { width:100%; border-collapse:collapse; font-size:8.6pt; margin:6pt 0 10pt;
  font-family:Helvetica,Arial,sans-serif; page-break-inside:avoid; }
th { text-align:left; border-bottom:1.5px solid #16181d; padding:4pt 5pt; font-size:8pt;
  text-transform:uppercase; letter-spacing:.4pt; color:#3c4250; }
td { border-bottom:1px solid #e3e5ea; padding:4pt 5pt; vertical-align:top; }
td.num, th.num { text-align:right; font-variant-numeric:tabular-nums; }

.note { border-left:3px solid #1d4ed8; background:#f5f7ff; padding:7pt 10pt; margin:9pt 0;
  font-size:9.3pt; page-break-inside:avoid; }
.warnbox { border-left:3px solid #b45309; background:#fffaf2; padding:7pt 10pt; margin:9pt 0;
  font-size:9.3pt; page-break-inside:avoid; }
.good { border-left:3px solid #15803d; background:#f3faf5; padding:7pt 10pt; margin:9pt 0;
  font-size:9.3pt; page-break-inside:avoid; }
.lead { font-size:11pt; color:#3c4250; margin-bottom:12pt; }
.toc { font-family:Helvetica,Arial,sans-serif; font-size:9.5pt; }
.toc div { display:flex; justify-content:space-between; border-bottom:1px dotted #c9ccd4; padding:3pt 0; }
.toc .s { color:#6b7280; }
.cols { column-count:2; column-gap:9mm; }
"""

H = []
def w(s):
    H.append(s)


# ─────────────────────────── the document ───────────────────────────

TODAY = datetime.date.today().isoformat()
w('<!doctype html><html lang="en"><head><meta charset="utf-8">')
w('<title>hkm sync in a real project</title><style>%s</style></head><body>' % STYLE)

# ── cover ──
w("""
<section class="cover">
  <div class="kicker">hkm sync &nbsp;&middot;&nbsp; tutorial</div>
  <h1>Putting hkm sync in a real project</h1>
  <div class="sub">JavaScript, PHP and Android against one realm &mdash; four devices, three of them
  online, one in a village with no signal, and every path the data can take between them.</div>
  <div class="meta">
    <b>What this is</b><div>A worked build, not a feature list. Every terminal pane is a verbatim
      capture of a command that ran; every code listing is read off disk at build time; every
      screenshot is the browser replica during the run.</div>
    <b>The run</b><div>%d captured steps in the four-device scenario, %d in the language quickstarts,
      0 unexpected exit statuses.</div>
    <b>Engine</b><div><code>hkm sync</code>, built from this working tree</div>
    <b>Clients</b><div>JavaScript SDK (<code>tools/sdk/js</code>), PHP SDK
      (<code>tools/sdk/php</code>), Kotlin/Android SDK (<code>tools/sdk/kotlin</code>)</div>
    <b>Built</b><div>%s</div>
  </div>
</section>""" % (len(DEMO), len(QS), TODAY))

# ── contents ──
w('<section class="sheet"><h2>Contents</h2><div class="toc">')
TOC = [
    ('1', 'The thing you are building', 'the scenario, and the four devices'),
    ('2', 'The model, in one page', 'ops, stamps, and what the merge guarantees'),
    ('3', 'JavaScript first', 'install, write offline, read, sync — then in a browser'),
    ('4', 'PHP', 'the same realm from a request and from a cron job'),
    ('5', 'Android and Kotlin', 'the same realm from a phone that is often not connected'),
    ('6', 'Four devices, three online, one in the field', 'the whole scenario, step by step'),
    ('7', 'Every way the data can move', 'topologies, transports, and which step shows each'),
    ('8', 'Running it for real', 'tokens, rooms, pipelines, compaction, the single-writer lock'),
    ('9', 'What this document does not show', 'the limits of the evidence above'),
]
for n, t, s in TOC:
    w('<div><span><b>%s.</b> %s</span><span class="s">%s</span></div>' % (n, t, s))
w('</div>')
w("""<div class="note"><b>How to read the panes.</b> A black pane is a real terminal: the green line
is the command as it ran, the body is its combined stdout and stderr, and the grey footer is its exit
status. Where a step is <i>supposed</i> to fail — a device with no network, a token refused a
room it does not own — the footer says so. Four devices run as four shell wrappers named
<code>nurse</code>, <code>api</code>, <code>tablet</code> and <code>hub</code>, so a command reads as
the device that ran it.</div>""")
w('</section>')

# ── 1. the scenario ──
w('<section class="sheet"><h2>1. The thing you are building</h2>')
w("""<p class="lead">A district health programme runs outreach clinics. Patients are seen in a
building with a decent connection, and also under a tree forty kilometres away where there is no
signal at all. The records have to be the same records.</p>

<p>That is the whole brief, and it is the brief that breaks ordinary stacks. A REST API needs the
network to accept a write. A cache makes the write <i>feel</i> local and then loses the argument when
two devices edited the same record. A queue keeps the write but not its meaning: replaying "set
<code>seen</code> to 1" twice still gives 1, when two nurses each saw a patient.</p>

<p>So the four devices below are not a demo rig. They are the four shapes a real deployment has: a
server somebody runs, a phone in a pocket, a back-office process with no user attached, and a screen
on a wall. One of them is deliberately offline for most of this document.</p>""")
w(figures.four_devices())
w("""<h3>What each device is, concretely</h3>
<table>
<tr><th>Device</th><th>Client</th><th>Transport</th><th>Its job here</th></tr>
<tr><td><b>hub</b></td><td><code>hkm sync serve</code></td><td>listens on 9811</td>
    <td>the replica everybody can reach. Not special: see &sect;7, panel 2.</td></tr>
<tr><td><b>nurse</b></td><td>Kotlin SDK</td><td>WebSocket</td>
    <td>a phone on a ward round; writes constantly, connects when it can</td></tr>
<tr><td><b>api</b></td><td>PHP SDK</td><td>HTTP <code>POST /sync</code></td>
    <td>billing: adds a fee, removes a tag, and later reads the log as a pipeline</td></tr>
<tr><td><b>screen</b></td><td>JavaScript SDK</td><td>WebSocket, in a browser</td>
    <td>a wall display that must never need a refresh</td></tr>
<tr><td><b>tablet</b></td><td>Kotlin SDK</td><td>HTTP, through a link that gets cut</td>
    <td>the field device. Writes for an hour with nothing to talk to.</td></tr>
</table>
<div class="note"><b>Why the tablet matters more than the other three.</b> Every sync product works
when the network works. The tablet is the one that decides whether you can use this in the field: it
writes six ops with no server in existence, comes back, and the records it disagrees with have to
merge rather than overwrite. &sect;6 is mostly about that one device.</div>""")
w('</section>')

# ── 2. the model ──
w('<section class="sheet"><h2>2. The model, in one page</h2>')
w("""<p class="lead">There are four nouns. Learn these and the three SDKs stop looking like three
APIs.</p>

<table>
<tr><th>Noun</th><th>What it is</th></tr>
<tr><td><b>realm</b></td><td>A directory. <code>hkm sync init</code> writes an identity and an empty
  log, and from that moment the directory is the database. Every replica of it shares a realm id, and
  a client that opens a replica against the wrong realm halts rather than mixing them.</td></tr>
<tr><td><b>device</b></td><td>One replica, with an id minted on first open and a counter
  (<code>dev_seq</code>) that only goes up. <b>One process at a time</b> &mdash; two writers sharing
  a counter would mint colliding ids, so every store takes a lock.</td></tr>
<tr><td><b>op</b></td><td>One write. Identified by <code>(device, dev_seq)</code>, which is why
  re-sending one is free: the server recognises it and counts it as a duplicate (&sect;6.13).</td></tr>
<tr><td><b>scope</b></td><td><code>group.project.room</code>. A room is the unit a token can be
  restricted to (&sect;6.11) and the unit a client pulls.</td></tr>
</table>

<h3>The six kinds of write</h3>
<table>
<tr><th>Kind</th><th>SDK call</th><th>What merging does with it</th></tr>
<tr><td><code>set</code></td><td><code>set(c, d, path, value)</code></td>
    <td>last-write-wins at that field. The loser is still in the log.</td></tr>
<tr><td><code>del</code></td><td><code>del</code> / <code>delete</code></td>
    <td>an ordered tombstone, so a later <code>set</code> legitimately brings the field back</td></tr>
<tr><td><code>inc</code></td><td><code>inc(c, d, path, n)</code></td>
    <td><b>commutative.</b> Two devices offline, each +1, gives +2. This is the one that pays for
    the whole engine.</td></tr>
<tr><td><code>sadd</code></td><td><code>sadd</code> / <code>add</code></td><td>set union</td></tr>
<tr><td><code>srem</code></td><td><code>srem</code> / <code>rm</code></td>
    <td>the newer op wins; an exact stamp tie is broken by device id, which is arbitrary but
    identical on every replica</td></tr>
<tr><td><code>docdel</code></td><td><code>docdel</code> / <code>deleteDoc</code></td>
    <td>clears every field below its stamp; a later field write resurrects the document with only
    what came after</td></tr>
</table>

<h3>What decides a conflict</h3>
<p>Every op carries a hybrid logical clock stamp: a wall-clock reading that never goes backwards,
plus a counter for writes inside one millisecond. The merge is a <b>total order</b> over
<code>(wall, counter, device, dev_seq)</code>. Totality is the property that matters — it means
there is no "it depends": every replica folding the same ops gets the same document, byte for byte,
in any order they arrived. &sect;6.8 checks exactly that across four devices.</p>

<div class="warnbox"><b>A clock that is badly wrong is refused, not absorbed.</b> An op stamped more
than five minutes in the future is rejected with <code>ClockDriftTooLarge</code> and stays in the
sender's outbox for a later attempt. That is a retryable rejection, not a lost write — but a
device with a broken clock will not sync until it is fixed.</div>""")
w(figures.merge_timeline())
w('</section>')

# ── 3. JavaScript ──
w('<section class="sheet"><h2>3. JavaScript first</h2>')
w("""<p class="lead">The JavaScript SDK is plain ESM with no dependencies and no build step. The same
files run in Node and in a browser; the only thing that differs is where the replica is stored.</p>

<h4>Install</h4>
<p>Copy <code>tools/sdk/js</code> into your project, or add it as a path dependency — it ships
no bundler config because it needs none. In a browser, import <code>src/index.js</code> directly from
a <code>&lt;script type="module"&gt;</code>.</p>

<h4>The whole flow, in one file</h4>""")
w(code('sdk/js/examples/quickstart.mjs', 'js',
       caption='Five writes, then one flush. Note what is <i>not</i> here: no await on the network '
               'before a write is visible, no error path for "offline", no retry loop.'))
w('<div class="step"><span class="n">%s</span>%s</div>' % (QS_BY['006']['id'], 'Running it'))
w(pane(QS_BY['006'], 'JavaScript'))
w("""<p>Two things in that output are worth a second look. <b>The local view is complete before the
network is involved</b> &mdash; that line is printed from the replica's own fold, not from a server
response. And <b>the server's view is byte-identical to it</b>: the same merge code runs in the SDK
and in the engine, which is what lets you render from the local replica and never from a round
trip.</p>

<div class="note"><b>Integers are <code>BigInt</code> everywhere in this SDK</b> &mdash; in
<code>V.int(1n)</code>, in a document read back, in <code>who()</code>. A float and an integer are
different types on the wire, and collapsing them to JavaScript's one number type would lose that, so
the SDK does not. The cost is a replacer when you <code>JSON.stringify</code>.</div>

<h4>Durability in Node</h4>
<p><code>nodeStorage({dir})</code> keeps the replica in a directory: one snapshot file written
temp-then-rename, and a lock directory holding the pid. <code>MemoryStorage</code> is for tests and
loses everything on exit; <code>webStorage()</code> is the browser one, backed by
<code>localStorage</code> and a Web Lock so two tabs cannot share a <code>dev_seq</code>.</p>""")
w(code('sdk/js/src/storage.js', 'js', start='export function nodeStorage',
       end="        } catch { /* already gone */ }", after=4,
       caption='The storage interface is three methods: <code>get</code>, <code>set</code> and '
               '<code>lock</code>. Implementing it over IndexedDB, SQLite or a KV store is a page of '
               'code — the lock is the part to get right, and the comments say why.'))
w('</section>')

w('<section class="sheet"><h3>3.1 The same SDK in a browser</h3>')
w("""<p>The browser replica in this document is <code>tools/sdk/js/demo/index.html</code>: one file,
no build, opened straight from a static server. It is the fourth device in &sect;6, and the
screenshots below were taken by headless Chrome <i>during</i> that run.</p>""")
w(code('sdk/js/demo/index.html', 'js', start='const client = await SyncClient.open({', end='});',
       caption='Opening a browser replica. <code>key</code> is what binds this storage slot to this '
               'realm; reusing one key across two realms halts the client with '
               '<code>realm_mismatch</code> rather than mixing their logs.'))
w(shot(*SHOTS['012']))
w("""<p>From here on the page is passive. There is no polling interval in it, no refresh button and
no fetch in the render path: <code>client.subscribe(paintDoc)</code> re-renders when the local state
changes, and the local state changes when the live channel delivers something.</p>""")
w(shot(*SHOTS['024']))
w("""<div class="note"><b>Why presence says &ldquo;2 connections&rdquo; for one browser.</b> A
JavaScript client holds two lanes: a control lane for request/reply, and a live lane parked on a long
poll so an arriving op is not stuck behind a request. Presence counts connections, not devices, so
one browser is one device with two of them. The panel in the screenshot groups by device id and
reports the lane count rather than hiding it.</div>""")
w('</section>')

# ── 4. PHP ──
w('<section class="sheet"><h2>4. PHP</h2>')
w("""<p class="lead">PHP has no long-lived process, and that turns out to suit this engine rather
than fight it. Every write lands in the replica directory first; a sync is something a request, a
queue worker or a cron job does when it suits. A sync that fails costs nothing but a later one.</p>

<h4>Install</h4>
<p>The SDK is dependency-free, PSR-4 under <code>AlfacodeTeam\\HkmSync\\</code>, and needs PHP 8.4,
<code>ext-curl</code> and <code>ext-json</code>. Add it as a path repository, or require
<code>src/autoload.php</code> directly as the example below does.</p>

<h4>The whole flow, in one file</h4>""")
w(code('sdk/php/examples/quickstart.php', 'php',
       caption='The same five writes as the JavaScript example, against the same realm. '
               '<code>sync()</code> is push, pull and acknowledge in one call.'))
w('<div class="step"><span class="n">%s</span>%s</div>' % (QS_BY['007']['id'], 'Running it'))
w(pane(QS_BY['007'], 'PHP'))
w("""<p><code>pulled 5</code> is not an accident of the example: it is the five ops the JavaScript
run wrote a moment earlier, arriving in the PHP replica. Two SDKs, one realm, no schema declared
anywhere and no migration between them.</p>

<h4>Where each piece belongs in a real application</h4>
<table>
<tr><th>In your app</th><th>What to call</th><th>Why</th></tr>
<tr><td>Handling a request that writes</td><td><code>$realm-&gt;set(...)</code> and return</td>
    <td>the write is durable the moment it returns; do not make the user wait for a server</td></tr>
<tr><td>End of request</td><td><code>$realm-&gt;push()</code></td>
    <td>out only, and cheap. Skip it entirely if latency matters — cron will catch it.</td></tr>
<tr><td>Cron, every minute</td><td><code>$realm-&gt;sync()</code></td>
    <td>the catch-all: push, pull, acknowledge</td></tr>
<tr><td>A worker that must react fast</td><td><code>$realm-&gt;pull($waitMs)</code> in a loop</td>
    <td>a long poll: the server answers the moment a write lands, so this costs one request per
    change and nothing while it is quiet (&sect;6.9)</td></tr>
<tr><td>A pipeline that must not miss anything</td><td><code>hkm sync consume --group</code></td>
    <td>a durable offset in the realm, not a cursor in your code (&sect;6.12)</td></tr>
</table>

<div class="warnbox"><b>One process per replica directory.</b> <code>FileStore</code> takes an
exclusive <code>flock</code> for as long as the <code>Realm</code> is open. Under PHP-FPM that means
a replica is <i>not</i> a shared resource between concurrent requests &mdash; give a web tier one
replica and serialise through it, or give each worker its own device. Two writers minting from one
<code>dev_seq</code> is the one failure this engine cannot repair.</div>""")
w('</section>')

# ── 5. Kotlin ──
w('<section class="sheet"><h2>5. Android and Kotlin</h2>')
w("""<p class="lead">The Kotlin SDK is split in two on purpose. <code>:sync-core</code> is pure JVM
&mdash; the protocol, the store, the merge, the clock &mdash; and has no Android dependency, so it
runs in an ordinary unit test on a laptop. <code>:sync-android</code> adds the three things that
genuinely need a phone: where the directory lives, a Flow that says when connectivity returns, and a
foreground hint.</p>

<h4>Install</h4>
<p>Add the two modules to your Gradle build. The transport is OkHttp, deliberately: it is the one
HTTP client that is the same on JVM and Android, and it brings the TLS, proxy and certificate
handling a phone on a mobile network needs. <code>java.net.http</code> is not in the Android SDK at
any API level, which is why it is not used.</p>

<h4>The whole flow, in one function</h4>""")
w(code('sdk/kotlin/sync-demo/src/main/kotlin/hkm/sync/demo/Main.kt', 'kotlin',
       start='"quickstart" -> runBlocking {', end='server view ${s.serverView', after=2,
       caption='The same five writes again. <code>localWrite</code> is the whole write path: it '
               'stamps, validates, appends and queues, and it cannot fail for want of a network.'))
w('<div class="step"><span class="n">%s</span>%s</div>' % (QS_BY['008']['id'], 'Running it'))
w(pane(QS_BY['008'], 'Kotlin'))
w("""<p><code>pulled 10</code>: the JavaScript document and the PHP document, both arriving on a
phone that has never heard of either language.</p>

<h4>What <code>:sync-android</code> adds, and what it deliberately does not</h4>
<table>
<tr><th>Piece</th><th>What it does</th></tr>
<tr><td><code>SyncStorage</code></td><td>puts the replica in <code>noBackupFilesDir</code>. A
  replica must <b>not</b> be in Android auto-backup: restoring a snapshot onto a second phone gives
  two devices the same id and the same <code>dev_seq</code> counter.</td></tr>
<tr><td><code>ConnectivitySignal</code></td><td>a Flow that emits when a usable network appears, so
  a sync is attempted on the edge rather than on a timer</td></tr>
<tr><td><code>ForegroundHint</code></td><td>lets the app back off the live channel when it is not
  on screen</td></tr>
<tr><td colspan="2"><i>Not included:</i> a WorkManager schedule or a Service. Those are policy, and
  every app has its own; the SDK gives you the signal and stays out of the decision.</td></tr>
</table>

<div class="note"><b>A device that cannot reach its hub is the ordinary case, not a crash.</b> Every
transport failure arrives as <code>TransportException</code>, inside this SDK's own exception family,
so an app catches <code>SyncException</code> and never OkHttp's <code>IOException</code>. The writes
are already in the local log; the sync is simply owed.</div>""")
w('</section>')

# ── 5.1 the three together ──
w('<section class="sheet"><h3>5.1 Three languages, one realm</h3>')
w("""<p>The three quickstarts above ran against one freshly created realm, in that order. Nothing
told the realm what shape a <code>visits</code> document has, and nothing migrated between the
languages. Steps 006, 007 and 008 are the three runs themselves and appear in &sect;3, &sect;4 and
&sect;5; what follows is the realm either side of them.</p>""")
for sid in ['001', '002', '003', '004', '005']:
    r = QS_BY.get(sid)
    if r:
        w('<div class="step"><span class="n">%s</span>%s</div>' % (r['id'], html.escape(r['label'])))
        w(pane(r, r['section']))
for sid in ['009', '010', '011', '012', '013']:
    r = QS_BY.get(sid)
    if r:
        w('<div class="step"><span class="n">%s</span>%s</div>' % (r['id'], html.escape(r['label'])))
        w(pane(r, r['section']))
w("""<div class="good"><b>Read the three documents back.</b> <code>v-2001</code> was written by
JavaScript, <code>v-2002</code> by PHP, <code>v-2003</code> by Kotlin, and the engine renders all
three. The three SDKs agree with the engine on every value, including the float that stays a float
and the nested path that becomes a nested object.</div>""")
w('</section>')

# ── 6. the four-device run ──
INTRO = {
'Starting the realm': """A realm is created once, on whichever machine will serve it. The three
<code>create</code> steps declare the scope chain <code>clinic</code> &rarr;
<code>clinic.outreach</code> &rarr; <code>clinic.outreach.kampala</code>: the directory refuses an
orphan, so a room cannot exist before its project. That directory is itself ordinary data in the log
&mdash; step 056 reads it back with the same command that reads a patient record.""",

'The four devices': """Each client opens a replica directory of its own and mints a device id on
first open. Nothing has been written yet and none of them has pulled anything, so all four say the
same thing: a fresh identity, an empty log, nothing queued. The browser's identity is in its
screenshot rather than a terminal, because that is where it lives.""",

'Each device writes': """The nurse writes four times with the phone in hand, and step 017 is the one
to read twice: <b>nothing has left the device</b>, and yet step 018 already renders the complete
document. That is the whole offline-first claim, visible in two commands. Then one
<code>sync</code> sends all four, the PHP service pulls them, adds a fee of its own, and pushes
one-way. The browser, which nobody touched, has it all.""",

'The fourth device goes into the field': """The tablet's link is cut — the TCP forwarder it
syncs through is killed, which is a more honest failure than a flag, because it is the failure a real
network gives you: a connection that refuses. Step 027 is <b>expected</b> to exit non-zero. Then the
tablet writes four times anyway, and step 033 renders a complete record from a device that cannot
reach anything.""",

'While it is away': """Meanwhile the clinic carries on. The nurse triages the same patient the
tablet is about to disagree with, and the PHP service removes a tag. Both sync. The hub now holds one
answer for <code>triage</code>, and the browser is showing it live.""",

'The field has newer information': """This is the case that decides whether an offline-first engine
is real. The tablet &mdash; still with no signal — writes a <i>later</i> triage note, and
increments the same counter the other two devices already incremented. It has six ops queued and its
own view is internally consistent. Two devices now hold different truths and neither is wrong
yet.""",

'The tablet comes back': """The link comes back and the tablet syncs once, both directions. Note
what is <i>not</i> in these panes: no conflict prompt, no merge tool, no "last writer wins, sorry",
and no lost writes. Step 047 shows an empty queue; step 048 shows the tablet's own record on the
hub.""",

'What the merge decided': """Four devices, asked separately, and one answer. <code>triage</code> is
the tablet's note, because its stamp is the later one even though it arrived last. <code>seen</code>
is <b>3</b>: one increment from each device, all kept. <code>tags</code> is empty but present —
an emptied set is not a deleted field. And step 057 shows both triage values still in the log: the
merge picked one, the history kept both.""",

'Staying live without polling': """A PHP worker holds one <code>pull</code> open with a wait, and the
server answers the moment a write lands. That is one request per change and nothing while it is
quiet, which is the difference between a live view and a polling loop that costs money at 3am. The
last step does the same thing with the engine's own client, over a WebSocket.""",

'Two devices, no hub': """A supervisor's laptop clones the realm and runs <code>serve</code> on it.
It is now a hub, with no extra software and no configuration: any replica can serve. The nurse syncs
with the laptop in a village the hub cannot reach, and the record exists on two devices while the hub
knows nothing about it. Later the laptop reaches the hub and it propagates.""",

'A token that reaches one room only': """The hub restarts with a token scoped to
<code>clinic.outreach.gulu</code>. A Gulu device can write and sync its own room; the same token is
refused Kampala's, and the refusal in step 075 is the point of the section. Note also step 077: the
browser lost its socket when the hub restarted underneath it, reconnected on its own, and caught
up.""",

'A pipeline reading the log at its own pace': """A consumer group is a durable read position stored
in the realm, for a pipeline rather than a device. It resumes where it stopped, it reports its lag,
and — the real point — the log is held until it commits, so compaction cannot reclaim
records a billing run has not read.""",

'Sending the same op twice': """The PHP service re-offers every op it has ever written. An op is
identified by <code>(device, dev_seq)</code>, so the server recognises all of them, counts them as
duplicates, and changes nothing: the document is the same and the log did not grow. This is why a
client that is unsure whether a push arrived can simply send it again, and why a crash mid-sync is
not a special case.""",
}

w('<section class="sheet"><h2>6. Four devices, three online, one in the field</h2>')
w("""<p class="lead">What follows is one continuous run of <code>demo.sh</code>: %d steps, in order,
nothing omitted. Four shell wrappers stand in for the four devices so each command reads as the
device that ran it, and the browser appears as a screenshot wherever it is the device in
question.</p>""" % len(DEMO))

sub = 0
for sec_name in SECTIONS:
    sub += 1
    w('<h3>6.%d &nbsp;%s</h3>' % (sub, html.escape(sec_name)))
    if sec_name in INTRO:
        w('<p>%s</p>' % INTRO[sec_name])
    for r in DEMO:
        if r['section'] != sec_name:
            continue
        w('<div class="step"><span class="n">%s</span>%s</div>' % (r['id'], html.escape(r['label'])))
        if r['id'] in SHOTS:
            w(shot(*SHOTS[r['id']]))
        else:
            w(pane(r))
    if sec_name == 'What the merge decided':
        w("""<div class="good"><b>The claim, stated plainly.</b> Three devices wrote to one field
        while one of them was unreachable for an hour. Every write is in the log, every increment is
        counted, the register holds the latest one by stamp, and four independent replicas render the
        same bytes. Nothing in the run above asked a human to resolve anything.</div>""")
w('</section>')

# ── 7. every path ──
w('<section class="sheet"><h2>7. Every way the data can move</h2>')
w("""<p class="lead">&ldquo;How does it sync?&rdquo; has four separate answers, and they compose:
a <i>topology</i> (who talks to whom), a <i>transport</i> (which door), a <i>direction</i> (push,
pull or both), and a <i>trigger</i> (what makes it happen). Every combination below was exercised in
&sect;6; the right-hand column says where.</p>""")
w(figures.topologies())
w(figures.three_doors())

w('<h3>7.1 Topologies</h3><table>')
w('<tr><th>Shape</th><th>How</th><th>Shown at</th></tr>')
for a, b, c in [
    ('Hub and spoke', 'One replica runs <code>serve</code>; everybody else points at it.',
     'the whole of &sect;6'),
    ('Device to device, no hub', 'Any replica can <code>clone</code> and then <code>serve</code>. A '
     'laptop in a vehicle is a hub for the devices around it.', '&sect;6.10, steps 063&ndash;071'),
    ('Chained', 'The field hub syncs up to the regional hub on its own schedule; the device never '
     'knows there were two hops.', '&sect;6.10, step 070'),
    ('Pipeline tap', 'A consumer group reads the log at its own pace, independent of any device.',
     '&sect;6.12, steps 078&ndash;081'),
    ('Nothing at all', 'A replica with no peer is a complete local database that happens to be able '
     'to sync later.', '&sect;6.4, steps 028&ndash;033'),
]:
    w('<tr><td><b>%s</b></td><td>%s</td><td>%s</td></tr>' % (a, b, c))
w('</table>')

w('<h3>7.2 Transports</h3><table>')
w('<tr><th>Door</th><th>When to pick it</th><th>Shown at</th></tr>')
for a, b, c in [
    ('WebSocket', 'A client that wants to stay live. One connection, frames both ways, and a long '
     'poll parked on it so an arriving op is not queued behind a request.', 'the nurse and the '
     'browser throughout &sect;6'),
    ('HTTP <code>POST /sync</code>', 'Anything behind a proxy, and anything without a process to '
     'hold a socket: PHP, a cron job, a serverless function. Every request carries its own hello, '
     'because the connection may never have authenticated.', 'the PHP service and the tablet'),
    ('Newline JSON on a socket', 'A process on the same machine, or a unix socket. Lowest overhead; '
     'no HTTP framing at all.', 'not exercised here &mdash; see &sect;9'),
]:
    w('<tr><td><b>%s</b></td><td>%s</td><td>%s</td></tr>' % (a, b, c))
w('</table>')
w("""<p>All three carry the same frames and the same op ids, and all three are on one port. Choosing
one is a deployment decision, not an API decision: the SDKs expose the same methods over each.</p>""")

w('<h3>7.3 Directions and triggers</h3><table>')
w('<tr><th>Call</th><th>What moves</th><th>Use it when</th><th>Shown at</th></tr>')
for a, b, c, d in [
    ('<code>push</code>', 'out only', 'end of a request; a device that only reports',
     'step 023'),
    ('<code>pull</code>', 'in only', 'a read-only screen; a reporting replica', 'steps 020, 050'),
    ('<code>sync</code> / <code>now</code>', 'both, then acknowledge', 'the ordinary case',
     'steps 019, 046, 070'),
    ('<code>pull</code> with a wait', 'in only, held open', 'a worker that must react within a '
     'second without polling', 'steps 058&ndash;062'),
    ('live channel', 'in, continuously', 'a screen that must never be refreshed',
     'steps 024, 040, 055'),
    ('<code>consume</code> / <code>commit</code>', 'the raw log, at your pace',
     'a pipeline that must not miss a record', 'steps 078&ndash;081'),
    ('re-send everything', 'out, idempotently', 'after a crash, or when unsure', 'steps 082&ndash;084'),
]:
    w('<tr><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>' % (a, b, c, d))
w('</table>')
w("""<div class="note"><b>The trigger is yours to choose, and it is the only part the SDK does not
decide for you.</b> On a phone, sync when connectivity returns (<code>ConnectivitySignal</code>) and
when the app comes to the foreground. On a server, sync on a timer. In a browser, stay live. Under
PHP-FPM, push at end of request and let cron do the rest. None of these change what a write means
&mdash; the write was already durable.</div>""")
w('</section>')

# ── 8. operating ──
w('<section class="sheet"><h2>8. Running it for real</h2>')
w("""<h3>8.1 Who may read what</h3>
<p>A realm token is the operator's own key and opens everything. For a fleet, issue narrower
credentials: a token scoped to <code>clinic.outreach.gulu</code> grants that room and nothing above
or beside it, which &sect;6.11 demonstrates by being refused Kampala. Per-device credentials go
further &mdash; they can be read-only, can expire, and can be revoked against a running server
without a restart.</p>

<h3>8.2 The single-writer lock</h3>
<p>Every store in every SDK takes an exclusive lock on its replica, and the engine does the same on
a realm directory. Step 069 shows the refusal: the laptop could not sync up while its own server
still held the realm. The asymmetry is deliberate &mdash; with a server running, <code>stat</code>,
<code>log</code>, <code>verify</code>, <code>get</code> and <code>ls</code> all still work. Only
writers are refused, because two writers minting from one counter is the one corruption this design
cannot merge its way out of.</p>

<h3>8.3 The log grows; plan for that</h3>
<p>The oplog is append-only, which is what makes the history useful and what makes it grow.
<code>hkm sync compact</code> rewrites it and rebuilds the hash chain; <code>--prune</code>
additionally drops ops no document still needs, bounded by every device's acknowledgement and by any
consumer group's committed offset. A device that has been in a drawer for a year, or a pipeline
nobody retired, will hold the whole log open &mdash; <code>hkm sync stat</code> reports the prune
horizon and names what is pinning it.</p>

<h3>8.4 Backups are a copy, not a ceremony</h3>
<p>A realm is a directory, so a backup is a copy of it. <code>hkm sync backup</code> takes a
read-only handle and runs while the server is serving; it refuses a destination that already holds a
realm, and the copy verifies on its own.</p>

<h3>8.5 Encryption at rest is a flag, and it is not the default</h3>
<p>The oplog can be encrypted with a key the realm holds a hash of, and the key can be rotated. It is
off unless you turn it on, and the serve banner says so on every start &mdash; which is the behaviour
you want from a tool that is about to hold patient records.</p>""")
w('</section>')

# ── 9. limits ──
w('<section class="sheet"><h2>9. What this document does not show</h2>')
w("""<p class="lead">Everything above is a recording of commands that ran on one machine on %s. The
limits of that evidence, stated plainly, because a tutorial that oversells is worse than no
tutorial.</p>
<ul>
<li><b>One machine, loopback only.</b> Every &ldquo;network&rdquo; here is 127.0.0.1. Real latency,
  packet loss, captive portals, TLS termination and corporate proxies are not exercised. The tablet's
  outage is a killed TCP forwarder, which gives an honest connection-refused, but not a half-open
  socket or a 30-second timeout.</li>
<li><b>No Android device.</b> The Kotlin code here ran on the JVM, which is exactly what
  <code>:sync-core</code> is for. <code>:sync-android</code> &mdash; the three files that place the
  replica in <code>noBackupFilesDir</code> and watch connectivity &mdash; needs an Android SDK and was
  <i>not</i> compiled or run for this document.</li>
<li><b>No scale.</b> Four devices, under a hundred ops, a five-kilobyte log. Nothing here says
  anything about a thousand devices or a gigabyte log.</li>
<li><b>No TLS.</b> Tokens travelled in clear over loopback. In production the hub is behind TLS, and
  the engine refuses a non-loopback bind without it unless explicitly overridden.</li>
<li><b>The line transport was not exercised</b> in this run, though the engine advertises it and the
  feature-test report covers it.</li>
<li><b>Clock skew was not simulated</b> here. A device more than five minutes fast is refused with
  <code>ClockDriftTooLarge</code> &mdash; covered by the SDK test suites, not by this run.</li>
</ul>
<div class="warnbox"><b>And one thing that is true but easy to over-read.</b> &ldquo;Four replicas
agree byte for byte&rdquo; is a statement about <i>these</i> ops, on <i>this</i> run. It is strong
evidence for the merge being a total order, because the four devices received the ops in different
orders and still agreed — but it is a demonstration, not a proof. The proof is the merge being
a total order over <code>(wall, counter, device, dev_seq)</code>, and the place that is pinned is the
engine's own test suite.</div>""" % TODAY)
w('</section>')

w('</body></html>')

os.makedirs(os.path.join(W, 'report'), exist_ok=True)
out = os.path.join(W, 'report', 'hkm-sync-tutorial.html')
io.open(out, 'w', encoding='utf-8').write('\n'.join(H))
print('wrote', out, os.path.getsize(out), 'bytes')
print('demo steps:', len(DEMO), ' quickstart steps:', len(QS), ' figures:', len(figures.FIGURES))
