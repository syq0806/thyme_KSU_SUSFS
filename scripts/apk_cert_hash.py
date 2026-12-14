#!/usr/bin/env python3
"""计算 APK 签名块里第一张证书的 (size, sha256)，与 KSUN 内核的算法完全一致。

内核侧参考：KernelSU-Next/kernel/manager/apk_sign.c
  - 定位 EOCD -> CD offset/size
  - pairs_end = cd_offset - 0x18
  - size_of_block(8) + magic "APK Sig Block 42"(16)
  - 头部 size_of_block_at_head(8) 必须相等
  - 逐个 (size_of_pair u64, id u32, value) 对
  - id == 0x7109871a (v2) 时：
        signers(len u32) -> signer(len u32) -> signed data(len u32) -> digests(len u32)
        再在 signed data 内：certificates(len u32) -> 第一张证书(u32 长度 + DER)
    证书长度必须 == expected_size，SHA-256(cert) 必须 == expected_hash
用法: apk_cert_hash.py <apk>
"""
import hashlib
import struct
import sys

V2_ID = 0x7109871A
APK_SIG_MAGIC = b"APK Sig Block 42"


def find_eocd(data):
    # EOCD: 0x06054b50，最小 22 字节
    max_back = min(len(data), 0xFFFF + 22)
    start = len(data) - max_back
    j = data.rfind(b"PK\x05\x06", start)
    while j != -1:
        comment_len = struct.unpack_from('<H', data, j + 20)[0]
        if j + 22 + comment_len == len(data):
            return j
        j = data.rfind(b"PK\x05\x06", start, j)
    return -1


def u32(d, p):
    return struct.unpack_from('<I', d, p)[0], p + 4


def read_len_prefixed(d, p, end):
    """返回 (value_start, value_end)，长度是 u32。"""
    if p + 4 > end:
        raise ValueError('len 越界')
    ln, p = u32(d, p)
    if p + ln > end:
        raise ValueError('value 越界')
    return p, p + ln


def extract_cert(data):
    eocd = find_eocd(data)
    if eocd < 0:
        raise ValueError('找不到 EOCD')

    cd_size, p = u32(data, eocd + 12)
    cd_offset, p = u32(data, eocd + 16)

    # 内核的判据：cd_size == eocd_offset - cd_offset（CD 起点到 EOCD 起点的距离）
    if cd_offset < 0x20 or cd_size != eocd - cd_offset:
        raise ValueError(f'CD 尺寸/偏移不一致 (cd_size={cd_size}, cd_offset={cd_offset}, eocd={eocd})')

    pairs_end = cd_offset - 0x18
    size_of_block = struct.unpack_from('<Q', data, pairs_end)[0]
    if data[pairs_end + 8:pairs_end + 24] != APK_SIG_MAGIC:
        raise ValueError('没有 APK Sig Block 42')

    pos = cd_offset - size_of_block - 0x8
    size_at_head = struct.unpack_from('<Q', data, pos)[0]
    if size_at_head != size_of_block:
        raise ValueError('size_of_block 头尾不一致')

    pos += 8
    while pos < pairs_end:
        size_of_pair = struct.unpack_from('<Q', data, pos)[0]
        pos += 8
        pair_end = pos + size_of_pair
        if size_of_pair < 4 or pair_end > pairs_end:
            raise ValueError('pair 越界')
        pid = struct.unpack_from('<I', data, pos)[0]
        pos += 4
        if pid == V2_ID:
            vstart, vend = read_len_prefixed(data, pos, pair_end)      # signers
            sstart, send = read_len_prefixed(data, vstart, vend)        # signer
            dstart, dend = read_len_prefixed(data, sstart, send)        # signed data
            # signed data 的第一个成员是 digests（length-prefixed 序列），
            # 读完后位置恰好落在 certificates 序列上。
            dgstart, dgend = read_len_prefixed(data, dstart, dend)      # digests
            cstart, cend = read_len_prefixed(data, dgend, dend)         # certificates
            # certificates 序列内：u32 长度 + 第一张 DER 证书
            clen, cpos = u32(data, cstart)
            cert = data[cpos:cpos + clen]
            return clen, cert
        pos = pair_end
    raise ValueError('没找到 v2 签名块（id 0x7109871a）')


DEFAULT_SIZE = 998
DEFAULT_HASH = '79e590113c4c4c0c222978e413a5faa801666957b1212a328e46c00c69821bf7'


def parse_kbuild(path):
    """从 KSUN 的 kernel/Kbuild 里读出内核期望的 manager 证书 (size, sha256)。

    这样 CI 里校验用的期望值始终跟着内核源码走，
    上游改了 KSU_NEXT_MANAGER_HASH 就一定会被这一关挡住。
    """
    import re
    kb = open(path, encoding='utf-8', errors='replace').read()
    h = re.search(r'KSU_NEXT_MANAGER_HASH\s*:?=\s*([0-9a-f]{64})', kb)
    s = re.search(r'KSU_NEXT_MANAGER_SIZE\s*:?=\s*(0x[0-9a-fA-F]+|[0-9]+)', kb)
    if not h or not s:
        raise ValueError(f'无法从 {path} 解析 KSU_NEXT_MANAGER_HASH/SIZE')
    return int(s.group(1), 0), h.group(1)


def main():
    args = sys.argv[1:]
    if not args:
        print('用法: apk_cert_hash.py <apk> [期望size] [期望sha256]', file=sys.stderr)
        print('     apk_cert_hash.py <apk> --kbuild <kernel/Kbuild>', file=sys.stderr)
        return 1

    path = args[0]
    exp_size, exp_hash = DEFAULT_SIZE, DEFAULT_HASH

    if len(args) >= 3 and args[1] == '--kbuild':
        try:
            exp_size, exp_hash = parse_kbuild(args[2])
        except Exception as e:
            print(f'!! {e}', file=sys.stderr)
            return 1
        print(f'(期望值取自 {args[2]})')
    elif len(args) >= 3:
        exp_size = int(args[1], 0)
        exp_hash = args[2]

    with open(path, 'rb') as f:
        data = f.read()
    try:
        size, cert = extract_cert(data)
    except Exception as e:
        print(f'!! 解析失败: {e}', file=sys.stderr)
        return 1
    digest = hashlib.sha256(cert).hexdigest()
    print(f'apk                = {path}')
    print(f'certificate size   = {size} (0x{size:x})')
    print(f'certificate sha256 = {digest}')
    print()
    print(f'内核期望 size      = {exp_size} (0x{exp_size:x})')
    print(f'内核期望 sha256    = {exp_hash}')
    print()
    ok = (size == exp_size and digest == exp_hash)
    print('✅ 与内核期望一致' if ok else '❌ 与内核期望不一致（需在编译时覆盖 KSU_NEXT_MANAGER_HASH/SIZE）')
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
