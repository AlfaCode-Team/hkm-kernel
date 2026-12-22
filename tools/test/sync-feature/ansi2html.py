"""ANSI (SGR) -> HTML spans. Kept small and explicit: it only has to handle
what hkm's own renderer emits, which is bold, dim, the eight basic colours and
the 256-colour form."""
import re, html

BASIC = {
    30: '#1a1a1a', 31: '#e06c75', 32: '#98c379', 33: '#e5c07b',
    34: '#61afef', 35: '#c678dd', 36: '#56b6c2', 37: '#dcdfe4',
    90: '#7f848e', 91: '#e06c75', 92: '#98c379', 93: '#e5c07b',
    94: '#61afef', 95: '#c678dd', 96: '#56b6c2', 97: '#ffffff',
}

def xterm(n):
    if n < 16:
        return BASIC.get(30 + n if n < 8 else 82 + n, '#dcdfe4')
    if n < 232:
        n -= 16
        r, g, b = n // 36, (n // 6) % 6, n % 6
        f = lambda v: 0 if v == 0 else 55 + 40 * v
        return '#%02x%02x%02x' % (f(r), f(g), f(b))
    v = 8 + (n - 232) * 10
    return '#%02x%02x%02x' % (v, v, v)

SGR = re.compile(r'\x1b\[([0-9;]*)m')
OTHER_CSI = re.compile(r'\x1b\[[0-9;?]*[A-Za-z]')
OSC = re.compile(r'\x1b\][^\x07\x1b]*(\x07|\x1b\\)')

def convert(text):
    # A pty transcript carries CR line endings and a stray ^D^H^H preamble.
    text = text.replace('\r\n', '\n').replace('\r', '\n')
    text = text.replace('\x04', '').replace('\x08', '')
    # macOS `script` writes a literal "^D" (two ASCII characters) when the pty
    # closes, before anything the command printed.
    text = re.sub(r'^\^D\n?', '', text)
    text = OSC.sub('', text)
    out = []
    state = {'fg': None, 'bold': False, 'dim': False, 'ul': False}
    open_span = False

    def style():
        bits = []
        if state['fg']:
            bits.append('color:%s' % state['fg'])
        if state['bold']:
            bits.append('font-weight:700')
        if state['dim']:
            bits.append('opacity:.62')
        if state['ul']:
            bits.append('text-decoration:underline')
        return ';'.join(bits)

    def flush_open():
        nonlocal open_span
        if open_span:
            out.append('</span>')
            open_span = False

    pos = 0
    for m in SGR.finditer(text):
        chunk = text[pos:m.start()]
        if chunk:
            out.append(html.escape(chunk))
        pos = m.end()
        codes = [int(c) for c in m.group(1).split(';') if c != ''] or [0]
        i = 0
        while i < len(codes):
            c = codes[i]
            if c == 0:
                state.update(fg=None, bold=False, dim=False, ul=False)
            elif c == 1:
                state['bold'] = True
            elif c == 2:
                state['dim'] = True
            elif c == 4:
                state['ul'] = True
            elif c in (22,):
                state['bold'] = False; state['dim'] = False
            elif c == 24:
                state['ul'] = False
            elif c == 39:
                state['fg'] = None
            elif c in BASIC:
                state['fg'] = BASIC[c]
            elif c == 38 and i + 2 < len(codes) and codes[i + 1] == 5:
                state['fg'] = xterm(codes[i + 2]); i += 2
            i += 1
        flush_open()
        st = style()
        if st:
            out.append('<span style="%s">' % st)
            open_span = True
    rest = text[pos:]
    if rest:
        out.append(html.escape(rest))
    flush_open()
    body = ''.join(out)
    body = OTHER_CSI.sub('', body)
    return body.strip('\n')
