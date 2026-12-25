"""Sample first and last locally available encrypted segments from 20 playlists."""
import json, re, subprocess
from pathlib import Path
from urllib.parse import urlsplit, unquote
root = Path(__file__).resolve().parents[2] / 'Library/nice_cache'
results = []
playlists_tested = 0
for playlist in sorted(root.rglob('*.m3u8')):
    files = {}
    for path in playlist.parent.rglob('*'):
        if path.is_file(): files.setdefault(path.name, []).append(path)
    sequence, key, iv = 0, None, None
    candidates = []
    for line in playlist.read_text().splitlines():
        line = line.strip()
        if line.startswith('#EXT-X-MEDIA-SEQUENCE:'): sequence = int(line.split(':', 1)[1])
        elif line.startswith('#EXT-X-KEY:'):
            attrs = dict(re.findall(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)', line.split(':', 1)[1]))
            key = None
            if attrs.get('METHOD') == 'AES-128':
                name = unquote(urlsplit(attrs.get('URI', '').strip('"')).path).split('/')[-1]
                matches = files.get(name, [])
                if len(matches) == 1: key = matches[0]
            iv = attrs.get('IV')
        elif line and not line.startswith('#'):
            name = unquote(urlsplit(line).path).split('/')[-1]
            matches = files.get(name, [])
            if key and len(matches) == 1:
                candidates.append((matches[0], key, iv or hex(sequence), sequence))
            sequence += 1
    if not candidates: continue
    selected = [candidates[0]] + ([candidates[-1]] if len(candidates) > 1 else [])
    for segment, keyfile, iv, sequence in selected:
        keybytes = keyfile.read_bytes()
        record = {'playlist': str(playlist.relative_to(root)), 'segment': segment.name, 'sequence': sequence, 'key_bytes': len(keybytes)}
        if len(keybytes) != 16:
            record['result'] = 'invalid_key_length'; results.append(record); continue
        proc = subprocess.run(['openssl', 'enc', '-d', '-aes-128-cbc', '-K', keybytes.hex(), '-iv', f'{int(iv,16):032x}', '-in', str(segment)], capture_output=True)
        data = proc.stdout
        aligned = len(data) > 0 and len(data) % 188 == 0
        sync = aligned and all(data[i] == 0x47 for i in range(0, len(data), 188))
        pids = sorted({((data[i+1] & 31) << 8) | data[i+2] for i in range(0, len(data)-187,188)}) if sync else []
        record.update({'aes_padding_valid': proc.returncode == 0, 'decrypted_bytes': len(data), 'ts_188_byte_alignment': aligned, 'all_ts_sync_bytes_valid': sync, 'has_PAT_PID_0': 0 in pids, 'pids': pids, 'result': 'pass' if proc.returncode == 0 and sync and 0 in pids else 'fail'})
        results.append(record)
    playlists_tested += 1
    if playlists_tested >= 20: break
report = {'method': 'OpenSSL AES-128-CBC with PKCS#7 padding; playlist IV or media sequence encoded as 128-bit big-endian IV; check every 188-byte MPEG-TS sync byte and PAT PID presence', 'playlists_tested': playlists_tested, 'segments_tested': len(results), 'passed': sum(r['result'] == 'pass' for r in results), 'results': results}
output = Path(__file__).with_name('decryption-report.json')
output.write_text(json.dumps(report, ensure_ascii=False, indent=2))
print(json.dumps({k:v for k,v in report.items() if k != 'results'}, ensure_ascii=False, indent=2))
for r in results:
    if r['result'] != 'pass': print(r)
