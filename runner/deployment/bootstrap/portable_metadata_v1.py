"""Extend the immutable classic verifier for the standalone Linux runtime."""


def portable_reader(read_classic, json_module, unique_pairs, require):
    def read(raw):
        require(type(raw) is bytes and len(raw) <= 256 * 1024)
        candidate = json_module.loads(raw, object_pairs_hook=unique_pairs)
        target = candidate['target']
        if target.get('distribution') != 'portable':
            return read_classic(raw)
        require(target['distributionVersion'] == '1' and target['arch'] == 'x86_64'
                and type(target['minSystemd']) is int and target['minSystemd'] == 255)
        # Both packages use the Python 3.13 GNU schema. Validate every common
        # field and file record using the same verifier used by installed Nodes.
        classic_target = dict(target, distribution='debian', distributionVersion='13', minSystemd=257)
        normalized = json_module.dumps(dict(candidate, target=classic_target), separators=(',', ':')).encode()
        read_classic(normalized)
        return candidate
    return read
