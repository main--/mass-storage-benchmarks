#!/usr/bin/env python3
"""loopdsync.py FILE: attaches FILE to a free loop device with direct I/O, opened O_DSYNC; prints the device.

losetup can't open the backing file with O_DSYNC. On CIFS, Linux then opens the file on the server with write-through
(CREATE_WRITE_THROUGH, also when it reopens the file after a reconnect), so the server syncs each write before it
answers. In direct-I/O mode the loop driver adds no fsync of its own, so that is one round trip per write.
(Linux 6.12: fs/smb/client/file.c, drivers/block/loop.c.)
"""
import fcntl
import os
import struct
import sys

LOOP_CTL_GET_FREE = 0x4C82
LOOP_CONFIGURE = 0x4C0A
LO_FLAGS_DIRECT_IO = 16
BLOCK_SIZE = 4096


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__.splitlines()[0])
    path = sys.argv[1]
    backing = os.open(path, os.O_RDWR | os.O_DSYNC | os.O_CLOEXEC)
    ctl = os.open("/dev/loop-control", os.O_RDWR | os.O_CLOEXEC)
    dev = f"/dev/loop{fcntl.ioctl(ctl, LOOP_CTL_GET_FREE)}"
    loop = os.open(dev, os.O_RDWR | os.O_CLOEXEC)
    # struct loop_info64: 5 u64, 4 u32 (lo_flags last), file name, crypt name, key, 2 u64 (232 bytes)
    info = struct.pack("=5Q4I64s64s32s2Q", 0, 0, 0, 0, 0, 0, 0, 0, LO_FLAGS_DIRECT_IO,
                       os.fsencode(path)[:63], b"", b"", 0, 0)
    # struct loop_config: fd, block_size, info, 8 reserved u64 (304 bytes)
    fcntl.ioctl(loop, LOOP_CONFIGURE, struct.pack("=II", backing, BLOCK_SIZE) + info + bytes(64))
    print(dev)


if __name__ == "__main__":
    main()
