# SPDX-License-Identifier: GPL-3.0

"""Command-line entry point for WiFi AP settings."""

import argparse

from .ap import clear_ap_config, configure_ap


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Configure the RoboParty WLAN1 AP")
    parser.add_argument("--ssid")
    parser.add_argument("--password")
    parser.add_argument("--addr", default="192.168.60.1/24")
    parser.add_argument("--channel", default="auto")
    parser.add_argument("--hw-mode", default="auto")
    parser.add_argument("--country", default="CN")
    parser.add_argument(
        "--clear",
        action="store_true",
        help="remove the /etc/roboparty/robopi-wifi-ap configuration",
    )
    return parser


def main() -> None:
    parser = build_parser()
    args = parser.parse_args()
    if args.clear:
        clear_ap_config()
        return
    if not args.ssid or not args.password:
        parser.error("--ssid and --password are required unless --clear is used")
    configure_ap(
        ssid=args.ssid,
        password=args.password,
        addr=args.addr,
        channel=args.channel,
        hw_mode=args.hw_mode,
        country=args.country,
    )


if __name__ == "__main__":
    main()
