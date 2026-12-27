#!/usr/bin/env python3
"""Skip the unused iroh DLL in the Windows CLI cross-build only."""
import os
import sys


def arguments(args):
    if ('--crate-name' in args and args[args.index('--crate-name') + 1] == 'iroh'
            and 'x86_64-pc-windows-gnu' in args and 'cdylib' in args and 'lib' in args):
        pos = args.index('cdylib')
        if args[pos - 1] == '--crate-type':
            return args[:pos - 1] + args[pos + 1:]
    return args


if __name__ == '__main__':
    command = arguments(sys.argv[1:])
    os.execvp(command[0], command)
