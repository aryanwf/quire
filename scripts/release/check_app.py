#!/usr/bin/env python3
"""Check the native code in a packaged app before it is published.

Usage: check_app.py <Quire.app>

Apps are signed again on the phone, by SideStore or LiveContainer. Both sign every framework they find, but only
if each one is complete, for arm64 iPhones, and no newer than the app itself allows.
"""

import plistlib
import struct
import sys
from pathlib import Path

EXECUTABLE, DYLIB = 2, 6
LOADS = {0xC, 0x80000018, 0x8000001F}
IOS = 2


class CheckFailed(Exception):
    pass


def require(condition, message):
    if not condition:
        raise CheckFailed(message)


def read_macho(path):
    data = path.read_bytes()
    require(len(data) > 32, f"{path.name} isn't an executable file")
    magic, cpu, _, kind, count, size, _, _ = struct.unpack_from("<8I", data)
    require(magic == 0xFEEDFACF and cpu == 0x0100000C, f"{path.name} isn't a plain arm64 binary")
    found = {"kind": kind, "libraries": [], "rpaths": [], "platform": None, "minimum": None, "id": None, "encrypted": False}
    at, first_section = 32, len(data)
    for _ in range(count):
        command, length = struct.unpack_from("<2I", data, at)

        def text():
            start = at + struct.unpack_from("<I", data, at + 8)[0]
            return data[start:at + length].split(b"\0")[0].decode()

        if command == 0x32:
            found["platform"], version = struct.unpack_from("<2I", data, at + 8)
            found["minimum"] = (version >> 16, version >> 8 & 255)
        elif command in LOADS:
            found["libraries"].append(text())
        elif command == 0xD:
            found["id"] = text()
        elif command == 0x8000001C:
            found["rpaths"].append(text())
        elif command == 0x2C:
            found["encrypted"] = struct.unpack_from("<I", data, at + 16)[0] != 0
        elif command == 0x19:
            for section in range(struct.unpack_from("<I", data, at + 64)[0]):
                offset = struct.unpack_from("<I", data, at + 72 + 80 * section + 48)[0]
                first_section = min(first_section, offset or first_section)
        at += length
    found["spare"] = first_section - 32 - size
    return found


def version(text):
    return tuple(int(part) for part in (str(text) + ".0").split(".")[:2])


def check(app):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    oldest = version(info["MinimumOSVersion"])
    require(oldest == (17, 0), f"the app needs iOS {info['MinimumOSVersion']}, not 17.0")
    main = read_macho(app / info["CFBundleExecutable"])
    require(main["kind"] == EXECUTABLE and main["platform"] == IOS, "the app isn't built for iPhones")
    require(main["minimum"] == oldest, f"the executable needs iOS {main['minimum']}")
    # LiveContainer loads the app as a library and adds commands of its own to the header.
    require(main["spare"] >= 512, f"only {main['spare']} bytes are left in the executable's header")
    for needed in ("@executable_path/Frameworks", "@loader_path/Frameworks"):
        require(needed in main["rpaths"], f"the executable doesn't look in {needed}")

    frameworks = {}
    for folder in sorted((app / "Frameworks").glob("*")):
        require(folder.suffix == ".framework", f"{folder.name} isn't a framework")
        details = plistlib.loads((folder / "Info.plist").read_bytes())
        binary = read_macho(folder / details["CFBundleExecutable"])
        name = f"@rpath/{folder.name}/{details['CFBundleExecutable']}"
        require(details["CFBundlePackageType"] == "FMWK" and details.get("CFBundleIdentifier"), f"{folder.name} has a bad Info.plist")
        require(binary["kind"] == DYLIB and binary["platform"] == IOS and not binary["encrypted"], f"{folder.name} isn't an iPhone library")
        require(binary["id"] == name, f"{folder.name} calls itself {binary['id']}")
        require(binary["minimum"] <= oldest and version(details["MinimumOSVersion"]) <= oldest, f"{folder.name} needs a newer iOS than the app")
        require(binary["spare"] >= 64, f"{folder.name} has no room for a signature")
        frameworks[name] = binary
    require("@rpath/pdfium.framework/pdfium" in frameworks, "pdfium.framework is missing")
    for owner in [main, *frameworks.values()]:
        for library in owner["libraries"]:
            require(library in frameworks or library.startswith(("/System/Library/", "/usr/lib/")), f"{library} isn't in the app")
    require("@rpath/pdfium.framework/pdfium" in main["libraries"], "the app doesn't use pdfium.framework")
    licences = (app / "ThirdPartyLicences.txt").read_text(encoding="utf-8")
    for name in ("PDFium", "qpdf", "FreeType", "HarfBuzz", "libjpeg-turbo", "zlib"):
        require(name in licences, f"the licence of {name} is missing")
    return [f"{path.relative_to(app)}: {path.stat().st_size:,} bytes" for path in
            [app / info["CFBundleExecutable"], *(app / "Frameworks").glob("*/pdfium"), app / "ThirdPartyLicences.txt"]]


if __name__ == "__main__":
    try:
        print("\n".join(check(Path(sys.argv[1]))))
    except (CheckFailed, OSError, KeyError) as error:
        sys.exit(f"::error::{type(error).__name__}: {error}" if not isinstance(error, CheckFailed) else f"::error::{error}")
