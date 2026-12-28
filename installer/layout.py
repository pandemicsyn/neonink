# /// script
# requires-python = ">=3.11"
# dependencies = ["ds-store==1.3.4", "mac-alias==2.2.4"]
# ///
"""Write the Finder layout using the mounted HFS+ volume’s own file IDs."""
import sys
from pathlib import Path

from ds_store import DSStore
from mac_alias import Alias

if sys.argv[1:] == ["--check"]:
    sys.exit(0)  # Imports succeeded before building or submitting to Apple.

positions = {"Neon Ink.app": (184, 201), "Applications": (536, 201)}
mount = Path(sys.argv[1]).resolve()
background = Alias.for_file(str(mount / ".background/Still-Lake.tiff"))
# Finder opens the image here. The build mounts it at a temporary path.
background.volume.posix_path = "/Volumes/Neon Ink"
store = str(mount / ".DS_Store")
if sys.argv[2:] == ["--verify"]:
    with DSStore.open(store, "r") as layout:
        options = layout["."]["icvp"]
        alias = Alias.from_bytes(options["backgroundImageAlias"])
        if (options["backgroundType"] != 2 or alias.target.cnid != background.target.cnid
                or alias.volume.posix_path != background.volume.posix_path):
            sys.exit("Incorrect installer background alias.")
        for name, position in positions.items():
            if tuple(layout[name]["Iloc"]) != position:
                sys.exit(f"Incorrect installer position for {name}.")
    sys.exit(0)

with DSStore.open(store, "w+") as layout:
    root = layout["."]
    root["vSrn"] = ("long", 1)
    root["icvl"] = (b"type", "icnv")
    root["bwsp"] = dict(
        WindowBounds="{{180, 140}, {720, 457}}",
        ShowStatusBar=False, ContainerShowSidebar=False, PreviewPaneVisibility=False,
        ShowTabView=False, ShowToolbar=False, ShowPathbar=False, ShowSidebar=False,
    )
    root["icvp"] = dict(
        viewOptionsVersion=1, backgroundType=2,
        backgroundColorRed=0.04, backgroundColorGreen=0.04, backgroundColorBlue=0.11,
        backgroundImageAlias=background.to_bytes(),
        gridOffsetX=0.0, gridOffsetY=0.0, gridSpacing=100.0, arrangeBy="none",
        showIconPreview=True, showItemInfo=False, labelOnBottom=True,
        textSize=14.0, iconSize=104.0, scrollPositionX=0.0, scrollPositionY=0.0,
    )
    for name, position in positions.items():
        layout[name]["Iloc"] = position
