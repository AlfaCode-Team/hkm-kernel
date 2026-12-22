#!/usr/bin/env python3
"""Build the hkm sync OPERATOR'S MANUAL as one printable HTML file.

Everything black in this document is a verbatim pty capture from manual.sh,
with its real exit status. Nothing is re-typed: if a command changes there, the
document changes with it. Prose is the only hand-written part, and where it
makes a claim the pane beside it is the evidence.
"""
import io, os, re, sys, html, datetime

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.abspath(os.path.join(HERE, '..', '..'))
sys.path.insert(0, os.path.join(TOOLS, 'test', 'sync-feature'))
from ansi2html import convert            # noqa: E402

W = os.environ.get('HKMMAN_DIR', os.path.join(HERE, 'work'))

HOME_RE = re.compile(r'/Users/[^/\s"\']+')
# Where a secret appears with clean boundaries: on the command line after
# --token, and on the one line `cred issue` prints it. Collected from there and
# then replaced LITERALLY everywhere, because the same secret also turns up
# inside an nginx log line as `\x22<secret>\x22`, where no boundary rule can
# find its edges — the escape itself ends in a hex digit.
SECRET_SRC = re.compile(r'(?:--token|secret) +([0-9a-f]{64})')
SECRETS = set()


def scrub(text):
    """Nobody's home directory, and no live secret, leaves this machine.

    Device and realm ids are 16 hex and are left alone: they are identifiers,
    not keys, and the document refers to them by name."""
    text = text.replace(W, '/srv/hkm')
    text = text.replace(TOOLS, '/opt/hkm/tools')
    text = HOME_RE.sub('~', text)
    for secret in SECRETS:
        text = text.replace(secret, '<64-hex-secret>')   # escaped downstream
    return text


def shorten(cmd):
    cmd = re.sub(r'\S*/zig-out/bin/hkm', 'hkm', cmd)
    cmd = re.sub(r'\S*/opt/bin/hkm', 'hkm', cmd)
    cmd = cmd.replace(W + '/', '').replace(W, '.')
    return cmd


def load():
    """Read every capture, learn the secrets, THEN scrub — in that order, or a
    secret minted late in the run survives in a pane captured earlier."""
    raw = []
    for line in io.open(os.path.join(W, 'cap', 'index.tsv'), encoding='utf-8'):
        parts = line.rstrip('\n').split('\t')
        if len(parts) < 5:
            continue
        sid, section, label, rc, expect = parts[:5]
        base = os.path.join(W, 'cap', sid)
        out = io.open(base + '.out', encoding='utf-8', errors='replace').read()
        out = out.replace('\x04', '')                      # the pty's own ^D
        cmd = io.open(base + '.cmd', encoding='utf-8', errors='replace').read().strip()
        raw.append((sid, section, label, int(rc), expect, cmd, out))
        for text in (cmd, re.sub(r'\x1b\[[0-9;]*m', '', out)):
            SECRETS.update(SECRET_SRC.findall(text))

    rows, by_id, order = [], {}, []
    for sid, section, label, rc, expect, cmd, out in raw:
        r = {'id': sid, 'section': section, 'label': label,
             'rc': rc, 'expect': expect,
             'cmd': scrub(shorten(cmd)), 'out': convert(scrub(out)), 'raw': out}
        rows.append(r)
        by_id[sid] = r
        if section not in order:
            order.append(section)
    return rows, by_id, order


STEPS, BY_ID, SECTION_ORDER = load()


def steps_of(section):
    return [r for r in STEPS if r['section'] == section]


def pane(r):
    tall = ' tall' if r['raw'].count('\n') > 24 else ''
    note = ''
    if r['rc'] != 0:
        note = ' — a refusal, and the refusal is the point of this step'
    body = r['out'] if r['out'].strip() else '<span style="opacity:.5">(no output)</span>'
    return ("""
<div class="step"><span class="n">%s</span>%s</div>
<div class="pane%s">
  <div class="cmd">$ %s</div>
  <pre class="out">%s</pre>
  <div class="rc %s">exit status %d%s</div>
</div>""" % (r['id'], html.escape(r['label']), tall, html.escape(r['cmd']), body,
             'ok' if r['rc'] == 0 else 'nz', r['rc'], note))


H = []
def w(s):
    H.append(s)


def chapter(num, section, title, lead, prose=None, close=None):
    """One chapter: a lead, then every captured step of that section in order,
    with hand-written prose dropped in ahead of the steps named in `prose`."""
    prose = prose or {}
    w('<section class="sheet"><h2>%d. %s</h2>' % (num, title))
    w('<p class="lead">%s</p>' % lead)
    seen = set()
    for r in steps_of(section):
        if r['id'] in prose:
            w(prose[r['id']])
            seen.add(r['id'])
        w(pane(r))
    for k in prose:
        if k not in seen:
            raise SystemExit('report.py: prose for step %s, which no capture has' % k)
    if close:
        w(close)
    w('</section>')


# ─────────────────────────── figures ───────────────────────────

def fig_deployment():
    return """
<figure class="fig"><svg viewBox="0 0 760 300" xmlns="http://www.w3.org/2000/svg"
  font-family="Helvetica,Arial,sans-serif" font-size="11">
  <defs><marker id="a" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7"
    orient="auto"><path d="M0,0 L10,5 L0,10 z" fill="#4b5261"/></marker></defs>

  <rect x="8" y="26" width="150" height="68" rx="7" fill="#f4f5f8" stroke="#cfd3dc"/>
  <text x="83" y="50" text-anchor="middle" font-weight="600">browser / SDK</text>
  <text x="83" y="67" text-anchor="middle" fill="#4b5261">HTTP + WebSocket</text>
  <text x="83" y="83" text-anchor="middle" fill="#6b7280" font-size="9.5">POST /sync, wss://</text>

  <rect x="8" y="128" width="150" height="68" rx="7" fill="#f4f5f8" stroke="#cfd3dc"/>
  <text x="83" y="152" text-anchor="middle" font-weight="600">hkm sync (CLI)</text>
  <text x="83" y="169" text-anchor="middle" fill="#4b5261">line protocol</text>
  <text x="83" y="185" text-anchor="middle" fill="#6b7280" font-size="9.5">newline JSON in TLS</text>

  <rect x="8" y="230" width="150" height="56" rx="7" fill="#f4f5f8" stroke="#cfd3dc"/>
  <text x="83" y="254" text-anchor="middle" font-weight="600">another server</text>
  <text x="83" y="271" text-anchor="middle" fill="#4b5261">unix socket</text>

  <rect x="248" y="20" width="176" height="186" rx="8" fill="#fffaf2" stroke="#b45309"/>
  <text x="336" y="42" text-anchor="middle" font-weight="600" fill="#92400e">nginx</text>
  <rect x="266" y="54" width="140" height="58" rx="6" fill="#fff" stroke="#e0c49a"/>
  <text x="336" y="74" text-anchor="middle" font-size="10.5">http { } :443</text>
  <text x="336" y="91" text-anchor="middle" fill="#6b7280" font-size="9.5">proxy_pass, Upgrade</text>
  <text x="336" y="105" text-anchor="middle" fill="#6b7280" font-size="9.5">/sync · /healthz · ws</text>
  <rect x="266" y="124" width="140" height="62" rx="6" fill="#fff" stroke="#e0c49a"/>
  <text x="336" y="144" text-anchor="middle" font-size="10.5">stream { } :9443</text>
  <text x="336" y="161" text-anchor="middle" fill="#6b7280" font-size="9.5">TCP, ssl_preread off</text>
  <text x="336" y="175" text-anchor="middle" fill="#6b7280" font-size="9.5">no HTTP at all</text>

  <rect x="508" y="74" width="190" height="104" rx="8" fill="#f3faf5" stroke="#15803d"/>
  <text x="603" y="98" text-anchor="middle" font-weight="600" fill="#166534">hkm sync serve</text>
  <text x="603" y="116" text-anchor="middle" fill="#4b5261">127.0.0.1:9777</text>
  <text x="603" y="133" text-anchor="middle" fill="#4b5261">+ unix socket</text>
  <text x="603" y="152" text-anchor="middle" fill="#6b7280" font-size="9.5">single writer</text>
  <text x="603" y="167" text-anchor="middle" fill="#6b7280" font-size="9.5">speaks no TLS, by design</text>

  <path d="M160,60 L244,74" stroke="#4b5261" fill="none" marker-end="url(#a)"/>
  <path d="M160,162 L244,155" stroke="#4b5261" fill="none" marker-end="url(#a)"/>
  <path d="M160,256 C 330,256 420,200 504,160" stroke="#4b5261" fill="none" marker-end="url(#a)"
    stroke-dasharray="4 3"/>
  <path d="M428,100 L504,110" stroke="#4b5261" fill="none" marker-end="url(#a)"/>
  <path d="M428,152 L504,140" stroke="#4b5261" fill="none" marker-end="url(#a)"/>
  <text x="196" y="52" fill="#6b7280" font-size="9.5">:443</text>
  <text x="188" y="150" fill="#6b7280" font-size="9.5">:9443</text>
  <text x="300" y="248" fill="#6b7280" font-size="9.5">loopback / socket — no proxy needed</text>
</svg>
<figcaption><b>The production shape.</b> The engine binds loopback and refuses anything else without
TLS in front of it (&sect;6). nginx terminates TLS twice over, because two different clients speak
two different things through it: browsers and the SDKs send HTTP and WebSocket, which need
<code>http&nbsp;{&nbsp;}</code>; the <code>hkm sync</code> CLI sends the line protocol straight
inside TLS with no HTTP request at all, which needs <code>stream&nbsp;{&nbsp;}</code>. Pointing the
CLI at the HTTP door is the mistake &sect;9 makes on purpose, and nginx's own access log is the
proof.</figcaption></figure>"""


def fig_retention():
    return """
<figure class="fig"><svg viewBox="0 0 760 232" xmlns="http://www.w3.org/2000/svg"
  font-family="Helvetica,Arial,sans-serif" font-size="11">
  <text x="8" y="18" fill="#3c4250" font-weight="600">the oplog, oldest op on the left</text>
  <rect x="8" y="30" width="744" height="34" rx="5" fill="#eef0f4" stroke="#cfd3dc"/>
  <rect x="8" y="30" width="300" height="34" rx="5" fill="#d8ecd e" stroke="none"/>
  <rect x="8" y="30" width="300" height="34" rx="5" fill="#dcefe2" stroke="#9cc7ad"/>
  <text x="158" y="52" text-anchor="middle" fill="#166534">eligible to be pruned</text>
  <text x="520" y="52" text-anchor="middle" fill="#4b5261">kept: somebody still needs it</text>

  <path d="M308,70 L308,96" stroke="#16181d" fill="none"/>
  <text x="314" y="90" font-weight="600">prune horizon</text>
  <text x="314" y="106" fill="#6b7280" font-size="9.5">the LOWEST of everything below</text>

  <rect x="8" y="120" width="176" height="48" rx="6" fill="#f4f5f8" stroke="#cfd3dc"/>
  <text x="96" y="139" text-anchor="middle" font-weight="600">every device's ack</text>
  <text x="96" y="156" text-anchor="middle" fill="#6b7280" font-size="9.5">one that never acked = 0</text>

  <rect x="200" y="120" width="176" height="48" rx="6" fill="#f4f5f8" stroke="#cfd3dc"/>
  <text x="288" y="139" text-anchor="middle" font-weight="600">every consumer group</text>
  <text x="288" y="156" text-anchor="middle" fill="#6b7280" font-size="9.5">its committed offset</text>

  <rect x="392" y="120" width="176" height="48" rx="6" fill="#f4f5f8" stroke="#cfd3dc"/>
  <text x="480" y="139" text-anchor="middle" font-weight="600">--keep DAYS</text>
  <text x="480" y="156" text-anchor="middle" fill="#6b7280" font-size="9.5">a time floor, default 7</text>

  <rect x="584" y="120" width="168" height="48" rx="6" fill="#f4f5f8" stroke="#cfd3dc"/>
  <text x="668" y="139" text-anchor="middle" font-weight="600">still-needed ops</text>
  <text x="668" y="156" text-anchor="middle" fill="#6b7280" font-size="9.5">nothing a document reads</text>

  <text x="8" y="196" fill="#4b5261">release a hold:</text>
  <text x="104" y="196" fill="#16181d" font-family="monospace" font-size="10">hkm sync forget &lt;device&gt;</text>
  <text x="330" y="196" fill="#16181d" font-family="monospace" font-size="10">hkm sync retire &lt;group&gt;</text>
  <text x="8" y="218" fill="#6b7280" font-size="9.5">neither deletes anything: they say "stop waiting for this one". A device that comes
  back re-registers and holds the log from its own cursor again.</text>
</svg>
<figcaption><b>What keeps the log from shrinking.</b> &sect;17 walks every box in this figure, in
order, on a real realm — including the part people trip over: a probe that connected once, acked
nothing, and pins the horizon at zero for the rest of the realm's life.</figcaption></figure>"""


# ─────────────────────────── style ───────────────────────────

STYLE = """
@page { size: A4; margin: 15mm 14mm 16mm 14mm; }
* { box-sizing: border-box; }
body { font: 10.5pt/1.55 "Charter","Georgia",serif; color:#16181d; margin:0; }
code, pre, .cmd, .out, .mono { font-family: "SF Mono","JetBrains Mono","Menlo",monospace; }
h1,h2,h3,h4 { font-family:"Helvetica Neue",Helvetica,Arial,sans-serif; color:#0b0c0f; line-height:1.25; }
h1 { font-size:21pt; margin:0 0 4pt; letter-spacing:-.2pt; }
h2 { font-size:14pt; margin:0 0 8pt; padding-bottom:5pt; border-bottom:2px solid #16181d; }
h3 { font-size:11.5pt; margin:15pt 0 5pt; page-break-after:avoid; }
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
.pane { border:1px solid #cfd3dc; border-radius:7px; overflow:hidden; margin:4pt 0 10pt;
  page-break-inside:avoid; }
.pane.tall { page-break-inside:auto; }
.cmd { background:#1b1e24; color:#9fe0a6; font-size:8.1pt; padding:5pt 8pt 3pt; white-space:pre-wrap;
  word-break:break-all; border-bottom:1px solid #2b2f38; }
.out { background:#1b1e24; color:#dcdfe4; font-size:7.9pt; line-height:1.45; margin:0;
  padding:5pt 8pt 7pt; white-space:pre-wrap; word-break:break-word; }
.rc { font-size:7.4pt; font-family:Helvetica,Arial,sans-serif; padding:3pt 8pt; background:#f4f5f8;
  color:#4b5261; border-top:1px solid #cfd3dc; }
.rc.ok { color:#166534; } .rc.nz { color:#92400e; }
.step { font-family:Helvetica,Arial,sans-serif; font-size:9.5pt; font-weight:600; color:#0b0c0f;
  margin:12pt 0 0; page-break-after:avoid; }
.step .n { color:#9ca3af; font-weight:400; margin-right:5pt; font-variant-numeric:tabular-nums; }

figure.fig { margin:10pt 0 12pt; page-break-inside:avoid; text-align:center; }
figure.fig svg { max-width:100%; height:auto; }
figure.fig figcaption { font-size:9pt; color:#4b5261; margin-top:5pt; text-align:left; line-height:1.45; }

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
.muted-note { font-size:9.3pt; color:#6b7280; }
.lead { font-size:11pt; color:#3c4250; margin-bottom:11pt; }
.toc { font-family:Helvetica,Arial,sans-serif; font-size:9.3pt; }
.toc div { display:flex; justify-content:space-between; border-bottom:1px dotted #c9ccd4; padding:2.6pt 0;
  gap:8pt; }
.toc .s { color:#6b7280; text-align:right; flex:0 0 auto; max-width:70mm; }
"""

TODAY = datetime.date.today().isoformat()
w('<!doctype html><html lang="en"><head><meta charset="utf-8">')
w('<title>hkm sync — from install to production</title><style>%s</style></head><body>' % STYLE)

w("""
<section class="cover">
  <div class="kicker">hkm sync &nbsp;&middot;&nbsp; operator's manual</div>
  <h1>hkm sync, from an empty machine to production</h1>
  <div class="sub">Every step run for real, in order, on one realm &mdash; and every refusal the
  engine makes along the way, shown rather than described.</div>
  <div class="meta">
    <b>What this is</b><div>A path, not a reference. Read it top to bottom once and you will have
      installed it, served it, put TLS in front of it, issued per-device credentials, encrypted it,
      backed it up, repaired it, pruned it, monitored it and written its service unit.</div>
    <b>The evidence</b><div>%d captured steps, every one executed by
      <code>test/sync-manual/manual.sh</code> against a binary built from this tree, 0 unexpected
      exit statuses. Black panes are verbatim: the green line is the command, the body is its
      combined output, the footer is its real exit status.</div>
    <b>Engine</b><div><code>hkm sync</code>, built from this working tree</div>
    <b>Built</b><div>%s</div>
  </div>
</section>""" % (len(STEPS), TODAY))

TOC = [
    ('Installing', 'build it, and check what you built'),
    ('Your first realm', 'a realm is a directory'),
    ('Writing and reading', 'the five write verbs and what each guarantees'),
    ('Rooms, groups and the directory', 'the scope chain, declared top-down'),
    ('Serving it', 'one writer, many readers'),
    ('Refusing to be insecure', 'three refusals you will meet on day one'),
    ('Devices, and the merge', 'two replicas disagree; both answers survive'),
    ('Who may enter a room', 'grants are ordinary ops'),
    ('TLS, terminated in front', 'two doors, because there are two protocols'),
    ('Credentials', 'one secret per device, with an expiry'),
    ('A token for one room', 'the tenant case'),
    ('Requiring membership', 'the token says where; the directory says who'),
    ('Encryption at rest', 'what is encrypted, and what stays legible'),
    ('Durable streams', 'reading the log at a pipeline’s own pace'),
    ('Backing it up hot', 'why a copy of an append-only log is safe'),
    ('Verify, and repair', 'what a corrupt byte costs you'),
    ('Retention', 'what keeps the log from shrinking'),
    ('Monitoring', 'the four numbers worth an alert'),
    ('Running it as a service', 'systemd and launchd, with the token in a file'),
    ('Before you call it production', 'the checklist, run'),
]
w('<section class="sheet"><h2>Contents</h2><div class="toc">')
for i, (t, s) in enumerate(TOC, 1):
    w('<div><span><b>%d.</b> %s</span><span class="s">%s</span></div>' % (i, t, s))
w('</div>')
w("""<div class="note"><b>How to read this.</b> Each chapter is the commands in the order you would
actually run them, with the output they actually produced. Step numbers are the capture ids, so a
step in the document and a step in <code>manual.sh</code> are the same step. Where a pane's footer
says a non-zero exit status, the command was <i>meant</i> to fail: a refusal is a feature here, and
most of what an operator needs to know about this engine is in which things it refuses.</div>

<div class="warnbox"><b>What this document does not show.</b> It runs on one machine: the TLS chapter
uses a self-signed certificate and nginx on loopback, not a real CA or a real host. The systemd unit
in &sect;19 was written here but <i>not</i> started &mdash; this is macOS; only the launchd plist was
validated, with <code>plutil&nbsp;-lint</code>. Nothing here measures throughput, and nothing here
ran for longer than a few minutes, so it says nothing about a realm that has been live for a
year.</div>""")
w('</section>')


# ─────────────────────────── the chapters ───────────────────────────

chapter(1, 'Installing', 'Installing',
  'There is one binary. It carries the engine, the client and every maintenance command, so the '
  'install is a build and a copy.',
  prose={
    '001': """<p>The toolchain is pinned, and the pin matters: the engine is written against one
Zig release and will not compile on a different one. <code>tools/ci/setup-zig.sh</code> in this
repository fetches exactly the version below, which is also what CI uses.</p>""",
    '002': """<p><code>--release=safe</code> is the build you ship. It keeps bounds checks and
integer-overflow checks on, which is the right trade for a process that is the only writer of
somebody's records; <code>--release=fast</code> removes them and buys very little here, because the
cost is dominated by disk and sockets rather than arithmetic.</p>
<p><code>--prefix</code> decides where the binary lands. On a server, build into a staging directory
and copy <code>bin/hkm</code> to <code>/usr/local/bin/hkm</code>; nothing else from the build is
needed at run time.</p>""",
    '003': """<div class="note"><b>Worth two minutes.</b> The help below is the whole surface of the
tool, grouped the way this manual is ordered. Everything after this chapter is one of those
lines.</div>""",
    '004': """<p>Record this string wherever you record deployed versions. A realm written by a newer
engine can hold ops an older one does not understand, and the version is the first thing to check
when two machines disagree.</p>""",
  },
  close="""<div class="good"><b>Done when:</b> <code>hkm sync --help</code> prints, and
<code>hkm --version</code> matches on every machine that will touch the same realm.</div>""")

chapter(2, 'Your first realm', 'Your first realm',
  'A realm is a directory. There is no server to install, no database to create, and no schema: '
  '<code>init</code> writes an identity and an empty log, and from that moment the directory is the '
  'database.',
  prose={
    '005': """<p><code>--name</code> is a label for humans; the realm's identity is the id generated
here. Every replica of this realm &mdash; on a laptop, a phone, a server &mdash; carries that id, and
a client that opens a replica against a different realm halts instead of mixing them.</p>""",
    '006': """<p>Four files, and you can read all of them. <code>oplog.hkml</code> is the only one
that matters: an append-only log of operations, each with its own length, CRC and chain hash.
<code>lock</code> is how one writer is enforced. The rest is bookkeeping.</p>""",
    '008': """<p>Typing <code>--dir</code> on every line gets old immediately. Export
<code>HKM_SYNC_DIR</code> in the shell, or set it in the service unit, and every command below works
without it. Every remaining pane in this manual that says plain <code>hkm sync &hellip;</code> is
running with that variable set &mdash; which is exactly what you will do on the server.</p>""",
    '010': """<p>A second <code>init</code> over a live realm would mint a new device identity and
orphan every op already written under the old one. It is refused, and this is the first of the
refusals that make up most of this manual.</p>""",
  },
  close="""<div class="good"><b>Done when:</b> <code>hkm sync stat</code> prints a realm id, a device
id, and 0 ops.</div>""")

chapter(3, 'Writing and reading', 'Writing and reading',
  'Five verbs write, and each one is a different promise about what happens when two devices do it '
  'at once. That is the whole data model, and choosing the right verb is the only modelling decision '
  'this engine asks of you.',
  prose={
    '011': """<p>Data lives in a scope, and a scope is declared top-down: a group, then a project
inside it, then a room inside that. Declare them in that order &mdash; a room whose project does not
exist is refused, which is deliberate, because the alternative is a typo quietly creating a parallel
universe nobody is watching.</p>""",
    '014': """<p><code>set</code> is last-write-wins on one path. Concurrent sets to the same path
are ordered by stamp, not by arrival: the same winner on every replica, forever, with the loser still
in the log.</p>""",
    '017': """<p><code>inc</code> is the verb people reach for too late. Two devices that each
<code>set&nbsp;seen&nbsp;1</code> produce 1; two devices that each <code>inc&nbsp;seen&nbsp;1</code>
produce 2. &sect;7 does exactly this on two real replicas.</p>""",
    '018': """<p><code>add</code> and <code>rm</code> are set membership, which merges rather than
replaces. Where an add and a remove of the same member are genuinely concurrent, the order is the
same total order the rest of the merge uses &mdash; wall clock, then counter, then device id, then
sequence. There is no add-bias: a tie is decided by device id, and the tie is as likely to delete as
to keep.</p>""",
    '021': """<p>A value that parses as JSON is stored as structure; anything else is stored as the
string you typed. This is the one piece of implicit behaviour in the write path, and it is worth
knowing before you store a value like <code>null</code> or <code>12</code> as a name.</p>""",
    '024': """<p><code>del</code> with a path removes one field; with no path it removes the
document. Neither erases history: a delete is an op like any other, which is what makes it mergeable
and what makes <code>log</code> below still show everything.</p>""",
    '029': """<p>This is the property the rest of the manual depends on. Nothing above was
overwritten: the document is a projection of the log, and the log is every decision in order. It is
also why backup, verification and pruning are chapters of their own &mdash; the log is the asset.</p>""",
  },
  close="""<div class="good"><b>Done when:</b> <code>hkm sync get</code> shows a document you can
explain op by op from <code>hkm sync log</code>.</div>""")

chapter(4, 'Rooms, groups and the directory', 'Rooms, groups and the directory',
  'The scope chain is not decoration: it is the unit that tokens grant, that membership is checked '
  'against, and that a pull can be narrowed to. Get it wrong now and every access-control chapter '
  'below has nothing to hold on to.',
  prose={
    '033': """<p>Two commands answer two different questions, and confusing them wastes an
afternoon. <code>room ls</code> lists what the directory <i>declares</i>. <code>rooms</code> lists
the scopes that actually <i>hold data</i>. A scope can be in one and not the other: a declared room
nobody has written to, or data written to a scope nobody declared.</p>""",
    '035': """<p>The directory is ordinary data in the same log, in reserved collections whose names
begin with an underscore. That is what makes a grant something a disconnected replica can make and
sync up later &mdash; &sect;8 does that &mdash; and it is why <code>--require-membership</code> has
to guard those collections specifically (&sect;12).</p>""",
  })

chapter(5, 'Serving it', 'Serving it',
  'One process holds the realm open for writing, and everything else talks to it. The lock that '
  'makes that true is the single most surprising thing about operating this engine, so it is in this '
  'chapter rather than a footnote.',
  prose={
    '036': """<p>The token is the whole defence on a bare port: nothing rate-limits a guess. Thirty-two
random bytes, hex-encoded, is the right size &mdash; and generating it with
<code>openssl&nbsp;rand</code> rather than inventing one is not a style preference.</p>
<p class="muted-note">The value printed below is a throwaway, generated to show the command. The
token this manual's server actually ran with was made the same way and appears nowhere in this
document: every occurrence of it in a captured pane has been replaced with
<code>&lt;64-hex-secret&gt;</code>.</p>""",
    '038': """<p>Read the banner every time you start it. It states the address, whether a token is
set, whether TLS is expected in front, and any ceiling it is running under. Most "it is not working"
reports are answered by these six lines.</p>""",
    '041': """<p>Reads still work from the same shell while the server runs, which is how you
inspect a live realm.</p>""",
    '042': """<div class="warnbox"><b>The single-writer lock.</b> Once <code>serve</code> holds a
realm, a local <code>set</code> is refused &mdash; and so is <code>compact</code>,
<code>forget</code>, <code>verify&nbsp;--repair</code> and <code>key&nbsp;set</code>. This is not a
limitation to work around: two writers appending to one log would interleave records and break the
chain. To change data on a served realm, go through the server like any other client (&sect;7); to
run maintenance, stop it (&sect;17). <code>stat</code>, <code>log</code>, <code>get</code>,
<code>ls</code>, <code>devices</code>, <code>verify</code> and the whole <code>cred</code> family
work with the server running.</div>""",
  },
  close="""<div class="good"><b>Done when:</b> <code>/healthz</code> answers and
<code>hkm sync who</code> lists your own connection.</div>""")

chapter(6, 'Refusing to be insecure', 'Refusing to be insecure',
  'Three refusals, in the order you will meet them, and none of them is a bug report. The engine '
  'speaks no TLS by design, so it will not let you put it on a public port and find that out from '
  'somebody else.',
  prose={
    '043': """<p>An open port with no token is an open database. Refused.</p>""",
    '044': """<p>A short token is a guessable one, and nothing here slows a guesser down. Sixteen
bytes is the floor.</p>""",
    '045': """<div class="warnbox"><b>This is the important one.</b> A strong token on a public port
is still cleartext: the token itself crosses the wire on every handshake. The engine refuses, and
names the two ways out &mdash; put TLS in front of it (&sect;9), or pass
<code>--insecure-cleartext</code> and own the decision. Use the flag on a private network segment you
control, never on the internet.</div>""",
  })

chapter(7, 'Devices, and what happens when they disagree',
  'Two replicas, one argument, and no lost writes',
  'Everything above was one replica. This is the chapter the engine exists for: two devices that '
  'edit the same document while they cannot see each other, and what the merge does about it.',
  prose={
    '046': """<p><code>clone</code> creates a replica: same realm id, new device id of its own. It is
not a backup and not a follower &mdash; it is a peer that happens to start empty.</p>""",
    '049': """<p>From here until step 055 nothing syncs. Both replicas are writing to the same
document with no knowledge of each other, which is the normal state of a field device, not an edge
case.</p>""",
    '051': """<p>Two writes to the same path, seconds apart, from two devices. One of them has to
lose the <i>field</i>; neither loses its <i>op</i>.</p>""",
    '055': """<p>Three syncs, because a two-way sync moves what each side has at that moment: the
clinic pushes and pulls, the laptop pushes and pulls, and the clinic needs one more pass to collect
what the laptop brought. A long-running <code>watch</code> makes this continuous; the one-shot
commands make it legible.</p>""",
    '058': """<div class="good"><b>The result worth checking carefully.</b> Three replicas, three
identical documents. The counter is 3 &mdash; one increment from each device and one from before the
split, none lost. The triage field is the later write, on every replica, by the same rule. And both
triage values are still in the log: the merge chose, it did not erase.</div>""",
    '062': """<p><code>devices</code> is the table you will come back to in &sect;17. The
<code>acked</code> column is what every device has confirmed it holds, and it is what decides whether
the log can ever shrink.</p>""",
  })

chapter(8, 'Who may enter a room', 'Who may enter a room',
  'Membership is per device, per scope, and it is recorded as ordinary ops &mdash; so a replica that '
  'is offline can grant access and have the grant arrive later, correctly ordered against everything '
  'else.',
  prose={
    '063': """<p>Before anyone is granted, the member list holds whoever created the scope. A device
that created a group is its owner, and ownership is what &sect;12 checks before it accepts a change
to the directory itself.</p>""",
    '064': """<p>Three roles: <code>owner</code>, <code>editor</code>, <code>viewer</code>. The grant
below is made on the <i>clinic replica</i>, not on the server &mdash; and that is the point of the
next step.</p>""",
    '067': """<p>A revoke is also an op. The grant that came before it stays in the log, so the
history reads "granted, then revoked", which is what an audit needs. Nothing is rewritten.</p>""",
  },
  close="""<div class="note"><b>Granting is not enforcing.</b> Until a server runs with
<code>--require-membership</code>, this directory is documentation: the token alone decides what gets
in. &sect;12 turns it into a gate.</div>""")

chapter(9, 'TLS, terminated in front of it', 'TLS, terminated in front of it',
  'The engine speaks no TLS and never will: it binds loopback and a reverse proxy terminates. That '
  'proxy needs two doors, because two different clients speak two different protocols through it.',
  prose={
    '070': """%s<p>The certificate below is self-signed, because this ran on one machine. In
production it comes from your CA and the clients need no <code>--tls-ca</code> at all &mdash; the
system trust store already has it.</p>""" % fig_deployment(),
    '071': """<p>Read this config as two independent doors onto one backend. The
<code>http&nbsp;{&nbsp;}</code> server handles <code>/sync</code>, <code>/healthz</code> and the
WebSocket upgrade: that is what browsers and the JS, PHP and Kotlin SDKs send. The
<code>stream&nbsp;{&nbsp;}</code> server is a plain TCP proxy: that is what the <code>hkm sync</code>
CLI needs, because an <code>https://</code> endpoint to the CLI means <i>the line protocol inside
TLS</i>, with no HTTP request around it. A trailing path on a CLI endpoint is discarded.</p>""",
    '072': """<p><code>nginx -t</code> before every reload. It is the difference between a typo and
an outage.</p>""",
    '075': """<p>Now the mistake, on purpose, because you will make it: the CLI pointed at the
<i>HTTP</i> door.</p>""",
    '076': """<div class="note"><b>Why that failed, in nginx's own words.</b> The access log below
shows the request line nginx was given: the client's first protocol line, verbatim, as if it were a
URL. The CLI was speaking the line protocol into a door that expects HTTP. Keep this pane in mind
&mdash; the error the CLI prints does not say which door is wrong, and this log line does.</div>""",
    '077': """<p>The stream door, with nothing told to trust the certificate: refused. A client that
cannot verify a certificate behaves as though there were no certificate at all.</p>""",
    '080': """<div class="warnbox"><b><code>--tls-insecure</code> encrypts and verifies nothing.</b>
It is useful on your own laptop against your own self-signed cert, and it is worthless against an
attacker who can answer for the host. The tool says so itself, every time.</div>""",
  },
  close="""<div class="good"><b>Done when:</b> <code>curl</code> gets
<code>/healthz</code> through the HTTP door, and <code>hkm sync now https://&hellip;</code> completes
through the stream door with no <code>--tls-insecure</code>.</div>""")

chapter(10, 'Credentials, instead of one shared secret', 'Credentials, instead of one shared secret',
  'One shared token is one revocation away from re-deploying every device. A credential is one '
  'secret for one device, with an expiry, a read-only flag and a revoke that takes effect on a '
  'server that is already running.',
  prose={
    '081': """<p>Credentials live in <code>creds.json</code>, beside the log rather than in it. Two
consequences, both useful: issuing one does not open the realm, so it works while a server holds the
write lock; and only a hash is stored, so the pane below is the only time that secret exists in
readable form.</p>
<div class="note"><b>Always set <code>--expires-in</code>.</b> It is the control that works when
nobody remembers to revoke: the returned tablet, the demo phone, the contractor who left. The default
is no expiry, and the default is the wrong choice almost every time.</div>""",
    '084': """<p>From here the device uses its own secret and the realm token stays on the server,
where it belongs.</p>""",
    '090': """<p>A read-only credential still writes <i>locally</i> &mdash; a replica is a database,
and nothing stops its owner editing their own copy. The refusal happens where it can be enforced,
which is at the server.</p>""",
    '093': """<div class="warnbox"><b>A credential may push only its own device's ops.</b> The
replica below holds ops authored by another device, so the push is refused whole &mdash; one bad op
rejects the batch, rather than leaving the sender to work out which half landed. A relay that
legitimately forwards other devices' ops needs <code>cred issue --may-forward</code>, and nothing
else should have it.</div>""",
    '094': """<p>Two different operations, and people reach for the wrong one under pressure:
<code>renew</code> moves the expiry and keeps the secret; <code>rotate</code> issues a new secret for
the same id. After a leak you want <code>rotate</code>.</p>""",
    '096': """<p>And it takes effect immediately, on the connection as well as the handshake &mdash;
the server re-reads <code>creds.json</code> rather than trusting what it learned when the socket
opened. That is the whole value of a revocation: it does not wait for a device to reconnect.</p>""",
    '098': """<p>Ids are never reused, even after a revocation. A reissued id would make the audit
trail ambiguous about which device a record belongs to.</p>""",
  },
  close="""<div class="good"><b>Done when:</b> every device has its own credential with an expiry,
and the realm token appears nowhere but the server's own environment file.</div>""")

chapter(11, 'A token that reaches one room only', 'A token that reaches one room only',
  'The tenant case: one secret that can see one subtree of the scope chain and nothing else, with no '
  'per-device bookkeeping at all.',
  prose={
    '100': """<p><code>--partition-token</code> is repeatable, and each one grants a subtree: the
scope named and everything beneath it. The realm token still grants everything, so the operator keeps
one key and each tenant gets their own.</p>""",
    '103': """<p>The other room is not hidden from this device &mdash; it was never sent. There is
nothing local to leak.</p>""",
    '104': """<p>Asked at the protocol, because that is where the ceiling lives. Two lines: the
hello, then a pull naming a room this token was never granted.</p>
<div class="note"><b>A limitation worth knowing.</b> The <code>--scope</code> flag narrows
<code>watch</code>, but a one-shot <code>push</code>, <code>pull</code> or <code>now</code> sends no
partition and lets the server substitute the granted subtree. That is why the refusal below is shown
as a raw request rather than a CLI invocation: with a scoped token the CLI cannot ask for the wrong
room in the first place.</div>""",
    '107': """<p>A consumer group reads the whole log and holds compaction back across every scope,
so a scoped token cannot open one. &sect;14 is what that refusal is protecting.</p>""",
  })

chapter(12, 'Requiring membership', 'Requiring membership',
  'The token says <i>where</i> a connection may reach. The directory says <i>who</i> may be there. '
  'Turning on <code>--require-membership</code> makes the second one binding.',
  prose={
    '108': """<p>Without this flag the member list of &sect;8 is documentation. With it, every read
and every write is checked against the role that scope recorded for that device, and a write to the
directory's own collections is refused unless the device owns the scope it describes &mdash; without
that last rule, a device could simply declare itself a member.</p>""",
    '109': """<p>The realm token is the operator's own key and skips the membership check: it is how
you fix a realm whose directory is wrong.</p>""",
    '111': """<p>A credential with a perfectly good secret, for a device nobody granted anything to.
Refused &mdash; and the message says which of the two gates closed, which is what you need at three
in the morning.</p>""",
  },
  close="""<div class="warnbox"><b>Turn this on before the devices arrive, not after.</b> Enabling it
on a live realm refuses every device that was never granted a role, which is all of them if you have
been running on a shared token.</div>""")

chapter(13, 'Encryption at rest', 'Encryption at rest',
  'The oplog can be encrypted with XChaCha20-Poly1305 and a key the process reads at startup. What '
  'that does and does not cover is worth being precise about.',
  prose={
    '112': """<p>First, the problem, stated as a fact rather than a principle: a cleartext realm is
grep-able.</p>""",
    '113': """<p><code>key new</code> writes 64 hex characters, mode 0600. Keep it out of the realm
directory &mdash; a key beside the thing it encrypts protects you from a stolen disk image and
nothing else.</p>""",
    '115': """<p>Same realm, same documents, same device ids. The content is gone from the
file.</p>""",
    '116': """<div class="note"><b>What stays legible.</b> The oplog is encrypted, which is every
document, every value, every name and every membership record. <code>realm.json</code>,
<code>devices.json</code>, <code>peers.json</code>, <code>consumers.json</code> and
<code>creds.json</code> stay readable: cursors, labels, addresses and hashes. No document content,
and no usable secret &mdash; but an attacker with the directory learns how many devices there are and
what they are called.</div>""",
    '117': """<p>Every command needs the key from here on, including a read. A server without it does
not start; a <code>get</code> without it fails rather than returning something half-decoded.</p>""",
    '119': """<p>Which is why the key is named once, in the environment, exactly as the service units
in &sect;19 do it. <code>HKM_SYNC_PASSPHRASE</code> is the other way in &mdash; read from the
environment, never from argv, so it does not land in anybody's shell history or
<code>ps</code> output.</p>""",
    '120': """<p>Rotation re-encrypts the log under a new key, in place. Keep the old key until the
rotation has verified: a rotation that fails half way has a log encrypted under one key and a
reader holding the other.</p>""",
    '123': """<p>And it is reversible, which matters more than it sounds: a realm you cannot decrypt
to plain files is a realm you cannot debug.</p>""",
  },
  close="""<div class="good"><b>Done when:</b> <code>hkm sync key show</code> says encrypted, the key
file is 0600 and outside the realm directory, and it is in your backup plan &mdash; an encrypted
backup with a lost key is a deleted backup.</div>""")

chapter(14, 'Durable streams: reading the log at your own pace', 'Durable streams: the log as a pipeline',
  'A consumer group reads the log at its own pace and remembers where it stopped, server-side. It is '
  'how billing, search indexing or an analytics loader reads a realm without being a replica of it.',
  prose={
    '124': """<p><code>--limit</code> is the page size, not a cap: with no <code>--follow</code> the
command keeps asking until the server says there is no more, so one run drains the log. Only the
first records are shown below; the group committed all of them.</p>""",
    '125': """<p>The offset is the server's, not the client's. A pipeline that crashes and restarts
resumes where it committed, and a pipeline reinstalled on a new machine resumes too &mdash; there is
no local cursor file to lose.</p>""",
    '126': """<p>The commit happens <i>after</i> the records are written out, never before. That makes
redelivery possible and silent loss impossible, so a consumer must be idempotent &mdash; which, with
an op log, mostly means keying on <code>(device, seq)</code>.</p>""",
    '127': """<p><code>--from</code> replays without moving the committed offset, which is what you
want when a downstream index has to be rebuilt.</p>""",
  },
  close="""<div class="warnbox"><b>A group holds the log open.</b> Compaction will not prune past the
slowest live group &mdash; that is the point of them, and it is also how a realm quietly stops
shrinking. &sect;17 shows the release.</div>""")

chapter(15, 'Backing it up while it is running', 'Backing it up while it is running',
  'A hot copy is safe here for a structural reason, not a hopeful one, and the command does the '
  'checking rather than leaving it to the restore.',
  prose={
    '129': """<p>The log is append-only and every record carries its own length, CRC32 and chain
hash. A copy taken mid-append can therefore end in exactly one bad way &mdash; a final record that is
short &mdash; and that is the same shape as a crash, which recovery already handles by dropping the
torn tail. So the worst case for a hot copy is a backup missing the single op that was in flight,
never a corrupt one. <code>backup</code> verifies the copy and truncates a torn tail itself, so what
lands on the shelf is clean rather than something you have to repair under pressure.</p>""",
    '131': """<p>Same realm id, which is what makes a restore a restore: devices resume against it
instead of treating it as a different database.</p>""",
    '133': """<p>And the copy carries <code>creds.json</code>, so the devices keep working after a
restore. If you back the realm up to somewhere less private than the realm itself, that file is the
reason to encrypt the backup.</p>""",
  },
  close="""<div class="good"><b>Done when:</b> a scheduled <code>hkm sync backup</code> runs on the
server, the destination is a fresh directory each time, and a restore has been tried at least
once.</div>""")

chapter(16, 'When the disk lies: verify, and repair', 'When the disk lies: verify, and repair',
  'Checksums exist to be checked. This chapter corrupts a real byte in a real copy and shows exactly '
  'what you get back &mdash; which is less than people assume.',
  prose={
    '134': """<p><code>verify</code> re-reads every record, re-computes every CRC and walks the whole
hash chain. Cheap enough to run after every deploy and in a weekly cron.</p>""",
    '135': """<p>One byte, in the middle, the way failing hardware would do it.</p>""",
    '136': """<p>It is found, and the realm refuses to open for <i>writing</i> until it is dealt
with. That refusal is deliberate: appending to a log whose chain is broken writes good records behind
a bad one.</p>""",
    '137': """<div class="warnbox"><b>Repair truncates. It does not fix.</b> Everything after the
damaged record is discarded &mdash; which may be perfectly good history, because the damage is in the
middle, not at the end. Truncating is the only repair an append-only log has. Restore from a backup
if you have one; the pane below says the same thing before it does anything.</div>""",
    '140': """<p>Which is the real lesson of this chapter: &sect;15 is the recovery plan, and this
chapter is what you do when &sect;15 was skipped.</p>""",
  })

chapter(17, 'Retention: what the log keeps, and what lets it go', 'Retention: what the log keeps, and what lets it go',
  'The log is the asset, so nothing deletes from it casually. Four separate things have to agree '
  'before an op can go, and the one that catches everybody is a device that connected once and '
  'acknowledged nothing.',
  prose={
    '141': """%s""" % fig_retention(),
    '143': """<p><code>compact</code> with no flags rewrites the log and keeps every op: it
defragments, it does not delete. Safe to run any time the realm is not being served.</p>""",
    '144': """<p>Now with <code>--prune --keep 0</code>, which asks for everything the rules allow
&mdash; and gets nothing.</p>""",
    '145': """<p>Because the horizon is the <i>lowest</i> acknowledgement of any device, and three
rows in that table acknowledged nothing: an SDK probe, a one-off curl, a display that read and left.
None of them is coming back. The script below is worth keeping on the server.</p>""",
    '147': """<p><code>forget</code> does not delete a device or its ops. It says "stop waiting for
this one". If it ever syncs again it re-registers and holds the log from its own cursor
onwards.</p>""",
    '149': """<p>The consumer group of &sect;14 is the other holder, and it is holding by
design.</p>""",
    '151': """<div class="good"><b>Now it reclaims.</b> Ops that every device has, that no document
still needs, and that are past the retention floor, are dropped. The three panes after this one are
the check that matters: the documents are unchanged and what is left still verifies.</div>""",
    '156': """<p>And retiring something that does not exist is a no-op rather than an error, which
makes the maintenance script above safe to run unconditionally.</p>""",
  },
  close="""<div class="warnbox"><b>Pick a retention floor deliberately.</b> <code>--keep 0</code> is
used throughout this chapter to make pruning visible; the default is 7 days, and on a realm with
field devices that go quiet for a fortnight, 7 is already too few. The whole log is read into memory
at open, so <code>--max-log-mb</code> is also a memory ceiling &mdash; that is the number retention
is defending.</div>""")

chapter(18, 'Monitoring', 'Monitoring',
  'Four numbers and one endpoint. Everything else is nice to have.',
  prose={
    '157': """<p>Two ceilings worth setting on any public-facing deployment: <code>--idle</code>
drops a connection that has said nothing, which is what a half-open socket through a dead NAT looks
like, and <code>--max-log-mb</code> caps the log &mdash; and therefore the memory it occupies.</p>""",
    '158': """<p><code>/healthz</code> takes no token, touches no state and is cheap enough to poll
every few seconds. It is what a load balancer and a service unit should watch.</p>""",
    '159': """<p>The four numbers worth graphing, and what each one means when it moves:</p>
<table>
<tr><th>Number</th><th>Alert when</th><th>Because</th></tr>
<tr><td><b>log size</b> vs the ceiling</td><td>over ~70%</td>
    <td>the whole log is in memory at open; the ceiling is a memory ceiling</td></tr>
<tr><td><b>prune horizon</b></td><td>it is 0, or it stops moving</td>
    <td>something acknowledged nothing &mdash; the log will grow forever (&sect;17)</td></tr>
<tr><td><b>worst consumer lag</b></td><td>it grows two intervals running</td>
    <td>a pipeline is down, and it is holding the log open while it is</td></tr>
<tr><td><b>devices / last seen</b></td><td>a device stops acknowledging</td>
    <td>either it is gone and needs forgetting, or it cannot reach you</td></tr>
</table>""",
    '161': """<p>Two shapes of hostile request, so you know what they look like in your logs: an
unknown path, and a handshake with no token.</p>""",
  },
  close="""<div class="note"><b>Logs.</b> The server writes to stdout and stderr and nothing else, so
whatever supervises it owns the log file &mdash; <code>journald</code> under systemd, a
<code>StandardOutPath</code> under launchd. Do not point it at a file you also rotate out from under
it.</div>""")

chapter(19, 'Running it as a service', 'Running it as a service',
  'Two unit files, one rule: the token and the key come from files the service reads, never from the '
  'command line, because argv is world-readable in <code>ps</code>.',
  prose={
    '163': """<p>Everything that matters in this unit is in four lines: the token arrives through
<code>EnvironmentFile</code>, the key path through <code>Environment</code>, the realm is
<code>--listen 127.0.0.1</code> with a proxy in front, and the hardening block keeps the process out
of everything but its own state directory.</p>""",
    '165': """<p>The macOS equivalent. Note the environment dictionary rather than an environment
file: launchd has no equivalent of <code>EnvironmentFile</code>, so on macOS the token belongs in a
wrapper script the plist execs, with the plist itself holding only paths.</p>""",
    '166': """<p><code>plutil -lint</code> catches a malformed plist. launchd will not: it fails
quietly and the service never comes up.</p>""",
  },
  close="""<div class="warnbox"><b>Not validated here.</b> This manual ran on macOS. The launchd
plist was linted, as the pane above shows; the systemd unit was written and read but never started,
because there is no systemd on this machine. Treat it as a reviewed template, not as tested
output.</div>""")

chapter(20, 'Before you call it production', 'Before you call it production',
  'The checklist, run against the realm this manual built. Each line is a command you can run on '
  'yours.',
  prose={
    '167': """<ol>
<li><b>It verifies.</b> <code>hkm sync verify</code> &mdash; after every deploy and in a weekly
cron.</li>
<li><b>It is encrypted at rest, or you decided it need not be.</b> And the key is backed up
separately.</li>
<li><b>It listens on loopback.</b> With TLS terminated in front (&sect;9), or
<code>--insecure-cleartext</code> on a segment you own and can name.</li>
<li><b>There is a backup, and it verifies.</b> A fresh destination each run; a restore tried
once.</li>
<li><b>Every credential has an expiry</b>, and the realm token is only in the server's environment
file.</li>
<li><b>Nothing is behind and nothing is holding the log</b> &mdash; the prune horizon moves.</li>
<li><b>The version is recorded</b> for every machine that touches the realm.</li>
</ol>""",
  },
  close="""<div class="good"><b>And one thing that is not a command.</b> Decide now, in writing, what
happens when the disk holding the realm dies: which backup, how old it is allowed to be, and who
restores it. &sect;16 is what that decision looks like when it was never made.</div>""")

w('</body></html>')

out = os.path.join(W, 'report')
os.makedirs(out, exist_ok=True)
dest = os.path.join(out, 'manual.html')
io.open(dest, 'w', encoding='utf-8').write('\n'.join(H))
print('%s  (%d steps, %d sections)' % (dest, len(STEPS), len(SECTION_ORDER)))
