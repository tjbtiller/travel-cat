#!/usr/bin/env python3
"""slider-binding.py — which handler does a physical button reach on this board?

Read from the artifacts the image ships, nothing typed in by hand:
  1. the device tree (appended to the kernel in the sysupgrade image): the gpio-keys buttons —
     each one's DT label, linux,code and linux,input-type
  2. gpio-button-hotplug.ko — the only button driver the image ships. Its uevent says
     BUTTON=<button_map name looked up by linux,code>; the DT label is never reported (it is only
     the GPIO line's consumer name), and a code outside the table makes the probe fail
  3. /etc/hotplug.json — procd's rule from SUBSYSTEM=button + BUTTON to the script it execs
Prints one JSON document. Exits non-zero when a shipped rc.button handler is a name the kernel
can never report, or a DT button cannot reach a handler at all.

usage: slider-binding.py <sysupgrade.bin> <rootfs> [<rc.button dir>...]
  <rootfs>      the image's extracted root (lib/modules, etc/hotplug.json, etc/rc.button)
  extra dirs    rc.button directories overlaid on it (this repo's files/etc/rc.button)
"""
import glob
import json
import lzma
import os
import re
import struct
import sys

FDT_MAGIC = 0xD00DFEED
EV_KEY, EV_SW = 1, 5
STOCK_HANDLERS = {"failsafe", "power", "reboot", "reset", "rfkill", "wps"}   # base-files + wifi-scripts


def parse_dtb(blob):
    (magic, totalsize, off_struct, off_strings, _, version) = struct.unpack_from(">6I", blob, 0)
    if magic != FDT_MAGIC or version < 17 or totalsize > len(blob) or max(off_struct, off_strings) >= totalsize:
        raise ValueError("not a v17 DTB")
    pos, path, nodes = off_struct, [], []
    while True:
        (token,) = struct.unpack_from(">I", blob, pos)
        pos += 4
        if token == 1:    # BEGIN_NODE
            end = blob.index(b"\0", pos)
            path.append(blob[pos:end].decode())
            pos = (end + 4) & ~3
            nodes.append(("/".join(path[1:]), {}))   # the root is "", its children "gpio-keys/mode"
        elif token == 2:  # END_NODE
            path.pop()
        elif token == 3:  # PROP
            length, nameoff = struct.unpack_from(">II", blob, pos)
            pos += 8
            name_at = off_strings + nameoff
            name = blob[name_at:blob.index(b"\0", name_at)].decode()
            nodes[-1][1][name] = blob[pos:pos + length]
            pos = (pos + length + 3) & ~3
        elif token == 4:  # NOP
            continue
        elif token == 9:  # END
            return dict(nodes)
        else:
            raise ValueError("bad FDT token %d" % token)


def image_dtb(image):
    """The DTB appended to the image's kernel. The sysupgrade image opens with the kernel's uImage
    header (legacy image, lzma); the lzma stream is kernel + DTB, uncompressed it is the only FDT
    that parses and carries a gpio-keys node."""
    (magic, _, _, size, _, _, _, _, _, _, compression) = struct.unpack_from(">7I4B", image, 0)
    if magic != 0x27051956 or compression != 3:
        raise ValueError("%s does not open with an lzma uImage kernel" % image)
    kernel = lzma.LZMADecompressor(format=lzma.FORMAT_ALONE).decompress(image[64:64 + size])
    found, i = [], 0
    while True:
        i = kernel.find(b"\xd0\x0d\xfe\xed", i)
        if i < 0:
            return found
        try:
            tree = parse_dtb(kernel[i:])
        except (ValueError, struct.error, IndexError):
            tree = None
        if tree and "gpio-keys" in tree:
            found.append(tree)
        i += 4


def elf_sections(data):
    """Sections of a 32-bit LE ELF as [(name, header)] in file order; a header's words are Elf32_Shdr's."""
    if data[:6] != b"\x7fELF\x01\x01":
        raise ValueError("not a 32-bit LE ELF")
    (e_shoff,) = struct.unpack_from("<I", data, 0x20)
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 0x2E)
    headers = [struct.unpack_from("<10I", data, e_shoff + n * e_shentsize) for n in range(e_shnum)]
    names = data[headers[e_shstrndx][4]:]
    return [(names[h[0]:names.index(b"\0", h[0])].decode(), h) for h in headers]


def module_map(ko):
    """gpio-button-hotplug.ko's button_map as {code: name}. An entry is {u32 code; char *name}; every
    name pointer is an R_MIPS_32 relocation whose symbol is the section holding the strings (the
    addend sits in the place itself), so the table reads although the module strips its locals."""
    data = open(ko, "rb").read()
    sections = elf_sections(data)
    body = lambda h: data[h[4]:h[4] + h[5]]   # sh_offset, sh_size
    symtab = body(dict(sections)[".symtab"])
    entries = []   # (section, offset of the name word, code, name) for every word pair that looks like an entry
    for _, rel in sections:
        if rel[1] != 9 or rel[7] >= len(sections):   # SHT_REL, applied to section sh_info
            continue
        target, rodata = rel[7], body(sections[rel[7]][1])
        for k in range(rel[5] // 8):
            r_offset, r_info = struct.unpack_from("<II", data, rel[4] + 8 * k)
            sym = r_info >> 8
            if r_info & 0xFF != 2 or sym == 0:   # R_MIPS_32, on a symbol
                continue
            st_name, st_value, _, st_info, _, st_shndx = struct.unpack_from("<IIIBBH", symtab, sym * 16)
            if st_info & 0xF != 3 or st_shndx >= len(sections):   # a section symbol
                continue
            strings = body(sections[st_shndx][1])
            if r_offset % 8 != 4 or r_offset + 4 > len(rodata):
                continue
            (addend,) = struct.unpack_from("<I", rodata, r_offset)
            (code,) = struct.unpack_from("<I", rodata, r_offset - 4)
            at = st_value + addend
            if code == 0 or code > 0x2FF or at >= len(strings):
                continue   # a linux input-event code, a string inside its section
            name = strings[at:strings.index(b"\0", at)]
            if not re.fullmatch(rb"[A-Za-z0-9_]+", name):
                continue
            entries.append((target, r_offset, code, name.decode()))
    if not entries:
        raise ValueError("%s: no {code, name} table" % ko)
    runs = []   # the table is the longest unbroken run of entries at an 8-byte stride
    for e in entries:
        if runs and (e[0], e[1]) == (runs[-1][-1][0], runs[-1][-1][1] + 8):
            runs[-1].append(e)
        else:
            runs.append([e])
    return {e[2]: e[3] for e in max(runs, key=len)}


def handler_for(hotplug_json, button):
    """procd's rule file, read the way libubox's json_script runs it for the uevent the module sends
    (handle_exec gets argv = the matched command's words with %VAR% filled from the uevent)."""
    env = {"SUBSYSTEM": "button", "BUTTON": button, "ACTION": "pressed", "HOME": "/",
           "PATH": "/sbin:/bin:/usr/sbin:/usr/bin"}

    def value(expr):   # a word in the rule is the uevent variable's value, or itself when no such var
        return env.get(expr, expr)

    def test(expr):
        op, args = expr[0], expr[1:]
        if op == "has":
            return args[0] in env
        if op == "eq":
            return value(args[0]) == value(args[1])
        if op == "and":
            return all(test(a) for a in args)
        if op == "or":
            return any(test(a) for a in args)
        return False   # case, a nested if, isdir, regex: never true for a button uevent

    for rule in json.load(open(hotplug_json)):
        if rule[0] == "if" and test(rule[1]):
            command = rule[2]
            if command[0] == "button":
                return re.sub(r"%(\w+)%", lambda m: env[m.group(1)], command[1])
    return None


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    image, rootfs, overlays = sys.argv[1], sys.argv[2], sys.argv[3:]
    try:
        trees = image_dtb(open(image, "rb").read())
    except (ValueError, lzma.LZMAError) as e:
        sys.exit("slider-binding: %s: %s" % (image, e))
    if len(trees) != 1:
        sys.exit("slider-binding: expected the kernel's one appended DTB in %s, found %d" % (image, len(trees)))
    tree = trees[0]
    kos = glob.glob(os.path.join(rootfs, "lib/modules/*/gpio-button-hotplug.ko"))
    if not kos or glob.glob(os.path.join(rootfs, "lib/modules/*/gpio-keys.ko")):
        sys.exit("slider-binding: the button driver set changed (gpio-button-hotplug.ko must be the only one)")
    try:
        table = module_map(kos[0])
    except (ValueError, struct.error) as e:
        sys.exit("slider-binding: %s" % e)
    hotplug = os.path.join(rootfs, "etc/hotplug.json")
    button_dirs = [os.path.join(rootfs, "etc/rc.button")] + overlays

    def shipped(handler):   # the handler the rule names, as the image ships it (overlay wins)
        return any(os.access(os.path.join(d, os.path.basename(handler)), os.X_OK)
                   for d in button_dirs if os.path.isdir(d))

    buttons = []
    for node, props in tree.items():
        if not node.startswith("gpio-keys/") or "linux,code" not in props:
            continue
        (code,) = struct.unpack(">I", props["linux,code"])
        kind = struct.unpack(">I", props["linux,input-type"])[0] if "linux,input-type" in props else EV_KEY
        if code not in table:
            sys.exit("slider-binding: %s (code %d) is not in gpio-button-hotplug's map: the module refuses the "
                     "whole node (\"does not support key code\"), so no button on the board reports" % (node, code))
        button = {"node": node, "label": props.get("label", b"").rstrip(b"\0").decode(), "code": code,
                  "type": "EV_SW" if kind == EV_SW else "EV_KEY", "BUTTON": table[code],
                  "TYPE": "switch" if kind == EV_SW else None}
        if len(props.get("gpios", b"")) >= 12:
            _, num, flags = struct.unpack(">III", props["gpios"][:12])
            button.update(gpio=num, active_low=bool(flags & 1))
        handler = handler_for(hotplug, table[code])
        button["handler"] = handler
        button["shipped"] = bool(handler) and shipped(handler)
        buttons.append(button)
    if not buttons:
        sys.exit("slider-binding: the DTB has no gpio-keys button")
    # every handler the image (stock + overlay) carries must be a name the kernel can report on this board,
    # or one of procd/base-files' own (failsafe is run by hotplug-preinit.json's rule)
    reported = {b["BUTTON"] for b in buttons} | STOCK_HANDLERS
    unreachable = sorted(os.path.join(d, f) for d in button_dirs if os.path.isdir(d) for f in os.listdir(d)
                         if f not in reported and os.access(os.path.join(d, f), os.X_OK))
    unhandled = [b["node"] for b in buttons if not b["shipped"]]
    compatible = tree.get("", {}).get("compatible", b"").decode(errors="replace").rstrip("\0").split("\0")
    print(json.dumps({"compatible": compatible, "module": os.path.relpath(kos[0], rootfs),
                      "map": {str(k): v for k, v in sorted(table.items())}, "buttons": buttons,
                      "unhandled": unhandled, "unreachable": unreachable}, indent=1))
    if unreachable:
        sys.exit("slider-binding: rc.button handler(s) named for a button this kernel never reports: %s"
                 % ", ".join(unreachable))
    if unhandled:
        sys.exit("slider-binding: no shipped handler answers %s (the kernel reports %s)"
                 % (", ".join(unhandled), ", ".join(b["BUTTON"] for b in buttons if not b["shipped"])))


if __name__ == "__main__":
    main()
