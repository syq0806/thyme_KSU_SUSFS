#!/usr/bin/env python3
"""校验 manager APK 的 uapi 版本与内核上报的一致。

背景
----
KernelSU-Next 的 manager 有两个版本号：

  * 内核上报的 uapi_version  —— 内核侧 uapi/supercall.h 里的 KERNEL_SU_UAPI_VERSION
  * manager 自己的 managerUAPIVersion —— manager 编译时的常量

manager 的 `Natives.isFullFeatured()` 要求两者相等：

    val isFullFeatured: Boolean
        get() = isManager && kernelUAPIVersion == managerUAPIVersion && rootAvailable()

不相等时 manager 会进入「降级模式」：底部导航里需要 root 的入口被隐藏。

本工程用的是 KernelSU-Next 的 **legacy 分支**（专为非 GKI / 老内核准备），
它的 uapi 是 6；而官方 v3.4.2 release 的 manager 是 uapi=5 —— 对不上。
所以 CI 必须取 uapi=6 的 manager 构建，并在流水线里硬校验这一点。

原理
----
manager APK 里带 `lib/arm64-v8a/libkernelsu.so`（JNI 层）。
`Natives.getManagerUAPIVersion` 是个返回常量的 JNI 函数，
编译出来就是一条 `mov w0, #<imm>`（arm64 MOVZ 编码）。

本脚本直接解析 ELF：
  1. 找 .dynsym / .dynstr
  2. 定位符号 Java_com_rifsxd_ksunext_Natives_getManagerUAPIVersion 的 st_value
  3. 把虚拟地址换算成文件偏移，读前 4 字节
  4. 解 arm64 MOVZ（0x52800000 掩码）取立即数
     顺带支持 x86_64 的 `mov eax, imm32`（0xB8 掩码）

用法
----
    check_manager_uapi.py <apk> --uapi-header <uapi/supercall.h>
    check_manager_uapi.py <apk>            # 只打印实际值，不做比对
"""
import io
import re
import struct
import sys
import zipfile

# arm64: MOVZ Wd, #imm16  ->  sf=0 op=10 100101 hw=00 imm16 Rd
ARM64_MOVZ_W_MASK = 0xFF800000
ARM64_MOVZ_W_VAL = 0x52800000
# x86_64: B8+rd id  ->  mov r32, imm32
X86_MOV_EAX_MASK = 0xFF
X86_MOV_EAX_VAL = 0xB8

SYMBOL_NAME = 'Java_com_rifsxd_ksunext_Natives_getManagerUAPIVersion'
LIBS = ('lib/arm64-v8a/libkernelsu.so', 'lib/x86_64/libkernelsu.so')

SHT_STRTAB = 3
SHT_DYNSYM = 11


class ElfError(Exception):
    pass


def _elf_bytes(blob):
    """从 ELF 里挖出目标符号的立即数。"""
    if blob[:4] != b'\x7fELF':
        raise ElfError('不是 ELF 文件')
    if blob[4] != 2:
        raise ElfError('不是 ELF64')
    little = blob[5] == 1
    end = '<' if little else '>'

    e_shoff = struct.unpack_from(end + 'Q', blob, 0x28)[0]
    e_shentsize = struct.unpack_from(end + 'H', blob, 0x3A)[0]
    e_shnum = struct.unpack_from(end + 'H', blob, 0x3C)[0]
    if not e_shoff or not e_shnum:
        raise ElfError('没有 section header')

    sections = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        (sh_name, sh_type, sh_flags, sh_addr, sh_offset,
         sh_size, sh_link, sh_info, sh_align, sh_entsize) = struct.unpack_from(
            end + 'IIQQQQIIQQ', blob, off)
        sections.append(dict(name=sh_name, type=sh_type, addr=sh_addr,
                             offset=sh_offset, size=sh_size,
                             link=sh_link, entsize=sh_entsize))

    dynsym = next((s for s in sections if s['type'] == SHT_DYNSYM), None)
    if not dynsym:
        raise ElfError('没有 .dynsym')
    dynstr = sections[dynsym['link']]
    if dynstr['type'] != SHT_STRTAB:
        raise ElfError('.dynsym 的字符串表不对')

    strtab = blob[dynstr['offset']:dynstr['offset'] + dynstr['size']]
    sym_size = dynsym['entsize'] or 24
    count = dynsym['size'] // sym_size

    target = None
    for i in range(count):
        off = dynsym['offset'] + i * sym_size
        st_name, st_info, st_other, st_shndx = struct.unpack_from(end + 'IBBH', blob, off)
        st_value = struct.unpack_from(end + 'Q', blob, off + 8)[0]
        if st_name == 0:
            continue
        end_idx = strtab.find(b'\0', st_name)
        name = strtab[st_name:end_idx].decode('utf-8', 'replace')
        if name == SYMBOL_NAME:
            target = st_value
            break
    if target is None:
        raise ElfError(f'找不到符号 {SYMBOL_NAME}')

    # 虚拟地址 -> 文件偏移
    for s in sections:
        if s['type'] == 8:  # SHT_NOBITS
            continue
        if s['addr'] <= target < s['addr'] + s['size']:
            fo = s['offset'] + (target - s['addr'])
            return decode_imm(blob[fo:fo + 8])
    raise ElfError(f'地址 0x{target:x} 不在任何 section 内')


def decode_imm(code):
    """从函数开头几条指令里解出返回的整数常量。"""
    insn = struct.unpack_from('<I', code, 0)[0]
    if (insn & ARM64_MOVZ_W_MASK) == ARM64_MOVZ_W_VAL:
        imm = (insn >> 5) & 0xFFFF
        rd = insn & 0x1F
        if rd == 0:
            return imm
        # movz w0, #imm ; ... 仍可接受（返回值在 w0）
        return imm
    if (insn & X86_MOV_EAX_MASK) == X86_MOV_EAX_VAL:
        return struct.unpack_from('<i', code, 1)[0]
    raise ElfError(f'无法识别的指令 0x{insn:08x}')


def apk_uapi_version(apk_path):
    with zipfile.ZipFile(apk_path) as z:
        names = set(z.namelist())
        for lib in LIBS:
            if lib not in names:
                continue
            try:
                return _elf_bytes(z.read(lib))
            except ElfError:
                continue
    raise ElfError('APK 里没有可用的 libkernelsu.so')


def expected_uapi(header_path):
    """从 uapi/supercall.h 里读内核上报的 uapi 版本。

    legacy 分支与 dev 分支的写法不一样，两种都要认：

        #define KERNEL_SU_UAPI_VERSION 6          <- legacy 分支
        static const __u32 KERNEL_SU_UAPI_VERSION = 5;   <- dev 分支
    """
    txt = open(header_path, encoding='utf-8', errors='replace').read()
    m = re.search(r'KERNEL_SU_UAPI_VERSION\s*[:=]?\s*(\d+)', txt)
    if not m:
        raise ValueError(f'无法从 {header_path} 解析 KERNEL_SU_UAPI_VERSION')
    return int(m.group(1))


def main():
    args = sys.argv[1:]
    if not args:
        print('用法: check_manager_uapi.py <apk> [--uapi-header <uapi/supercall.h>]',
              file=sys.stderr)
        return 1
    apk = args[0]
    header = None
    if '--uapi-header' in args:
        header = args[args.index('--uapi-header') + 1]

    try:
        actual = apk_uapi_version(apk)
    except Exception as e:
        print(f'!! 读取 manager 的 uapi 版本失败: {e}', file=sys.stderr)
        return 1

    print(f'apk              = {apk}')
    print(f'managerUAPIVersion = {actual}')

    if not header:
        print('(未给 --uapi-header，只报告实际值)')
        return 0

    try:
        exp = expected_uapi(header)
    except Exception as e:
        print(f'!! {e}', file=sys.stderr)
        return 1

    print(f'内核 KERNEL_SU_UAPI_VERSION = {exp}   (取自 {header})')
    if actual == exp:
        print('✅ uapi 版本一致，manager 会以「完整功能」模式运行')
        return 0
    print('❌ uapi 版本不一致！manager 的 isFullFeatured() 会为 false，'
          '需要 root 的功能入口会被隐藏')
    return 1


if __name__ == '__main__':
    sys.exit(main())
