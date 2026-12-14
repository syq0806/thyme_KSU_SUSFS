#!/usr/bin/env python3
"""试多种 v2 签名块解析方式，输出候选证书 (size, sha256)。

用途：用「已知期望值」的官方 APK 校准出与内核一致的那一种解析方式，
再拿去判断别的 APK。
"""
import hashlib
import struct
import sys

V2_ID = 0x7109871A
APK_SIG_MAGIC = b"APK Sig Block 42"


def find_eocd(data):
    j = data.rfind(b'PK\x05\x06')
    while j != -1:
        cl = struct.unpack_from('<H', data, j + 20)[0]
        if j + 22 + cl == len(data):
            return j
        j = data.rfind(b'PK\x05\x06', 0, j)
    return -1


def lp(d, p):
    """length-prefixed: u32 len 后跟内容，返回 (start, end)。"""
    ln = struct.unpack_from('<I', d, p)[0]
    return p + 4, p + 4 + ln


def candidates(data):
    eocd = find_eocd(data)
    if eocd < 0:
        return []
    cd_size = struct.unpack_from('<I', data, eocd + 12)[0]
    cd_offset = struct.unpack_from('<I', data, eocd + 16)[0]
    if cd_offset < 0x20 or cd_size != eocd - cd_offset:
        return []
    pairs_end = cd_offset - 0x18
    size_of_block = struct.unpack_from('<Q', data, pairs_end)[0]
    if data[pairs_end + 8:pairs_end + 24] != APK_SIG_MAGIC:
        return []
    pos = cd_offset - size_of_block - 0x8
    if struct.unpack_from('<Q', data, pos)[0] != size_of_block:
        return []
    pos += 8
    out = []
    while pos < pairs_end:
        size_of_pair = struct.unpack_from('<Q', data, pos)[0]
        pos += 8
        pair_end = pos + size_of_pair
        pid = struct.unpack_from('<I', data, pos)[0]
        pos += 4
        if pid == V2_ID:
            # signers -> signer -> signed data -> digests
            ss, se = lp(data, pos)
            g1, g2 = lp(data, ss)          # signer
            sd_s, sd_e = lp(data, g1)      # signed data
            dg_s, dg_e = lp(data, sd_s)    # digests
            out.append(('digests_end', dg_e))
            out.append(('sd_start', sd_s))
            out.append(('signed_data_end', sd_e))
            out.append(('signer_start', g1))
            out.append(('signer_end', g2))
        pos = pair_end
    return out


def try_reads(data):
    """在 v2 块内尝试各种「证书位置」的读法，收集候选证书。"""
    eocd = find_eocd(data)
    cd_offset = struct.unpack_from('<I', data, eocd + 16)[0]
    pairs_end = cd_offset - 0x18
    size_of_block = struct.unpack_from('<Q', data, pairs_end)[0]
    pos = cd_offset - size_of_block - 0x8 + 8
    while pos < pairs_end:
        size_of_pair = struct.unpack_from('<Q', data, pos)[0]
        pos += 8
        pair_end = pos + size_of_pair
        pid = struct.unpack_from('<I', data, pos)[0]
        pos += 4
        if pid == V2_ID:
            ss, se = lp(data, pos)
            g1, g2 = lp(data, ss)
            sd_s, sd_e = lp(data, g1)
            dg_s, dg_e = lp(data, sd_s)

            spots = {
                'at_digests_end': dg_e,
                'at_signed_data_start': sd_s,
                'at_signed_data_end': sd_e,
                'at_signer_start': g1,
            }
            results = []
            for name, p in spots.items():
                for how in ('lenpref', 'raw_u32'):
                    try:
                        if how == 'lenpref':
                            cs, ce = lp(data, p)
                            clen = struct.unpack_from('<I', data, cs)[0]
                            cert = data[cs + 4:cs + 4 + clen]
                        else:
                            clen = struct.unpack_from('<I', data, p)[0]
                            cert = data[p + 4:p + 4 + clen]
                        if 0 < clen <= 4096:
                            results.append((name, how, clen,
                                            hashlib.sha256(cert).hexdigest()))
                    except Exception:
                        pass
            return results
        pos = pair_end
    return []


def main():
    for path in sys.argv[1:]:
        print(f'===== {path} =====')
        data = open(path, 'rb').read()
        for name, how, clen, dig in try_reads(data):
            mark = '  <<< 与内核期望一致' if (
                clen == 998 and dig == '79e590113c4c4c0c222978e413a5faa801666957b1212a328e46c00c69821bf7') else ''
            print(f'  {name:<24} {how:<9} size={clen:<6} sha256={dig}{mark}')
        print()


if __name__ == '__main__':
    main()
