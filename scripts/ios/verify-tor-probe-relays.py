#!/usr/bin/env python3
"""Verify that the Tor route probe's relays are enabled preset relays in Presets.hs."""
import argparse
from pathlib import Path
import re
import sys

SWIFT_PATH = 'apps/ios/Shared/Model/EmbeddedTorManager.swift'
PRESETS_PATH = 'src/Simplex/Chat/Operators/Presets.hs'
RUN_SIGNATURE = 'static func run(port: UInt16, timeout timeoutInterval: TimeInterval)'
SWIFT_LISTS = ('relays', 'otherOperatorRelays')
ENABLED, DISABLED, FLUX = 'enabledSimplexChatSMPServers', 'disabledSimplexChatSMPServers', 'fluxSMPServers_'


ONION = re.compile(r'[a-z2-7]{56}\.onion')
STRING = re.compile(r'"((?:[^"\\\n]|\\.)*)"')


def strip_comments(text, line, block_open, block_close):
    """Blank out comments outside string literals, keeping line breaks.

    Haskell keys such as "smp://h--vW7Z…" contain "--", so comments cannot be
    cut at the first "--" of a line.
    """
    out, i, depth, in_string = [], 0, 0, False
    while i < len(text):
        c = text[i]
        if depth:
            if text.startswith(block_open, i):
                depth, i = depth + 1, i + len(block_open)
            elif text.startswith(block_close, i):
                depth, i = depth - 1, i + len(block_close)
            else:
                out.append('\n' if c == '\n' else ' ')
                i += 1
        elif in_string:
            out.append(text[i:i + 2] if c == '\\' else c)
            i += 2 if c == '\\' else 1
            in_string = c not in '"\n'
        elif c == '"':
            out.append(c)
            in_string, i = True, i + 1
        elif text.startswith(line, i):
            end = text.find('\n', i)
            i = len(text) if end < 0 else end
        elif text.startswith(block_open, i):
            depth, i = 1, i + len(block_open)
        else:
            out.append(c)
            i += 1
    return ''.join(out)


def closing(text, start, opener, closer):
    """Index of the bracket that closes text[start], skipping string literals."""
    depth, i = 0, start
    while i < len(text):
        string = STRING.match(text, i)
        if string:
            i = string.end()
            continue
        depth += {opener: 1, closer: -1}.get(text[i], 0)
        if depth == 0:
            return i
        i += 1
    return None


def parse_swift(text):
    """Return ({list name: [hosts]}, [onion literals outside them], [messages])."""
    text = strip_comments(text, '//', '/*', '*/')
    signature = text.find(RUN_SIGNATURE)
    brace = text.find('{', signature) if signature >= 0 else -1
    end = closing(text, brace, '{', '}') if brace >= 0 else None
    if end is None:
        return {}, [], ['TorSOCKSProbe.run(port:timeout:) not found in the Swift file']
    body = text[brace + 1:end]
    lists, spans, messages = {}, [], []
    for name in SWIFT_LISTS:
        match = re.search(r'\b(?:let|var)\s+' + name + r'\s*(?::\s*\[\s*String\s*\]\s*)?=\s*\[', body)
        close = closing(body, match.end() - 1, '[', ']') if match else None
        if close is None:
            messages.append(f'{name} not found in TorSOCKSProbe.run(port:timeout:)')
            continue
        lists[name] = STRING.findall(body[match.end():close])
        spans.append((match.start(), close))
    outside = [m[1] for m in STRING.finditer(body) if m[1].endswith('.onion')
               and not any(a <= m.start() < b for a, b in spans)]
    return lists, outside, messages


def parse_presets(text):
    """Return ({list name: set of onion hosts}, [messages])."""
    text = strip_comments(text, '--', '{-', '-}')
    lists, messages = {}, []
    for name in (ENABLED, DISABLED, FLUX):
        match = re.search(r'^' + re.escape(name) + r'\s*=', text, re.M)
        bracket = text.find('[', match.end()) if match else -1
        close = closing(text, bracket, '[', ']') if bracket >= 0 else None
        if close is None:
            messages.append(f'{name} not found in the presets file')
            continue
        hosts = set()
        for entry in STRING.findall(text[bracket:close]):
            if entry.startswith('smp://') and '@' in entry:
                hosts.update(h for h in entry.split('@', 1)[1].split(',') if h.endswith('.onion'))
        lists[name] = hosts
    return lists, messages


def check(swift_text, presets_text):
    """Return one message per failed rule; an empty list means the probe matches the presets."""
    probe, outside, messages = parse_swift(swift_text)
    presets, preset_messages = parse_presets(presets_text)
    messages += preset_messages
    # A missing list is reported above; its literals would only repeat it as "outside".
    if len(probe) == len(SWIFT_LISTS):
        messages += [f'{host} is in TorSOCKSProbe.run(port:timeout:) outside the probe lists' for host in outside]
    homes = {'relays': (ENABLED, 'not an enabled SimpleX preset'),
             'otherOperatorRelays': (FLUX, 'not a Flux preset')}
    for name, hosts in probe.items():
        if not hosts:
            messages.append(f'{name} is empty')
        for host in sorted({h for h in hosts if hosts.count(h) > 1}):
            messages.append(f'{host} is listed twice in {name}')
        home, complaint = homes[name]
        for host in dict.fromkeys(hosts):
            if not ONION.fullmatch(host):
                messages.append(f'{host} in {name} is not a v3 onion address')
            elif host in presets.get(DISABLED, ()):
                messages.append(f'{host} in {name} is a disabled preset ({DISABLED})')
            elif home in presets and host not in presets[home]:
                messages.append(f'{host} in {name} is {complaint} ({home})')
    if len(probe) == len(SWIFT_LISTS):
        for host in sorted(set(probe['relays']) & set(probe['otherOperatorRelays'])):
            messages.append(f'{host} is in both probe lists')
    return messages


def self_test():
    s1, s2, f1, f2, d1, x1 = (c * 56 + '.onion' for c in 'abcdef')
    short = 'g' * 55 + '.onion'
    swift = (
        'enum TorSOCKSProbe {\n'
        '    @MainActor\n'
        '    static func run(port: UInt16, timeout timeoutInterval: TimeInterval) async throws -> Bool {\n'
        '        // Enabled SimpleX presets.\n'
        '        let relays = [\n'
        f'            "{s1}",\n'
        f'            "{s2}"\n'
        '        ]\n'
        '        let otherOperatorRelays = [\n'
        f'            "{f1}",\n'
        f'            "{f2}"\n'
        '        ]\n'
        '        return try await firstReachable(relays, port: 443, through: port, timeout: timeoutInterval,\n'
        '                                        then: otherOperatorRelays, after: 3)\n'
        '    }\n'
        '\n'
        '    // Outside run(port:timeout:), so never read.\n'
        f'    static let elsewhere = "{x1}"\n'
        '}\n'
    )
    presets = (
        f'{ENABLED} :: NonEmpty SMPServer\n'
        f'{ENABLED} =\n'
        f'  [ "smp://k1=@smp8.example,{s1}",\n'
        f'    "smp://h--k2=@smp9.example,{s2}"\n'
        '  ]\n'
        '\n'
        f'{DISABLED} :: NonEmpty SMPServer\n'
        f'{DISABLED} =\n'
        f'  [ "smp://k3=@smp4.example,{d1}"\n'
        '  ]\n'
        '\n'
        "fluxSMPServers :: [NewUserServer 'PSMP]\n"
        f"fluxSMPServers = map (presetServer' True) (L.toList {FLUX})\n"
        '\n'
        f'{FLUX} :: NonEmpty SMPServer\n'
        f'{FLUX} =\n'
        f'  [ "smp://k4=@smp1.flux.example,{f1}",\n'
        f'    "smp://k5=@smp2.flux.example,{f2}"\n'
        '  ]\n'
    )
    relays_block = f'let relays = [\n            "{s1}",\n            "{s2}"\n        ]'
    other_block = f'let otherOperatorRelays = [\n            "{f1}",\n            "{f2}"\n        ]'
    one_line = swift.replace(relays_block, f'let relays = ["{s1}", "{s2}"] // note').replace(
        other_block, f'let otherOperatorRelays = ["{f1}", "{f2}"] // note')
    cases = [
        ('valid pair', swift, presets, None),
        ('relays empty', swift.replace(relays_block, 'let relays: [String] = []'), presets,
         ['relays is empty']),
        ('55-character host', swift.replace(s1, short), presets, ['not a v3 onion address', short]),
        ('relays host not enabled', swift.replace(s1, x1), presets, ['not an enabled SimpleX preset', x1]),
        ('other host not Flux', swift.replace(f1, x1), presets, ['not a Flux preset', x1]),
        ('probe host disabled', swift,
         presets.replace(f'"smp://k3=@smp4.example,{d1}"', f'"smp://k3=@smp4.example,{d1}",\n    "smp://k6=@smp8.example,{s1}"'),
         ['disabled preset', s1]),
        ('host in both lists', swift.replace(f'"{f2}"', f'"{s1}"'),
         presets.replace(f'smp2.flux.example,{f2}"', f'smp2.flux.example,{f2}",\n    "smp://k7=@smp3.flux.example,{s1}"'),
         ['in both probe lists', s1]),
        ('host twice in relays', swift.replace(f'"{s2}"', f'"{s1}"'), presets, ['listed twice', s1]),
        ('Flux list renamed', swift, presets.replace(f'{FLUX} =', 'fluxSMPServersRenamed_ ='),
         [f'{FLUX} not found']),
        ('otherOperatorRelays renamed', swift.replace('let otherOperatorRelays =', 'let laterRelays ='), presets,
         ['otherOperatorRelays not found']),
        ('Haskell entry commented out', swift,
         presets.replace(f'[ "smp://k1=@smp8.example,{s1}",', f'[ -- "smp://k1=@smp8.example,{s1}",'),
         ['not an enabled SimpleX preset', s1]),
        ('Swift lists on one line with comment', one_line, presets, None),
        ('third list in run', swift.replace('        return try await', f'        let spare = ["{d1}"]\n        return try await'),
         presets, ['outside the probe lists', d1]),
    ]
    failed = []
    for name, swift_text, presets_text, expected in cases:
        messages = check(swift_text, presets_text)
        if expected is None:
            ok = messages == []
        else:
            ok = len(messages) == 1 and all(part in messages[0] for part in expected)
        if not ok:
            failed.append(f'  {name}: expected {expected or "no messages"}, got {messages}')
    if failed:
        print(f'verify-tor-probe-relays self-test failed: {len(failed)} of {len(cases)} cases')
        print('\n'.join(failed))
        return 1
    print(f'verify-tor-probe-relays self-test passed: {len(cases)} cases')
    return 0


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--self-test', action='store_true', help='Run the rules against inline fixtures')
    parser.add_argument('--swift', type=Path, help=f'Swift file to read (default: {SWIFT_PATH})')
    parser.add_argument('--presets', type=Path, help=f'Haskell presets to read (default: {PRESETS_PATH})')
    args = parser.parse_args()
    if args.self_test:
        sys.exit(self_test())
    root = Path(__file__).resolve().parents[2]
    texts = []
    for path in (args.swift or root / SWIFT_PATH, args.presets or root / PRESETS_PATH):
        try:
            texts.append(path.read_text(encoding='utf-8'))
        except (OSError, UnicodeDecodeError) as error:
            print(f'Cannot read {path}: {getattr(error, "strerror", None) or error}', file=sys.stderr)
            sys.exit(2)
    messages = check(*texts)
    if messages:
        print('Tor probe relays do not match the presets:', file=sys.stderr)
        for message in messages:
            print(f'  {message}', file=sys.stderr)
        sys.exit(1)
    probe = parse_swift(texts[0])[0]
    print(f'Tor probe relays match the presets: {len(probe["relays"])} SimpleX, '
          f'{len(probe["otherOperatorRelays"])} Flux.')
