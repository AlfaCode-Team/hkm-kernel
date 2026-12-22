#!/usr/bin/env python3
"""Hand-authored SVG figures for the hkm sync tutorial.

No library, no runtime, no external image: every figure is native SVG shapes so
it prints at any size and survives a PDF conversion. Strokes and text are
`currentColor` so the drawing follows the page; exactly one literal hue carries
meaning — amber for the device that is offline, and for the link that is down.

Each figure returns a complete <figure> with a <figcaption> and an aria-label,
because a reader who cannot see the drawing still has to get the claim.
"""

# One accent, used only where being offline is the point.
OFF = '#b45309'
ON = '#15803d'
MUTE = '#6b7280'
RULE = '#cfd3dc'


def _marker(i, color='currentColor'):
    return ('<marker id="a%s" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="6" '
            'markerHeight="6" orient="auto-start-reverse">'
            '<path d="M0,0 L10,5 L0,10 z" fill="%s"/></marker>' % (i, color))


def _box(x, y, w, h, title, sub=None, sub2=None, accent=None, dash=False):
    c = accent or 'currentColor'
    out = ['<rect x="%g" y="%g" width="%g" height="%g" rx="6" fill="none" stroke="%s" '
           'stroke-width="1.6"%s/>' % (x, y, w, h, c, ' stroke-dasharray="5 4"' if dash else '')]
    cx = x + w / 2
    ty = y + (26 if sub else h / 2 + 5)
    out.append('<text x="%g" y="%g" text-anchor="middle" font-size="13" font-weight="600" '
               'fill="currentColor">%s</text>' % (cx, ty, title))
    if sub:
        out.append('<text x="%g" y="%g" text-anchor="middle" font-size="11" fill="%s">%s</text>'
                   % (cx, ty + 17, MUTE, sub))
    if sub2:
        out.append('<text x="%g" y="%g" text-anchor="middle" font-size="11" fill="%s">%s</text>'
                   % (cx, ty + 32, MUTE, sub2))
    return ''.join(out)


def _pill(x, y, text, color):
    w = 8.4 * len(text) + 24
    return ('<rect x="%g" y="%g" width="%g" height="16" rx="8" fill="none" stroke="%s"/>'
            '<circle cx="%g" cy="%g" r="3" fill="%s"/>'
            '<text x="%g" y="%g" font-size="9.5" letter-spacing=".6" fill="%s">%s</text>'
            % (x, y, w, color, x + 11, y + 8, color, x + 19, y + 11.5, color, text))


def _fig(svg, caption, label, width_mm=None):
    style = 'max-width:100%;height:auto;'
    if width_mm:
        style += 'width:%s;' % width_mm
    return ('<figure class="fig"><svg role="img" aria-label="%s" style="%s" %s</svg>'
            '<figcaption>%s</figcaption></figure>' % (label, style, svg, caption))


# ───────────────────────── figure 1: the four devices ─────────────────────────

def four_devices():
    s = ['viewBox="0 0 880 540">']
    s.append('<defs>%s%s</defs>' % (_marker(1), _marker(2, OFF)))

    # the hub
    s.append(_box(330, 210, 220, 110, 'sync hub', 'hkm sync serve', 'realm outreach · one oplog'))
    s.append('<text x="440" y="200" text-anchor="middle" font-size="10" letter-spacing="1.4" '
             'fill="%s">127.0.0.1:9811</text>' % MUTE)

    # the four devices
    s.append(_box(60, 30, 200, 86, 'nurse’s phone', 'Kotlin / Android', 'sync-core + OkHttp'))
    s.append(_box(620, 30, 200, 86, 'clinic screen', 'JavaScript', 'browser, no build step'))
    s.append(_box(60, 424, 200, 86, 'billing service', 'PHP 8.4', 'cron + long poll'))
    s.append(_box(620, 424, 200, 86, 'field tablet', 'any client', 'writing with no uplink',
                  accent=OFF, dash=True))

    s.append(_pill(60, 124, 'ONLINE', ON))
    s.append(_pill(620, 124, 'ONLINE', ON))
    s.append(_pill(60, 400, 'ONLINE', ON))
    s.append(_pill(620, 400, 'OFFLINE', OFF))

    # elbow connectors, drawn as polylines so every label can sit horizontal
    s.append('<polyline points="160,116 160,160 380,160 380,210" fill="none" stroke="currentColor" '
             'stroke-width="1.4" marker-end="url(#a1)"/>')
    s.append('<polyline points="720,116 720,160 500,160 500,210" fill="none" stroke="currentColor" '
             'stroke-width="1.4" marker-start="url(#a1)" marker-end="url(#a1)"/>')
    s.append('<polyline points="160,424 160,380 380,380 380,320" fill="none" stroke="currentColor" '
             'stroke-width="1.4" marker-end="url(#a1)"/>')
    s.append('<polyline points="720,424 720,380 500,380 500,320" fill="none" stroke="%s" '
             'stroke-width="1.4" stroke-dasharray="6 5"/>' % OFF)

    # the dead link, marked where it breaks
    s.append('<line x1="604" y1="366" x2="636" y2="394" stroke="%s" stroke-width="2"/>' % OFF)
    s.append('<line x1="636" y1="366" x2="604" y2="394" stroke="%s" stroke-width="2"/>' % OFF)

    lab = [(180, 152, 'start', 'WebSocket · push, pull, ack', 'currentColor'),
           (700, 152, 'end', 'WebSocket · live channel', 'currentColor'),
           (180, 400, 'start', 'HTTP · POST /sync', 'currentColor'),
           (590, 400, 'end', 'no link — writes queue locally', OFF)]
    for x, y, anc, t, c in lab:
        s.append('<text x="%g" y="%g" text-anchor="%s" font-size="11.5" fill="%s">%s</text>'
                 % (x, y, anc, c, t))

    return _fig(''.join(s),
                'Four devices on one realm. Three hold a connection; the fourth is a tablet in a '
                'village with no signal, which keeps writing into its own log. Every arrow carries the '
                'same thing — ops, identified by (device, dev_seq) — so nothing about a write '
                'depends on the link. The link only decides <i>when</i> the others learn of it.',
                'Four devices around a sync hub: a Kotlin phone and a PHP service and a browser are '
                'connected, a field tablet is offline and queueing writes locally.')


# ───────────────────── figure 2: the four topologies ─────────────────────

def topologies():
    s = ['viewBox="0 0 880 470">']
    s.append('<defs>%s</defs>' % _marker(3))

    def panel(ox, oy, n, title, note):
        s.append('<rect x="%g" y="%g" width="400" height="200" rx="7" fill="none" stroke="%s"/>'
                 % (ox, oy, RULE))
        s.append('<text x="%g" y="%g" font-size="11" font-weight="700" fill="currentColor">'
                 '%s &nbsp;%s</text>' % (ox + 14, oy + 22, n, title))
        s.append('<text x="%g" y="%g" font-size="10.5" fill="%s">%s</text>'
                 % (ox + 14, oy + 190, MUTE, note))

    def node(x, y, t, w=96, h=34, dash=False):
        s.append('<rect x="%g" y="%g" width="%g" height="%g" rx="5" fill="none" '
                 'stroke="currentColor" stroke-width="1.4"%s/>'
                 % (x, y, w, h, ' stroke-dasharray="5 4"' if dash else ''))
        s.append('<text x="%g" y="%g" text-anchor="middle" font-size="10.5" fill="currentColor">%s'
                 '</text>' % (x + w / 2, y + h / 2 + 3.6, t))

    def arrow(x1, y1, x2, y2, both=False, dash=False):
        s.append('<line x1="%g" y1="%g" x2="%g" y2="%g" stroke="currentColor" stroke-width="1.3" '
                 '%s marker-end="url(#a3)"%s/>'
                 % (x1, y1, x2, y2, 'marker-start="url(#a3)"' if both else '',
                    ' stroke-dasharray="5 4"' if dash else ''))

    def lab(x, y, t, anchor='middle'):
        s.append('<text x="%g" y="%g" text-anchor="%s" font-size="9.8" fill="%s">%s</text>'
                 % (x, y, anchor, MUTE, t))

    # 1. hub and spoke
    panel(20, 20, '1', 'Hub and spoke', 'One server everybody reaches. The ordinary case.')
    node(182, 55, 'hub')
    node(40, 130, 'phone'); node(182, 130, 'service'); node(324, 130, 'browser')
    arrow(100, 130, 200, 89, both=True); arrow(230, 130, 230, 89, both=True)
    arrow(360, 130, 262, 89, both=True)

    # 2. device to device
    panel(460, 20, '2', 'Device to device, no hub', 'Any replica can serve. A laptop in the field is a hub.')
    node(500, 70, 'phone'); node(700, 70, 'laptop', w=110)
    node(700, 142, 'hub', w=110, dash=True)
    arrow(596, 87, 700, 87, both=True)
    lab(648, 80, 'ws://laptop')
    arrow(755, 104, 755, 142, both=True)
    lab(690, 118, 'later, when an', 'end'); lab(690, 130, 'uplink appears', 'end')

    # 3. offline then catch-up
    panel(20, 250, '3', 'Offline, then catch-up', 'The queue is the oplog itself: nothing separate to lose.')
    node(36, 300, 'tablet', w=84)
    s.append('<rect x="156" y="296" width="112" height="42" rx="5" fill="none" stroke="currentColor" '
             'stroke-width="1.4"/>')
    s.append('<text x="212" y="313" text-anchor="middle" font-size="10.5">local oplog</text>')
    s.append('<text x="212" y="328" text-anchor="middle" font-size="9.5" fill="%s">6 ops queued</text>'
             % MUTE)
    node(304, 300, 'hub', w=84)
    arrow(120, 317, 156, 317); lab(138, 356, 'write')
    arrow(268, 317, 304, 317); lab(286, 356, 'push')
    lab(212, 376, 'one sync, both directions — the merge decides, not the clock')

    # 4. pipeline tap
    panel(460, 250, '4', 'A pipeline reading the log', 'A consumer group holds the log open until it commits.')
    node(490, 300, 'hub', w=84)
    node(620, 282, 'billing', w=84, h=30)
    node(620, 324, 'search', w=84, h=30)
    arrow(574, 310, 620, 297); arrow(574, 317, 620, 339)
    lab(716, 298, 'group offsets live', 'start')
    lab(716, 310, 'in the realm, so a', 'start')
    lab(716, 322, 'restart resumes', 'start')
    return _fig(''.join(s),
                'The same protocol in four shapes. Nothing in the engine privileges the hub: a hub is '
                'simply the replica somebody chose to run <code>serve</code> on, which is why panel 2 '
                'costs no extra software.',
                'Four sync topologies: hub and spoke, device to device with no hub, offline writes '
                'caught up later, and a consumer-group pipeline reading the hub log.')


# ───────────────────── figure 3: three doors, one port ─────────────────────

def three_doors():
    s = ['viewBox="0 0 880 330">']
    s.append('<defs>%s</defs>' % _marker(4))
    s.append(_box(40, 120, 150, 80, 'your app', 'any language'))

    s.append('<rect x="300" y="40" width="250" height="250" rx="8" fill="none" stroke="%s"/>' % RULE)
    s.append('<text x="425" y="30" text-anchor="middle" font-size="10.5" letter-spacing="1.2" '
             'fill="%s">ONE PORT · 9811</text>' % MUTE)
    doors = [(60, 'line', 'newline JSON on a socket', 'lowest overhead; also unix:'),
             (130, 'ws', 'WebSocket', 'the live channel'),
             (200, 'http', 'POST /sync', 'ndjson in, ndjson out')]
    for dy, key, title, note in doors:
        s.append('<rect x="320" y="%g" width="210" height="58" rx="5" fill="none" '
                 'stroke="currentColor" stroke-width="1.4"/>' % dy)
        s.append('<text x="332" y="%g" font-size="12" font-weight="600">%s</text>' % (dy + 21, title))
        s.append('<text x="332" y="%g" font-size="10" fill="%s">%s</text>' % (dy + 38, MUTE, note))
        s.append('<line x1="190" y1="160" x2="320" y2="%g" stroke="currentColor" stroke-width="1.2" '
                 'marker-end="url(#a4)"/>' % (dy + 29))
        s.append('<line x1="530" y1="%g" x2="650" y2="160" stroke="currentColor" stroke-width="1.2" '
                 'marker-end="url(#a4)"/>' % (dy + 29))

    s.append(_box(650, 120, 190, 80, 'the oplog', 'append-only, hash-chained'))
    s.append('<text x="425" y="312" text-anchor="middle" font-size="10.5" fill="%s">'
             'same frames, same op ids, same answers — the door is a deployment choice</text>' % MUTE)
    return _fig(''.join(s),
                'Three transports share one port and one protocol. A client normally reconciles over '
                'HTTP, because that is what survives a corporate proxy, and then stays live on a '
                'WebSocket; the line transport is there for a process on the same machine.',
                'An app reaching one port that offers three doors, line protocol, WebSocket and HTTP, '
                'all leading to one append-only oplog.')


# ───────────────────── figure 4: what the merge decided ─────────────────────

def merge_timeline():
    """One document's history, laid out in the order the merge uses."""
    s = ['viewBox="0 0 880 380">']
    s.append('<defs>%s%s</defs>' % (_marker(5), _marker(6, OFF)))

    lanes = [(70, 'nurse\u2019s phone', 'currentColor'),
             (140, 'billing service', 'currentColor'),
             (210, 'field tablet', OFF)]
    for y, name, c in lanes:
        s.append('<line x1="200" y1="%g" x2="820" y2="%g" stroke="%s" stroke-width="1" '
                 'stroke-dasharray="2 4"/>' % (y, y, RULE))
        s.append('<text x="190" y="%g" text-anchor="end" font-size="11" fill="%s">%s</text>'
                 % (y + 4, c, name))

    # x, lane y, label, when, colour, label above the lane?
    events = [(250, 210, 'inc seen +1', '09:20', OFF, False),
              (360, 70, 'set triage', '09:40', 'currentColor', True),
              (430, 70, 'inc seen +1', '09:41', 'currentColor', True),
              (530, 140, 'rm tags \u201cfever\u201d', '09:45', 'currentColor', False),
              (660, 210, 'set triage', '09:50', OFF, False),
              (730, 210, 'inc seen +1', '09:51', OFF, False)]
    for x, y, t, when, c, above in events:
        s.append('<circle cx="%g" cy="%g" r="5" fill="%s"/>' % (x, y, c))
        s.append('<text x="%g" y="%g" text-anchor="middle" font-size="10" fill="%s">%s</text>'
                 % (x, y - 14 if above else y + 19, c, t))
        s.append('<line x1="%g" y1="280" x2="%g" y2="288" stroke="%s"/>' % (x, x, RULE))
        s.append('<text x="%g" y="%g" text-anchor="middle" font-size="9" fill="%s">%s</text>'
                 % (x, 300, MUTE, when))

    s.append('<line x1="200" y1="280" x2="820" y2="280" stroke="currentColor" stroke-width="1.2" '
             'marker-end="url(#a5)"/>')
    s.append('<text x="820" y="268" text-anchor="end" font-size="10" fill="%s">HLC order \u2192'
             '</text>' % MUTE)

    s.append('<rect x="590" y="318" width="270" height="48" rx="5" fill="none" stroke="currentColor" '
             'stroke-width="1.4"/>')
    s.append('<text x="725" y="338" text-anchor="middle" font-size="11.5" font-weight="600">'
             'triage = \u201cseen at home, referred\u201d</text>')
    s.append('<text x="725" y="355" text-anchor="middle" font-size="10.5" fill="%s">'
             'seen = 3 \u00b7 tags = [ ]</text>' % MUTE)
    s.append('<line x1="730" y1="224" x2="730" y2="316" stroke="%s" stroke-width="1.3" '
             'marker-end="url(#a6)"/>' % OFF)

    s.append('<text x="200" y="26" font-size="10.5" fill="%s">The tablet was offline for all of it. '
             'Its 09:50 write is still the LATEST, so it takes the register \u2014 and every '
             'increment is kept.</text>' % MUTE)
    return _fig(''.join(s),
                'One document, six writes, three devices, one of them offline throughout. The register '
                '(<code>triage</code>) keeps the newest write by stamp; the counter (<code>seen</code>) '
                'keeps <i>all three</i> increments, which is the case a last-write-wins product loses; '
                'the set loses its one member to the later <code>rm</code> and stays present but empty.',
                'A timeline of three devices writing one document: two triage writes and three '
                'increments, with the offline tablet\u2019s later write winning the register while '
                'every increment is kept.')


FIGURES = {
    'four_devices': four_devices,
    'topologies': topologies,
    'three_doors': three_doors,
    'merge_timeline': merge_timeline,
}

if __name__ == '__main__':
    import io, sys
    out = ['<!doctype html><meta charset="utf-8"><style>body{font:11pt Georgia,serif;margin:30px;'
           'color:#16181d}figure{margin:0 0 34px}figcaption{font-size:9.5pt;color:#3c4250;'
           'margin-top:6px}svg{border:1px dotted #ddd}</style>']
    for name, fn in FIGURES.items():
        out.append('<h3>%s</h3>' % name)
        out.append(fn())
    io.open(sys.argv[1] if len(sys.argv) > 1 else 'figures-preview.html', 'w',
            encoding='utf-8').write('\n'.join(out))
    print('ok', len(FIGURES), 'figures')
