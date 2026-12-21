#!/usr/bin/env python3
"""Manual client for the LOCAL pilot Unix socket. Ctrl-] detaches."""
import argparse
from cc_session import attach


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('socket')
    parser.add_argument('--offset', type=int, help='Last fully received byte offset; default: current server screen')
    parser.add_argument('--large-output', action='store_true',
                        help='Request output frames up to 64 KiB for bulk output (default: 16 KiB)')
    args = parser.parse_args()
    attach(args.socket, args.offset, args.large_output)


if __name__ == '__main__':
    main()
