#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""patch_vermagic.py —— 改写内核模块 .modinfo 里的 vermagic（纯标准库，无需 objcopy）。

背景：cvchg.ko 是在一加13 的内核树里编出来的，vermagic 形如
      6.6.118-4k-g6028f47fadda SMP preempt mod_unload modversions aarch64
而本机（realme RMX6699 / ColorOS 17）内核实为
      6.6.118-android15-8-gb1422e39c313-abogki552867473-4k SMP preempt mod_unload modversions aarch64
把 release 段替换为本机 `uname -r` 之后，内核才会进入后面的符号 CRC 校验；
CRC 或结构体布局不匹配时 insmod 会直接失败（不会加载半截模块），属于安全失败。

用法：
  python3 src/patch_vermagic.py --release 6.6.118-android15-8-xxxx-4k 产物/cvchg.ko 产物/cvchg/bin/cvchg.ko
  python3 src/patch_vermagic.py --release 6.6.118-xxxx --flags "SMP preempt mod_unload aarch64" 文件...
"""

import argparse
import struct
import sys

SHT_STRTAB = 3


class Elf64:
    def __init__(self, path):
        with open(path, "rb") as f:
            self.data = bytearray(f.read())
        d = self.data
        if len(d) < 64 or d[:4] != b"\x7fELF":
            raise ValueError("not an ELF file: %s" % path)
        if d[4] != 2 or d[5] != 1:
            raise ValueError("only little-endian ELF64 supported: %s" % path)
        (self.e_shoff,) = struct.unpack_from("<Q", d, 0x28)
        (self.e_shentsize,) = struct.unpack_from("<H", d, 0x3A)
        (self.e_shnum,) = struct.unpack_from("<H", d, 0x3C)
        (self.e_shstrndx,) = struct.unpack_from("<H", d, 0x3E)
        if self.e_shentsize != 64:
            raise ValueError("unexpected e_shentsize=%d: %s" % (self.e_shentsize, path))
        if not self.e_shoff or not self.e_shnum:
            raise ValueError("no section headers: %s" % path)
        self.sections = []
        for i in range(self.e_shnum):
            off = self.e_shoff + i * self.e_shentsize
            name, typ, flags, addr, offset, size, link, info, align, entsize = struct.unpack_from(
                "<IIQQQQIIQQ", d, off)
            self.sections.append({
                "index": i, "name_off": name, "type": typ, "flags": flags, "addr": addr,
                "offset": offset, "size": size, "link": link, "info": info,
                "align": align, "entsize": entsize, "hdr_off": off,
            })
        self.shstrtab = self._strtab(self.e_shstrndx)
        for s in self.sections:
            s["name"] = self._cstr(self.shstrtab, s["name_off"])

    def _strtab(self, idx):
        s = self.sections[idx]
        return bytes(self.data[s["offset"]:s["offset"] + s["size"]])

    @staticmethod
    def _cstr(blob, off):
        end = blob.find(b"\x00", off)
        if end < 0:
            end = len(blob)
        return blob[off:end].decode("utf-8", "replace")

    def find(self, name):
        for s in self.sections:
            if s["name"] == name:
                return s
        return None

    def payload(self, sec):
        return bytes(self.data[sec["offset"]:sec["offset"] + sec["size"]])

    def _set_section(self, sec, payload):
        """就地覆盖（放得下）或追加到文件尾并改段头（放不下）。"""
        if len(payload) <= sec["size"]:
            start = sec["offset"]
            self.data[start:start + sec["size"]] = payload + b"\x00" * (sec["size"] - len(payload))
            return sec["offset"]
        # 放到文件尾，1 字节对齐即可（.modinfo 的 sh_addralign 为 1）
        new_off = len(self.data)
        self.data += payload
        struct.pack_into("<QQ", self.data, sec["hdr_off"] + 0x18, new_off, len(payload))
        return new_off

    def save(self, path):
        with open(path, "wb") as f:
            f.write(self.data)


def split_modinfo(payload):
    out = []
    for chunk in payload.split(b"\x00"):
        if chunk:
            out.append(chunk)
    return out


def patch(path, release, flags):
    elf = Elf64(path)
    sec = elf.find(".modinfo")
    if sec is None:
        raise ValueError("%s: 没有 .modinfo 段，不是内核模块？" % path)
    strings = split_modinfo(elf.payload(sec))
    old = None
    new_strings = []
    for s in strings:
        if s.startswith(b"vermagic="):
            old = s.split(b"=", 1)[1].decode("utf-8", "replace")
            rest = old.split(" ", 1)
            tail = flags if flags is not None else (rest[1] if len(rest) > 1 else "")
            new = release + ((" " + tail) if tail else "")
            new_strings.append(("vermagic=" + new).encode())
        else:
            new_strings.append(s)
    if old is None:
        raise ValueError("%s: .modinfo 里没有 vermagic 条目" % path)
    if old == release or old.startswith(release + " "):
        print("[vermagic] %s 已是目标值，跳过: %s" % (path, old))
        return 0
    body = b"".join(s + b"\x00" for s in new_strings)
    off = elf._set_section(sec, body)
    elf.save(path)
    # 回读校验
    check = Elf64(path)
    got = None
    for s in split_modinfo(check.payload(check.find(".modinfo"))):
        if s.startswith(b"vermagic="):
            got = s.split(b"=", 1)[1].decode("utf-8", "replace")
    if not got or not got.startswith(release):
        raise ValueError("%s: 回读校验失败（vermagic=%r）" % (path, got))
    print("[vermagic] %s" % path)
    print("    old: %s" % old)
    print("    new: %s  (modinfo@0x%x)" % (got, off))
    return 0


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("--release", required=True, help="目标内核 release，即 uname -r 的完整字符串")
    ap.add_argument("--flags", default=None, help="vermagic 尾部标志，默认沿用原值（SMP preempt mod_unload modversions aarch64）")
    ap.add_argument("files", nargs="+")
    a = ap.parse_args(argv)
    rc = 0
    for f in a.files:
        try:
            patch(f, a.release, a.flags)
        except Exception as exc:  # noqa: BLE001
            print("[vermagic] FAIL %s: %s" % (f, exc), file=sys.stderr)
            rc = 1
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
