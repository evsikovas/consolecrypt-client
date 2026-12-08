"""Version 2 portable systemd kit. Leave all installed v1 verifiers frozen."""


def portable_reader(read_classic, json_module, unique_pairs, require):
    def read(raw):
        require(type(raw) is bytes and len(raw) <= 256 * 1024)
        candidate = json_module.loads(raw, object_pairs_hook=unique_pairs)
        target = candidate['target']
        if target.get('distribution') != 'portable':
            return read_classic(raw)
        require(target['arch'] in ('x86_64', 'aarch64') and target['distributionVersion'] == '2'
                and type(target['minSystemd']) is int and target['minSystemd'] == 249)
        classic = dict(target, distribution='debian', distributionVersion='13', minSystemd=257, arch='x86_64')
        read_classic(json_module.dumps(dict(candidate, target=classic), separators=(',', ':')).encode())
        return candidate
    return read
