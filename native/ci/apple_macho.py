"""Inspect linked Apple package members in place. No Xcode tools or extraction."""
import struct

# <mach/machine.h>, <mach-o/fat.h> and <mach-o/loader.h>.
ARM64, X86_64 = 0x0100000c, 0x01000007
MACOS, IOS, IOS_SIMULATOR = 1, 2, 7
TARGETS = {'ios-device-unsigned': (IOS, {ARM64}),
           'ios-simulator': (IOS_SIMULATOR, {ARM64, X86_64}),
           'macos': (MACOS, {ARM64, X86_64})}
EXECUTE, DYLIB, BUNDLE = 2, 6, 8
THIN64 = bytes.fromhex('cffaedfe')  # Both promised architectures are little-endian.
FAT = {bytes.fromhex('cafebabe'): '>5I', bytes.fromhex('cafebabf'): '>IIQQII'}
# Recognize unsupported endianness/word sizes too, so nested code isn't skipped.
MAGICS = set(FAT) | {THIN64} | {bytes.fromhex(x) for x in ('feedfacf', 'cefaedfe', 'feedface', 'bebafeca', 'bfbafeca')}


def adhoc_signature(sig, check):
    # Inspect the embedded SuperBlob / CodeDirectory flags (cs_blobs.h).
    # This is NOT a hash/seal verification; codesign does that on the Apple host.
    check(len(sig) >= 12, 'truncated embedded signature')
    magic, length, count = struct.unpack_from('>3I', sig)
    index_end = 12 + count * 8
    check(magic == 0xfade0cc0 and index_end <= length <= len(sig), 'invalid embedded signature')
    slots = set()
    for i in range(count):
        slot, offset = struct.unpack_from('>II', sig, 12 + i * 8)
        check(slot not in slots and index_end <= offset <= length - 8, 'invalid signature slot')
        slots.add(slot)
        kind, size = struct.unpack_from('>II', sig, offset)
        check(8 <= size <= length - offset, 'invalid signature blob')
        if slot == 0 or 0x1000 <= slot < 0x1005:  # primary / alternate CodeDirectories
            check(kind == 0xfade0c02 and size >= 44, 'invalid signature CodeDirectory')
            flags, = struct.unpack_from('>I', sig, offset + 12)
            check(flags & 0x2, 'expected an ad-hoc signature')  # CS_ADHOC; CS_LINKER_SIGNED is fine.
        elif slot == 0x10000:  # CMS: absent or an empty wrapper in an ad-hoc signature
            check(kind == 0xfade0b01 and size == 8, 'unexpected CMS in ad-hoc signature')
    check(0 in slots, 'missing primary signature CodeDirectory')


def inspect_macho(data, target, name):
    """Return the file type only after every actual slice matches the promise."""
    def check(ok, reason):
        if not ok:
            raise ValueError(f'{reason}: {name}')

    platform, wanted = TARGETS[target]
    view = memoryview(data)
    magic = bytes(view[:4])
    slices = []
    if magic in FAT:
        fmt = FAT[magic]
        stride = struct.calcsize(fmt)
        check(len(view) >= 8, 'truncated fat Mach-O header')
        count, = struct.unpack_from('>I', view, 4)
        table_end = 8 + count * stride
        check(count == len(wanted) and table_end <= len(view), 'invalid fat Mach-O architectures/table')
        for i in range(count):
            cpu, subtype, off, size, align, *_ = struct.unpack_from(fmt, view, 8 + i * stride)
            check(table_end <= off and size >= 32 and off + size <= len(view) and
                  align < 32 and off % (1 << align) == 0, 'invalid fat Mach-O slice range')
            slices.append((off, off + size, (cpu, subtype)))
        slices.sort()
        for left, right in zip(slices, slices[1:]):
            check(left[1] <= right[0], 'overlapping fat Mach-O slices')
    else:
        slices.append((0, len(view), None))

    cpus, kinds = set(), set()
    for start, end, advertised in slices:
        blob = view[start:end]  # Fat offsets are file-relative; commands are slice-relative.
        check(len(blob) >= 32 and blob[:4] == THIN64, 'not a supported 64-bit Mach-O slice')
        cpu, subtype, kind, ncmds, sizecmds = struct.unpack_from('<5I', blob, 4)
        check(advertised in (None, (cpu, subtype)), 'fat and inner Mach-O architectures differ')
        check(cpu in wanted and cpu not in cpus, 'wrong Mach-O architectures')
        check(kind in (EXECUTE, DYLIB, BUNDLE), 'not a linked Mach-O image')
        cpus.add(cpu)
        kinds.add(kind)
        pos, limit = 32, 32 + sizecmds
        check(limit <= len(blob) and ncmds <= sizecmds // 8, 'invalid Mach-O load command table')
        platforms = []
        signature = None
        for _ in range(ncmds):
            check(pos + 8 <= limit, 'truncated Mach-O load command')
            cmd, size = struct.unpack_from('<II', blob, pos)
            check(size >= 8 and size % 8 == 0 and pos + size <= limit, 'invalid Mach-O load command size')
            if cmd == 0x32:  # LC_BUILD_VERSION
                check(size >= 24, 'truncated Mach-O build version')
                os_id, _, _, ntools = struct.unpack_from('<4I', blob, pos + 8)
                check(size == 24 + 8 * ntools, 'invalid Mach-O build tool list')
                platforms.append(os_id)
            elif cmd in (0x24, 0x25):  # LC_VERSION_MIN_MACOSX / LC_VERSION_MIN_IPHONEOS
                check(size == 16, 'invalid Mach-O minimum OS command')
                # dyld interprets an old Intel iPhoneOS image as a simulator
                # image; arm64 simulator images need an explicit build version.
                platforms.append(MACOS if cmd == 0x24 else IOS_SIMULATOR if cpu == X86_64 else IOS)
            elif cmd in (0x2f, 0x30):  # LC_VERSION_MIN_TVOS / LC_VERSION_MIN_WATCHOS
                check(False, 'unexpected Apple TV/watch platform')
            elif cmd == 0x1d:  # LC_CODE_SIGNATURE (offset is relative to THIS slice)
                check(size == 16 and signature is None, 'invalid code signature command')
                offset, nbytes = struct.unpack_from('<II', blob, pos + 8)
                check(limit <= offset and 0 < nbytes <= len(blob) - offset, 'invalid signature range')
                signature = blob[offset:offset+nbytes]
            pos += size
        check(pos == limit, 'inconsistent Mach-O load command count')
        arch = 'arm64' if cpu == ARM64 else 'x86_64'
        check(platforms == [platform], f'wrong or missing Mach-O platform ({arch}: {platforms}, expected {platform})')
        if platform == IOS:
            check(signature is None, 'signed code in unsigned device IPA')
        elif signature is not None:
            adhoc_signature(signature, check)
        else:
            check(platform == IOS_SIMULATOR and cpu == X86_64, f'missing ad-hoc signature ({arch})')
    check(cpus == wanted, 'wrong Mach-O architectures')
    check(len(kinds) == 1, 'inconsistent Mach-O file types')
    return kinds.pop()
